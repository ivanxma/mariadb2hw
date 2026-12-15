"""Parse a restricted RANGE partition ALTER and verify its target state."""

import json
import re

NAME = r'(?:[A-Za-z0-9_]{1,64}|`[A-Za-z0-9_]{1,64}`)'
IDENTIFIER = re.compile(r'[A-Za-z0-9_]{1,64}\Z')
NUMBER = r'(?:-?\d{1,20}|MAXVALUE)'
DEFINITION = re.compile(
    rf'\s*PARTITION\s+({NAME})\s+VALUES\s+LESS\s+THAN\s*\(\s*({NUMBER})\s*\)\s*',
    re.IGNORECASE,
)
ALTER = re.compile(rf'ALTER\s+TABLE\s+({NAME})(?:\s*\.\s*({NAME}))?\s+(.+)', re.I | re.S)
REMOVE = re.compile(r'(DROP|TRUNCATE)\s+PARTITION\s+(.+)', re.I | re.S)
ADD = re.compile(r'ADD\s+PARTITION\s*\((.*)\)', re.I | re.S)
REORGANIZE = re.compile(r'REORGANIZE\s+PARTITION\s+(.+?)\s+INTO\s*\((.*)\)', re.I | re.S)


def names(value):
    items = [item.strip() for item in value.split(',')]
    if not all(re.fullmatch(NAME, item) for item in items):
        raise ValueError('expected a list of simple partition names')
    items = [item.strip('`') for item in items]
    if len({item.lower() for item in items}) != len(items):
        raise ValueError('duplicate partition name')
    return items


def boundary(value):
    if not re.fullmatch(NUMBER, value, re.I):
        raise ValueError('expected an integer RANGE boundary or MAXVALUE')
    if value.upper() == 'MAXVALUE':
        return 'MAXVALUE'
    number = int(value)
    if not -(1 << 63) <= number < (1 << 64):
        raise ValueError('RANGE boundary is outside the integer domain')
    return str(number)


def definitions(value):
    result = []
    for item in value.split(','):
        match = DEFINITION.fullmatch(item)
        if not match:
            raise ValueError('expected PARTITION name VALUES LESS THAN (integer or MAXVALUE)')
        result.append([match[1].strip('`'), boundary(match[2])])
    return result


def parse(database, statement, tables):
    match = ALTER.fullmatch(statement.strip().removesuffix(';').rstrip())
    if not match:
        raise ValueError('only supported ALTER TABLE partition DDL can be exported')
    if match[2]:
        database, table = match[1].strip('`'), match[2].strip('`')
    else:
        table = match[1].strip('`')
    if (database, table) not in tables:
        raise ValueError(f'partition DDL is outside the selected tables: {database}.{table}')
    if operation := REMOVE.fullmatch(match[3]):
        return dict(table=table, action=operation[1].lower(), names=names(operation[2]))
    if operation := ADD.fullmatch(match[3]):
        return dict(table=table, action='add', definitions=definitions(operation[1]))
    if operation := REORGANIZE.fullmatch(match[3]):
        return dict(table=table, action='reorganize', names=names(operation[1]),
                    definitions=definitions(operation[2]))
    raise ValueError('expected ADD, REORGANIZE, DROP or TRUNCATE PARTITION')


def identifier(value):
    if not IDENTIFIER.fullmatch(value):
        raise ValueError('invalid partition or table identifier')
    return f'`{value}`'


def statement(event):
    action = event['action']
    head = f"ALTER TABLE {identifier(event['table'])} "
    if action == 'drop':
        # COPY can move rows from dropped partitions instead of deleting them.
        head += 'ALGORITHM=INPLACE, '
    head += f'{action.upper()} PARTITION'
    if action in ('drop', 'truncate', 'reorganize'):
        head += ' ' + ', '.join(identifier(name) for name in event['names'])
    if action in ('add', 'reorganize'):
        definitions_sql = (f'PARTITION {identifier(name)} VALUES LESS THAN ({boundary(limit)})'
                           for name, limit in event['definitions'])
        head += (' INTO (' if action == 'reorganize' else ' (') + ', '.join(definitions_sql) + ')'
    if action not in ('add', 'reorganize', 'drop', 'truncate'):
        raise ValueError('unsupported partition operation')
    return head


