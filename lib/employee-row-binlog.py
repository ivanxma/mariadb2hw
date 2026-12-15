"""Decode MariaDB 10.4 CRC32 row events for the employees.employees sample."""

import datetime
import struct
import sys
import zlib
from pathlib import Path


HEADER = struct.Struct('<IBIIIH')
COLUMNS = ('emp_no', 'birth_date', 'first_name', 'last_name', 'gender', 'hire_date')
COLUMN_LIST = ', '.join(COLUMNS)
TABLE_MAP = b'\x09employees\0\x09employees\0\x06\x03\x0a\x0f\x0f\xfe\x0a\x06\x38\0\x40\0\xf7\x01\0'
ROW_EVENTS = {23: 'insert', 24: 'update', 25: 'delete',
              30: 'insert', 31: 'update', 32: 'delete'}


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
    checksum_header = header[:17] + bytes([header[17] & ~1]) + header[18:] if kind == 15 else header
    if zlib.crc32(checksum_header + body[:-4]) != int.from_bytes(body[-4:], 'little'):
        raise ValueError('invalid CRC32 checksum')
    return kind, body[:-4], position + size


class Fields:
    def __init__(self, data):
        self.data = data
        self.pos = 0

    def take(self, size):
        end = self.pos + size
        if end > len(self.data):
            raise ValueError('incomplete row image')
        result = self.data[self.pos:end]
        self.pos = end
        return result

    def number(self, size):
        return int.from_bytes(self.take(size), 'little')

    def row(self):
        if self.number(1) & 63:
            raise ValueError('unexpected NULL in the employee row')
        emp_no = int.from_bytes(self.take(4), 'little', signed=True)
        birth_date = self.date()
        first_name = self.text(14)
        last_name = self.text(16)
        gender = self.number(1)
        if gender not in (1, 2):
            raise ValueError('unknown gender enum value')
        return str(emp_no), birth_date, first_name, last_name, ("'M'", "'F'")[gender - 1], self.date()

    def date(self):
        value = self.number(3)
        date = datetime.date(value >> 9, (value >> 5) & 15, value & 31)
        return f"'{date.isoformat()}'"

    def text(self, limit):
        value = self.take(self.number(1))
        if len(value.decode('utf-8')) > limit:
            raise ValueError('employee name exceeds column width')
        return f"X'{value.hex()}'"


def predicate(row):
    return ' AND '.join(
        f'{column}={value}' if column not in ('first_name', 'last_name')
        else f'CAST({column} AS BINARY)={value}'
        for column, value in zip(COLUMNS, row)
    )


def emit_rows(kind, data, table_id):
    row = Fields(data)
    if table_id is None or row.take(6) != table_id:
        raise ValueError('row event without its matching employee table map')
    row.take(2)
    if kind >= 30 and row.number(2) != 2:
        raise ValueError('extended row-event metadata is unsupported')
    operation = ROW_EVENTS[kind]
    if row.number(1) != len(COLUMNS) or row.number(1) & 63 != 63:
        raise ValueError('FULL employee row image required')
    if operation == 'update' and row.number(1) & 63 != 63:
        raise ValueError('FULL employee after-image required')
    if row.pos == len(data):
        raise ValueError('empty row event')
    while row.pos < len(data):
        before = row.row()
        count_sql = 'SET @employee_rows_changed = ROW_COUNT();'
        if operation == 'insert':
            print(f'INSERT INTO employees ({COLUMN_LIST}) VALUES ({", ".join(before)});')
        elif operation == 'delete':
            print(f'DELETE FROM employees WHERE {predicate(before)};')
        else:
            after = row.row()
            if before == after:
                count_sql = ('SELECT COUNT(*) INTO @employee_rows_changed FROM employees '
                             f'WHERE {predicate(before)};')
            else:
                assignments = ', '.join(f'{column}={value}' for column, value in zip(COLUMNS, after))
                print(f'UPDATE employees SET {assignments} WHERE {predicate(before)};')
        print(count_sql)
        print('UPDATE mariadb_binlog_progress.employee_row_streams '
              'SET checked = IF(@employee_rows_changed = 1, 1, NULL) WHERE stream = @employee_stream;')


def export(start, stop, paths):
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
            table_id = None
            while position < end:
                try:
                    kind, body, next_position = read_event(log, position, end)
                    if kind in (3, 4, 15, 161, 163) and not transaction:
                        pass  # Stop, rotate, format, checkpoint or GTID list.
                    elif kind == 162 and not transaction and len(body) >= 13 and not body[12] & 1:
                        transaction = True  # Transactional MariaDB GTID, not a standalone statement.
                    elif kind == 160 and transaction:
                        pass  # Optional Annotate_rows event.
                    elif kind == 19 and transaction and body[8:] == TABLE_MAP:
                        table_id = body[:6]
                    elif kind in ROW_EVENTS and transaction:
                        emit_rows(kind, body, table_id)
                    elif kind == 16 and transaction:
                        transaction = False
                        table_id = None
                    else:
                        raise ValueError(f'unsupported event {kind}; expected only employees.employees row changes')
                except ValueError as error:
                    raise ValueError(f'{Path(path).name}:{position}: {error}') from error
                position = next_position
            if transaction:
                raise ValueError(f'{Path(path).name}:{position}: range ends inside a transaction')


if __name__ == '__main__':
    try:
        export(int(sys.argv[1]), int(sys.argv[2]), sys.argv[3:])
    except (OSError, ValueError) as error:
        sys.exit(f'Employee row export: {error}')
