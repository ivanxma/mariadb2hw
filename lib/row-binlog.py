"""Convert MariaDB 10.4 CRC32 row events to guarded MySQL DML."""

import datetime
import json
import math
import os
import struct
import sys
import zlib
from pathlib import Path

from partition_ddl import parse as parse_partition_ddl

HEADER = struct.Struct('<IBIIIH')
ROW_EVENTS = {23: 'insert', 24: 'update', 25: 'delete', 30: 'insert', 31: 'update', 32: 'delete'}
INTEGERS = {1: ('tinyint', 1), 2: ('smallint', 2), 3: ('int', 4),
            8: ('bigint', 8), 9: ('mediumint', 3)}
BLOBS = {'tinyblob', 'blob', 'mediumblob', 'longblob', 'tinytext', 'text', 'mediumtext', 'longtext'}
DECIMAL_BYTES = (0, 1, 1, 2, 2, 3, 3, 4, 4, 4)


def read_event(log, position, end):
    log.seek(position)
    header = log.read(HEADER.size)
    if len(header) != HEADER.size:
        raise ValueError('incomplete event header')
    _, kind, _, size, _, _ = HEADER.unpack(header)
    if not HEADER.size + 4 <= size <= end - position:
        raise ValueError('event crosses the export boundary')
    body = log.read(size - HEADER.size)
    if len(body) != size - HEADER.size:
        raise ValueError('incomplete event body')
    # MariaDB flips the in-use flag in the format event when it closes a log.
    crc_header = header[:17] + bytes([header[17] & ~1]) + header[18:] if kind == 15 else header
    if zlib.crc32(crc_header + body[:-4]) != int.from_bytes(body[-4:], 'little'):
        raise ValueError('invalid CRC32 checksum')
    return kind, body[:-4], position + size


