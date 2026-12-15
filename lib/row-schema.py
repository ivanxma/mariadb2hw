"""Capture and validate the schema used to interpret a range of row events."""

import argparse
import json
import re
import subprocess
import sys
from pathlib import Path

IDENTIFIER = re.compile(r'[A-Za-z0-9_]{1,64}\Z')
INTEGER = {'tinyint', 'smallint', 'mediumint', 'int', 'bigint'}
TEMPORAL = {'date', 'datetime', 'timestamp', 'time', 'year'}
TEXT = {'char', 'varchar', 'tinytext', 'text', 'mediumtext', 'longtext'}
BINARY = {'binary', 'varbinary', 'tinyblob', 'blob', 'mediumblob', 'longblob'}
SUPPORTED = INTEGER | TEMPORAL | TEXT | BINARY | {'float', 'double', 'decimal', 'bit', 'enum', 'set'}


def query(client, sql):
    return subprocess.check_output([*client, '--execute', sql], text=True, encoding='utf-8')


def table_list(selection):
    tables = [item.split('.') for item in selection.split(',')]
    if not tables or any(len(item) != 2 or not all(IDENTIFIER.fullmatch(part) for part in item)
                         for item in tables):
        raise ValueError('Use a comma-separated list of schema.table names with letters, digits or underscores')
    if len({item[0] for item in tables}) != 1:
        raise ValueError('Select tables from one source schema per stream')
    if len({tuple(item) for item in tables}) != len(tables):
        raise ValueError('A table occurs more than once in the selection')
    return sorted(tables)


def read_tables(client, names, target=False):
    result = []
    selected = {tuple(item) for item in names}
    for database, name in names:
        if not IDENTIFIER.fullmatch(database) or not IDENTIFIER.fullmatch(name):
            raise ValueError('Invalid table identifier in schema manifest')
        rows = query(client, f"""
SELECT HEX(c.COLUMN_NAME), c.DATA_TYPE, HEX(c.COLUMN_TYPE), c.IS_NULLABLE,
       COALESCE(c.CHARACTER_SET_NAME, '-'), COALESCE(c.CHARACTER_OCTET_LENGTH, 0),
       COALESCE(c.NUMERIC_PRECISION, 0), COALESCE(c.NUMERIC_SCALE, 0),
       COALESCE(c.DATETIME_PRECISION, 0), COALESCE(k.ORDINAL_POSITION, 0), HEX(c.EXTRA)
FROM information_schema.COLUMNS c
JOIN information_schema.TABLES t
  ON t.TABLE_SCHEMA=c.TABLE_SCHEMA AND t.TABLE_NAME=c.TABLE_NAME AND t.ENGINE='InnoDB'
LEFT JOIN information_schema.KEY_COLUMN_USAGE k
  ON k.TABLE_SCHEMA=c.TABLE_SCHEMA AND k.TABLE_NAME=c.TABLE_NAME
  AND k.COLUMN_NAME=c.COLUMN_NAME AND k.CONSTRAINT_NAME='PRIMARY'
WHERE BINARY c.TABLE_SCHEMA='{database}' AND BINARY c.TABLE_NAME='{name}'
ORDER BY c.ORDINAL_POSITION
""")
        columns = []
        for record in rows.splitlines():
            column, kind, declared, nullable, charset, width, precision, scale, fsp, pk, extra = record.split('\t')
            column, declared, extra = (bytes.fromhex(value).decode('utf-8') for value in (column, declared, extra))
            if kind not in SUPPORTED or 'GENERATED' in extra.upper().split():
                raise ValueError(f'{database}.{name}.{column}: unsupported column definition {declared} {extra}')
            if kind in INTEGER | {'year'}:
                declared = re.sub(r'\(\d+\)', '', declared, count=1)
            charset = 'utf8mb3' if charset == 'utf8' else charset
            if charset != '-' and not IDENTIFIER.fullmatch(charset):
                raise ValueError(f'{database}.{name}.{column}: unsupported character set {charset}')
            if kind in {'enum', 'set'}:
                # Values are applied by ordinal. The manifest also compares the declared labels.
                width = 0
            if kind != 'decimal':
                # The servers report integer and float precision differently.
                # Their declarations (including signedness) determine the encoding.
                precision = scale = 0
            columns.append(dict(name=column, kind=kind, declared=declared, nullable=nullable == 'YES',
                                charset=charset, width=int(width), precision=int(precision), scale=int(scale),
                                fsp=int(fsp), pk=int(pk)))
        if not columns or not any(column['pk'] for column in columns):
            raise ValueError(f'{database}.{name}: expected an InnoDB base table with a primary key')
        if target and query(client, f"""
SELECT COUNT(*) FROM information_schema.TRIGGERS
WHERE BINARY EVENT_OBJECT_SCHEMA='{database}' AND BINARY EVENT_OBJECT_TABLE='{name}'
""").strip() != '0':
            raise ValueError(f'{database}.{name}: target triggers are unsupported')
        parents = query(client, f"""
SELECT HEX(UNIQUE_CONSTRAINT_SCHEMA), HEX(REFERENCED_TABLE_NAME)
FROM information_schema.REFERENTIAL_CONSTRAINTS
WHERE BINARY CONSTRAINT_SCHEMA='{database}' AND BINARY TABLE_NAME='{name}'
  AND (UPDATE_RULE IN ('CASCADE', 'SET NULL', 'SET DEFAULT')
       OR DELETE_RULE IN ('CASCADE', 'SET NULL', 'SET DEFAULT'))
""")
        for line in parents.splitlines():
            parent = tuple(bytes.fromhex(field).decode('utf-8') for field in line.split('\t'))
            if parent not in selected:
                raise ValueError(f'{database}.{name}: include its cascading parent {".".join(parent)}')
        result.append(dict(database=database, name=name, columns=columns))
    return result


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('action', choices=['capture', 'verify', 'database'])
    parser.add_argument('manifest', type=Path)
    parser.add_argument('selection')
    parser.add_argument('client', nargs=argparse.REMAINDER)
    args = parser.parse_args()
    if args.action == 'database':
        print(json.loads(args.manifest.read_text())[0]['database'])
        return
    if args.action == 'capture':
        previous = json.loads(args.manifest.read_text()) if args.manifest.is_file() else None
        names = table_list(args.selection) if args.selection else [
            [table['database'], table['name']] for table in previous
        ]
        actual = read_tables(args.client, names)
        if previous is not None and actual != previous:
            raise ValueError('Source table selection or schema changed since the previous row batch')
        print(json.dumps(actual, ensure_ascii=True, indent=2))
    else:
        expected = json.loads(args.manifest.read_text())
        names = [(args.selection, table['name']) for table in expected]
        actual = read_tables(args.client, names, target=True)
        for source, target in zip(expected, actual):
            if len(source['columns']) != len(target['columns']):
                raise ValueError(f"Target column count differs for {target['name']}")
            for incoming, existing in zip(source['columns'], target['columns']):
                differences = ', '.join(key for key in incoming if incoming[key] != existing[key])
                if differences:
                    raise ValueError(f"Target schema differs for {target['name']}.{incoming['name']} ({differences})")


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f'Row schema: {error}')