def layout(query, schema, table):
    rows = query(f"""
SELECT PARTITION_METHOD, PARTITION_EXPRESSION, PARTITION_NAME, PARTITION_DESCRIPTION,
       COALESCE(SUBPARTITION_NAME, '')
FROM information_schema.PARTITIONS
WHERE BINARY TABLE_SCHEMA='{schema}' AND BINARY TABLE_NAME='{table}'
ORDER BY PARTITION_ORDINAL_POSITION, SUBPARTITION_ORDINAL_POSITION
""".strip())
    result = []
    expression = None
    for row in rows:
        method, column, name, limit, subpartition = row.split('\t')
        column = column.strip('`')
        if method != 'RANGE' or subpartition or not IDENTIFIER.fullmatch(column):
            raise ValueError('target needs single-column, unsubpartitioned RANGE partitioning')
        if expression is not None and expression != column:
            raise ValueError('inconsistent partition expression')
        expression = column
        result.append([name, boundary(limit)])
    if not result:
        raise ValueError('no target partitions found')
    return {'column': expression, 'partitions': result}


def proposed(layout_before, event):
    before = layout_before['partitions']
    action = event['action']
    by_name = {name.lower(): index for index, (name, _) in enumerate(before)}
    try:
        indexes = sorted(by_name[name.lower()] for name in event.get('names', []))
    except KeyError as error:
        raise ValueError(f'missing target partition {error.args[0]}') from error
    if action == 'truncate':
        return layout_before
    if action == 'add':
        after = before + event['definitions']
    elif action == 'drop':
        after = [item for index, item in enumerate(before) if index not in indexes]
    else:
        first, last = indexes[0], indexes[-1]
        new = event['definitions']
        if indexes != list(range(first, last + 1)) or new[-1][1] != before[last][1]:
            raise ValueError('REORGANIZE requires contiguous partitions with an unchanged upper boundary')
        after = before[:first] + new + before[last + 1:]
        if after == before:
            raise ValueError('REORGANIZE has no verifiable layout change')
    limits = [float('inf') if limit == 'MAXVALUE' else int(limit) for _, limit in after]
    if not after or len({name.lower() for name, _ in after}) != len(after) or any(
        left >= right for left, right in zip(limits, limits[1:])
    ):
        raise ValueError('resulting partition layout has duplicate names or invalid RANGE bounds')
    return {'column': layout_before['column'], 'partitions': after}


def row_counts(query, event, current):
    table = identifier(event['table'])
    total = int(query(f'SELECT COUNT(*) FROM {table}')[0])
    counts = {}
    if event['action'] in ('drop', 'truncate'):
        available = {name.lower() for name, _ in current['partitions']}
        for name in event['names']:
            if name.lower() in available:
                counts[name] = int(query(f'SELECT COUNT(*) FROM {table} PARTITION ({identifier(name)})')[0])
    return {'total': total, 'affected': counts}


def make_plan(query, schema, event):
    prior = layout(query, schema, event['table'])
    after = proposed(prior, event)
    counts = row_counts(query, event, prior)
    expected_counts = dict(total=counts['total'] - sum(counts['affected'].values()),
                           affected={name: 0 for name in counts['affected']}
                           if event['action'] == 'truncate' else {})
    return {'before': {'layout': prior, 'counts': counts},
            'after': {'layout': after, 'counts': expected_counts}}


def current_state(query, schema, event):
    current = layout(query, schema, event['table'])
    return {'layout': current, 'counts': row_counts(query, event, current)}


def as_hex(plan):
    return json.dumps(plan, sort_keys=True, separators=(',', ':')).encode().hex()