class Fields:
    def __init__(self, data):
        self.data = data
        self.pos = 0

    def take(self, size):
        end = self.pos + size
        if size < 0 or end > len(self.data):
            raise ValueError('incomplete row or table-map field')
        result = self.data[self.pos:end]
        self.pos = end
        return result

    def number(self, size, order='little', signed=False):
        return int.from_bytes(self.take(size), order, signed=signed)

    def length(self):
        first = self.number(1)
        if first < 251:
            return first
        if first in (252, 253, 254):
            return self.number({252: 2, 253: 3, 254: 8}[first])
        raise ValueError('invalid length-encoded integer')

    def name(self):
        value = self.take(self.number(1))
        if self.take(1) != b'\0':
            raise ValueError('unterminated table-map name')
        return value.decode('utf-8')

    def bitmap(self, count):
        return self.number((count + 7) // 8) & ((1 << count) - 1)

    def done(self):
        return self.pos == len(self.data)


def quote(name):
    return '`' + name.replace('`', '``') + '`'


def decimal_sql(row, precision, scale):
    left, head = divmod(precision - scale, 9)
    right, tail = divmod(scale, 9)
    size = DECIMAL_BYTES[head] + 4 * (left + right) + DECIMAL_BYTES[tail]
    data = bytearray(row.take(size))
    negative = not data[0] & 0x80
    data[0] ^= 0x80
    decoded = Fields(bytes(byte ^ 0xff for byte in data) if negative else data)

    def digits(count):
        value = decoded.number(DECIMAL_BYTES[count], 'big')
        if value >= 10 ** count:
            raise ValueError('invalid packed decimal digits')
        return f'{value:0{count}d}' if count else ''

    whole = (digits(head) + ''.join(digits(9) for _ in range(left))).lstrip('0') or '0'
    fraction = ''.join(digits(9) for _ in range(right)) + digits(tail)
    return ('-' if negative else '') + whole + ('.' + fraction if scale else '')


def temporal(row, kind, fsp):
    if kind == 'date':
        value = row.number(3)
        return f"'{datetime.date(value >> 9, (value >> 5) & 15, value & 31)}'"
    if kind == 'year':
        value = row.number(1)
        return str(value + 1900 if value else 0)

    size = {'time': 3, 'timestamp': 4, 'datetime': 5}[kind]
    value = row.number(size, 'big')
    fraction_size = (fsp + 1) // 2
    fraction = row.number(fraction_size, 'big')
    if kind == 'time':
        value -= 0x800000
        if value < 0 and fraction:
            value += 1
            fraction -= 1 << (8 * fraction_size)
        negative = value < 0 or fraction < 0
        hour, minute, second = abs(value) >> 12, (abs(value) >> 6) & 63, abs(value) & 63
        if hour > 838 or minute > 59 or second > 59:
            raise ValueError('invalid packed TIME')
        if (hour, minute, second) == (838, 59, 59) and fraction:
            raise ValueError('TIME exceeds the MySQL range')
        text = ('-' if negative else '') + f'{hour:02}:{minute:02}:{second:02}'
    elif kind == 'timestamp':
        if not value:
            raise ValueError('zero TIMESTAMP is unsupported')
        text = datetime.datetime.fromtimestamp(value, datetime.timezone.utc).strftime('%Y-%m-%d %H:%M:%S')
    else:
        value -= 0x8000000000
        year, month = divmod(value >> 22, 13)
        day = (value >> 17) & 31
        text = datetime.datetime(year, month, day, (value >> 12) & 31,
                                 (value >> 6) & 63, value & 63).isoformat(' ')
    micros = abs(fraction) * 10 ** (6 - 2 * fraction_size)
    if micros >= 1000000:
        raise ValueError('invalid temporal fraction')
    return "'" + text + (f'.{micros:06}'[:fsp + 1] if fsp else '') + "'"


class Column:
    def __init__(self, definition, code, meta):
        self.definition = definition
        self.name = quote(definition['name'])
        self.kind = definition['kind']
        self.charset = definition['charset']
        self.size = None
        self.comparison = self.name
        kind = self.kind
        declared = definition['declared']

        if code in INTEGERS and kind == INTEGERS[code][0]:
            self.size = INTEGERS[code][1]
            self.signed = not declared.endswith(('unsigned', 'zerofill'))
        elif code in (4, 5) and kind == {4: 'float', 5: 'double'}[code]:
            self.size = meta.number(1)
            if self.size != {4: 4, 5: 8}[code]:
                raise ValueError('invalid floating-point width')
        elif code == 246 and kind == 'decimal':
            self.precision, self.scale = meta.number(1), meta.number(1)
            if (self.precision, self.scale) != (definition['precision'], definition['scale']):
                raise ValueError('decimal precision or scale differs from the manifest')
        elif code in (10, 13, 17, 18, 19) and kind == {
            10: 'date', 13: 'year', 17: 'timestamp', 18: 'datetime', 19: 'time'
        }[code]:
            self.fsp = meta.number(1) if code in (17, 18, 19) else 0
            if self.fsp != definition['fsp']:
                raise ValueError('temporal precision differs from the manifest')
        elif code == 16 and kind == 'bit':
            self.bits = meta.number(1) + 8 * meta.number(1)
            self.size = (self.bits + 7) // 8
            if declared != f'bit({self.bits})':
                raise ValueError('BIT width differs from the manifest')
        elif code in (15, 253) and kind in ('varchar', 'varbinary'):
            self.string_width(meta.number(2))
        elif code == 254 and kind in ('char', 'binary', 'enum', 'set'):
            flags, size = meta.number(1), meta.number(1)
            if kind in ('enum', 'set'):
                expected = 247 if kind == 'enum' else 248
                if flags != expected or not 1 <= size <= (2 if kind == 'enum' else 8):
                    raise ValueError('invalid enum or set metadata')
                self.size = size
                self.comparison = f'({self.name} + 0)'
            else:
                if flags | 0x30 != 254:
                    raise ValueError('invalid fixed string metadata')
                self.string_width(size | (((flags & 0x30) ^ 0x30) << 4))
        elif code in (249, 250, 251, 252) and kind in BLOBS:
            self.size = meta.number(1)
            expected = {'tiny': 1, 'medium': 3, 'long': 4}.get(
                next((prefix for prefix in ('tiny', 'medium', 'long') if kind.startswith(prefix)), ''), 2)
            if self.size != expected:
                raise ValueError('blob or text width differs from the manifest')
            self.comparison = f'CAST({self.name} AS BINARY)'
        else:
            raise ValueError(f'binlog type {code} is unsupported for {declared}')

    def string_width(self, width):
        if width != self.definition['width']:
            raise ValueError('string width differs from the manifest')
        self.width = width
        self.size = 1 if width <= 255 else 2
        self.comparison = f'CAST({self.name} AS BINARY)'

    def read(self, row):
        kind = self.kind
        if kind in ('tinyint', 'smallint', 'mediumint', 'int', 'bigint'):
            return str(row.number(self.size, signed=self.signed))
        if kind in ('enum', 'set'):
            value = row.number(self.size)
            if kind == 'enum' and value == 0:
                raise ValueError('invalid ENUM ordinal zero')
            return str(value)
        if kind == 'bit':
            value = row.number(self.size, 'big')
            if value >= 1 << self.bits:
                raise ValueError('invalid BIT value width')
            return f"b'{value:0{self.bits}b}'"
        if kind in ('date', 'year', 'time', 'datetime', 'timestamp'):
            return temporal(row, kind, self.fsp)
        if kind in ('float', 'double'):
            value, = struct.unpack('<f' if self.size == 4 else '<d', row.take(self.size))
            if not math.isfinite(value):
                raise ValueError('nonfinite floating-point value')
            return f'{value:.17e}'
        if kind == 'decimal':
            return decimal_sql(row, self.precision, self.scale)
        value = row.take(row.number(self.size))
        if kind in ('char', 'varchar', 'binary', 'varbinary') and len(value) > self.width:
            raise ValueError('value exceeds the string width from the manifest')
        if kind == 'char':
            if self.charset not in ('utf8mb4', 'utf8mb3', 'ascii', 'latin1'):
                raise ValueError('fixed CHAR replay requires a supported space encoding')
            value = value.rstrip(b' ')
        if kind == 'binary':
            value = value.ljust(self.width, b'\0')
        return f"X'{value.hex()}'"

    def assignment(self, value):
        if value.startswith("X'") and self.charset != '-':
            return f'_{self.charset} {value}'
        return value


def table_map(body, tables):
    data = Fields(body)
    table_id = data.take(6)
    data.take(2)
    database, name = data.name(), data.name()
    table = tables.get((database, name))
    if table is None:
        return table_id, None
    count = data.length()
    if count != len(table['columns']):
        raise ValueError(f'{database}.{name}: column count differs from the manifest')
    codes = data.take(count)
    metadata = Fields(data.take(data.length()))
    nullable = data.bitmap(count)
    columns = []
    for index, (definition, code) in enumerate(zip(table['columns'], codes)):
        if bool(nullable & (1 << index)) != definition['nullable']:
            raise ValueError(f'{database}.{name}: column nullability differs from the manifest')
        try:
            columns.append(Column(definition, code, metadata))
        except ValueError as error:
            raise ValueError(f"{database}.{name}.{definition['name']}: {error}") from error
    if not data.done() or not metadata.done():
        raise ValueError(f'{database}.{name}: unexpected table-map metadata')
    return table_id, (quote(name), columns)


def row_image(row, columns):
    nulls = row.bitmap(len(columns))
    values = []
    for index, column in enumerate(columns):
        is_null = nulls & (1 << index)
        if is_null and not column.definition['nullable']:
            raise ValueError(f'{column.name}: invalid NULL in NOT NULL column')
        values.append('NULL' if is_null else column.read(row))
    return values


def emit_rows(kind, row, table):
    name, columns = table
    if kind >= 30 and row.number(2) != 2:
        raise ValueError('extended row-event metadata is unsupported')
    operation = ROW_EVENTS[kind]
    count = len(columns)
    full_mask = (1 << count) - 1
    if row.length() != count or row.bitmap(count) != full_mask:
        raise ValueError(f'{name}: FULL row image required')
    if operation == 'update' and row.bitmap(count) != full_mask:
        raise ValueError(f'{name}: FULL after-image required')
    if row.done():
        raise ValueError('empty row event')
    while not row.done():
        before = row_image(row, columns)
        count_sql = 'SET @rows_changed = ROW_COUNT();'
        where = ' AND '.join(f'{col.comparison} <=> {value}' for col, value in zip(columns, before))
        if operation == 'insert':
            names = ', '.join(col.name for col in columns)
            values = ', '.join(col.assignment(value) for col, value in zip(columns, before))
            print(f'INSERT INTO {name} ({names}) VALUES ({values});')
        elif operation == 'delete':
            print(f'DELETE FROM {name} WHERE {where};')
        else:
            after = row_image(row, columns)
            if before != after:
                # Explicit after-images also suppress target ON UPDATE defaults.
                assignments = ', '.join(f'{col.name}={col.assignment(new)}' for col, new in zip(columns, after))
                print(f'UPDATE {name} SET {assignments} WHERE {where};')
            else:
                count_sql = f'SELECT COUNT(*) INTO @rows_changed FROM {name} WHERE {where};'
        print(count_sql)
        print('UPDATE mariadb_binlog_progress.row_streams '
              'SET checked=IF(@rows_changed=1, 1, NULL) WHERE stream=@row_stream;')


def partition_query(body, tables):
    header = Fields(body)
    header.take(8)
    name_length = header.number(1)
    if header.number(2):
        raise ValueError('partition query has a source error code')
    status_length = header.number(2)
    header.take(status_length)
    database = header.take(name_length).decode('utf-8')
    if header.take(1) != b'\0':
        raise ValueError('invalid partition query schema')
    return parse_partition_ddl(database, body[header.pos:].decode('utf-8'), tables)


def export(manifest, start, stop, paths, partition_directory=None):
    tables = {(table['database'], table['name']): table for table in manifest}
    completed_transaction = False
    for index, path in enumerate(paths):
        with Path(path).open('rb') as log:
            if log.read(4) != b'\xfebin':
                raise ValueError('invalid binlog magic')
            end = log.seek(0, 2)
            kind, format_event, _ = read_event(log, 4, end)
            if kind != 15 or not format_event[2:52].startswith(b'10.4.') or format_event[-1:] != b'\x01':
                raise ValueError('expected a MariaDB 10.4 CRC32 log')
            position = start if index == 0 else 4
            if index == len(paths) - 1:
                end = stop
            transaction = False
            mappings = {}
            while position < end:
                try:
                    kind, body, next_position = read_event(log, position, end)
                    if kind in (3, 4, 15, 161, 163) and not transaction:
                        pass  # Stop, rotate, format, checkpoint or GTID list.
                    elif kind == 162 and not transaction and len(body) >= 13 and not body[12] & 1:
                        transaction = True
                    elif kind == 162 and not transaction and partition_directory is not None:
                        query_kind, query_body, query_end = read_event(log, next_position, end)
                        if query_kind != 2:
                            raise ValueError('expected a standalone partition query after the GTID')
                        operation = partition_query(query_body, tables)
                        if completed_transaction:
                            return Path(path).name, position
                        (partition_directory / 'partition.json').write_text(json.dumps(operation) + '\n')
                        return Path(path).name, query_end
                    elif kind == 160 and transaction:
                        pass  # Optional Annotate_rows event.
                    elif kind == 19 and transaction:
                        table_id, mapping = table_map(body, tables)
                        mappings[table_id] = mapping
                    elif kind in ROW_EVENTS and transaction:
                        row = Fields(body)
                        table_id = row.take(6)
                        flags = row.number(2)
                        if table_id not in mappings:
                            raise ValueError('row event has no table map')
                        if mappings[table_id] is not None:
                            if flags & 0x16:
                                raise ValueError('row event disables constraint checks')
                            emit_rows(kind, row, mappings[table_id])
                        if flags & 1:
                            mappings.clear()
                    elif kind == 16 and transaction:
                        transaction = False
                        completed_transaction = True
                        mappings.clear()
                    else:
                        raise ValueError(f'unsupported event {kind}; DDL and statement events stop row export')
                except ValueError as error:
                    raise ValueError(f'{Path(path).name}:{position}: {error}') from error
                position = next_position
            if transaction:
                raise ValueError(f'{Path(path).name}:{position}: range ends inside a transaction')
    return Path(paths[-1]).name, stop


if __name__ == '__main__':
    try:
        manifest = Path(sys.argv[1])
        partition_directory = manifest.parent if os.environ.get('ROW_PARTITION_DDL') == '1' else None
        filename, position = export(json.loads(manifest.read_text()), int(sys.argv[2]), int(sys.argv[3]),
                                    sys.argv[4:], partition_directory)
        (manifest.parent / 'decoded-stop').write_text(f'{filename}:{position}\n')
    except (OSError, ValueError) as error:
        sys.exit(f'Row export: {error}')
