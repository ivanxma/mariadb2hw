"""Apply one partition batch and recover the checkpoint after an interrupted load."""

import hashlib
import json
import subprocess
import sys
from pathlib import Path
from uuid import uuid4

from partition_ddl import as_hex, current_state, make_plan, statement

PROGRESS = 'mariadb_binlog_progress.row_streams'
PENDING = 'mariadb_binlog_progress.partition_pending'


class Session:
    def __init__(self, client):
        self.client = client

    def __enter__(self):
        self.process = subprocess.Popen(
            [*self.client, '--unbuffered'], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            text=True, encoding='utf-8',
        )
        return self

    def __exit__(self, *_):
        self.process.stdin.close()
        self.process.stdout.close()
        self.process.wait()

    def query(self, sql):
        sentinel = uuid4().hex
        self.process.stdin.write(f"{sql.rstrip().rstrip(';')};\nSELECT '{sentinel}';\n")
        self.process.stdin.flush()
        result = []
        for line in self.process.stdout:
            line = line.rstrip('\n')
            if line == sentinel:
                return result
            result.append(line)
        raise ValueError('MySQL session ended before the partition operation was acknowledged')


def apply(client, schema, event, stream, start, stop, sequence, digest):
    ddl = statement(event)
    lock = hashlib.sha256(f'mariadb-binlog:{stream}'.encode()).hexdigest()
    with Session(client) as session:
        query = session.query
        if query(f"SELECT GET_LOCK('{lock}', 5)") != ['1']:
            raise ValueError('another loader holds this partition stream lock')
        current = query(f"SELECT checkpoint, sequence_no, digest FROM {PROGRESS} WHERE stream='{stream}'")
        if current == [f'{stop}\t{sequence}\t{digest}']:
            print(f'Partition batch already applied through {stop}.')
            return
        previous = sequence - 1
        if not current and sequence == 1:
            pass
        elif not current or current[0].split('\t')[:2] != [start, str(previous)]:
            raise ValueError('partition batch does not follow the target checkpoint')

        query(f"""
CREATE TABLE IF NOT EXISTS {PENDING} (
    stream VARCHAR(162) CHARACTER SET ascii COLLATE ascii_bin PRIMARY KEY,
    digest CHAR(64) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    plan LONGTEXT CHARACTER SET ascii NOT NULL
) ENGINE=InnoDB
""")
        existing = query(f"SELECT digest, HEX(plan) FROM {PENDING} WHERE stream='{stream}'")
        if existing:
            saved_digest, plan_hex = existing[0].split('\t')
            if saved_digest != digest:
                raise ValueError('a different partition batch is already pending for this stream')
            plan = json.loads(bytes.fromhex(plan_hex))
        else:
            plan = make_plan(query, schema, event)
            print(f"Partition operation {event['action']} on {schema}.{event['table']}; "
                  f"rows to remove: {sum(plan['before']['counts']['affected'].values())}.", flush=True)
            query(f"INSERT INTO {PENDING} VALUES ('{stream}', '{digest}', X'{as_hex(plan)}')")

        state = current_state(query, schema, event)
        if state != plan['after']:
            if state != plan['before']:
                raise ValueError('target partition layout or row counts differ from both recorded states')
            if event['action'] == 'drop' and query('SELECT @@SESSION.old_alter_table') != ['0']:
                raise ValueError('DROP PARTITION requires old_alter_table=OFF to preserve deletion semantics')
            # Execute in the lock-holding session. ALTER commits independently.
            query(ddl)
            if current_state(query, schema, event) != plan['after']:
                raise ValueError('partition DDL completed but target layout or row counts differ from the plan')

        query(f"""
SET SESSION sql_mode='STRICT_ALL_TABLES,NO_ENGINE_SUBSTITUTION';
START TRANSACTION;
INSERT INTO {PROGRESS} VALUES ('{stream}', '{start}', 0, '', 1)
ON DUPLICATE KEY UPDATE stream=stream;
UPDATE {PROGRESS}
SET checked=IF(sequence_no={previous} AND checkpoint='{start}', 1, NULL),
    checkpoint='{stop}', sequence_no={sequence}, digest='{digest}'
WHERE stream='{stream}';
DELETE FROM {PENDING} WHERE stream='{stream}' AND digest='{digest}';
COMMIT
""")
        print(f'Applied partition batch through {stop}.')


if __name__ == '__main__':
    try:
        path, manifest_path, schema, stream, start, stop, seq, digest, *client = sys.argv[1:]
        event = json.loads(Path(path).read_text())
        manifest = json.loads(Path(manifest_path).read_text())
        if not any(table['name'] == event['table'] for table in manifest):
            raise ValueError('partition table is absent from the schema manifest')
        apply(client, schema, event, stream, start, stop, int(seq), digest)
    except (OSError, ValueError, KeyError) as error:
        sys.exit(f'Partition load: {error}')
