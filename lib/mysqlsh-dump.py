"""Build MySQL Shell commands and normalize known MariaDB dump incompatibilities."""

import argparse
import json
import re
import subprocess
import sys
from pathlib import Path

SYSTEM_SCHEMAS = {'mysql', 'sys', 'performance_schema', 'information_schema'}
SQL_NAME = r"`(?:[^`]|\x60\x60)+`"
OBJECT_GRANT = re.compile(
    rf"GRANT ([A-Z][A-Z ,_]+) ON ({SQL_NAME})\.(\*|{SQL_NAME}) TO (.+)", re.I)
ACCOUNT = re.compile(r"([A-Za-z0-9_.$-]{1,32})@([A-Za-z0-9_.:%-]{1,255})\Z")
GRANTEE = re.compile(r"(['`])([A-Za-z0-9_.$-]+)\1@(['`])([A-Za-z0-9_.:%-]+)\3")
OLD_MODE = re.compile(
    rb"(?m)^(/\*!50003 SET @saved_sql_mode[ \t]*=[ \t]*@@sql_mode \*/[ \t]*;{1,2}\r?\n"
    rb"/\*!50003 SET sql_mode[ \t]*=[ \t]*')([A-Z_,]+)(' \*/[ \t]*;{1,2}[ \t]*\r?$)"
)
APP_PRIVILEGES = {
    'ALL PRIVILEGES', 'SELECT', 'INSERT', 'UPDATE', 'DELETE', 'CREATE', 'DROP', 'REFERENCES',
    'INDEX', 'ALTER', 'CREATE TEMPORARY TABLES', 'LOCK TABLES', 'EXECUTE', 'CREATE VIEW',
    'SHOW VIEW', 'CREATE ROUTINE', 'ALTER ROUTINE', 'EVENT', 'TRIGGER',
}


def normalize(directory):
    def remove_mode(match):
        modes = match[2].split(b',')
        return match[1] + b','.join(mode for mode in modes if mode != b'NO_AUTO_CREATE_USER') + match[3]

    for path in directory.glob('*.sql'):
        original = path.read_bytes()
        result = OLD_MODE.sub(remove_mode, original)
        if original != result:
            path.write_bytes(result)


def sql_identifier(identifier):
    return identifier[1:-1].replace('``', '`')


def collect_accounts(directory, accounts, client):
    metadata = json.loads((directory / '@.json').read_text())
    schemas = set(metadata['schemas']) - SYSTEM_SCHEMAS
    exported = []
    for account in sorted(set(accounts)):
        parsed = ACCOUNT.fullmatch(account)
        if not parsed or parsed[1] in ('root', 'mysql', 'mariadb.sys', 'mysql.sys',
                                      'mysql.session', 'mysql.infoschema'):
            raise ValueError('Use an explicitly selected non-system application user in USER@HOST format')
        user, host = parsed.groups()
        result = subprocess.check_output(
            [*client, '--execute', f"SHOW GRANTS FOR '{user}'@'{host}'"], text=True, encoding='utf-8')
        grants = []
        for line in result.splitlines():
            if re.match(r'^GRANT USAGE ON \*\.\* TO ', line, re.I):
                continue
            match = OBJECT_GRANT.fullmatch(line)
            if not match:
                raise ValueError(f'{account}: only application schema and table grants can be exported')
            privileges = [value.strip().upper() for value in match[1].split(',')]
            schema = sql_identifier(match[2])
            table = '*' if match[3] == '*' else sql_identifier(match[3])
            recipient = GRANTEE.match(match[4])
            if (not recipient or (recipient[2], recipient[4]) != (user, host) or
                    not set(privileges) <= APP_PRIVILEGES or schema not in schemas):
                raise ValueError(f'{account}: grant is outside the selected schemas or uses unsupported privileges')
            tail = match[4][recipient.end():].strip()
            if tail not in ('', 'WITH GRANT OPTION'):
                raise ValueError(f'{account}: unsupported clauses on an application grant')
            grants.append(dict(schema=schema, table=table, privileges=privileges, grantOption=bool(tail)))
        exported.append(dict(user=user, host=host, grants=grants))
    (directory / 'mariadb-accounts.json').write_text(json.dumps(exported, indent=2) + '\n')


def make_dump(args):
    if set(args.include_schema) & SYSTEM_SCHEMAS:
        raise ValueError('System schemas are excluded from full dumps')
    options = dict(users=False, events=args.events, triggers=args.triggers, routines=args.routines,
                   ocimds=args.heatwave, threads=args.threads, targetVersion=args.target_version,
                   includeSchemas=args.include_schema, compatibility=args.compatibility,
                   consistent=True, showProgress=False)
    print(f'util.dumpInstance({json.dumps(str(args.directory))}, {json.dumps(options)});')


def make_load(args):
    metadata = json.loads((args.directory / '@.json').read_text())
    if args.heatwave and not metadata.get('mdsCompatibility'):
        raise ValueError('HeatWave requires a dump created with --heatwave')
    account_file = args.directory / 'mariadb-accounts.json'
    accounts = []
    native_users = False
    if args.users:
        if account_file.is_file():
            accounts = json.loads(account_file.read_text())
            schemas = set(metadata['schemas']) - SYSTEM_SCHEMAS
            for account in accounts:
                if not ACCOUNT.fullmatch(f"{account['user']}@{account['host']}"):
                    raise ValueError('invalid account in MariaDB account manifest')
                for grant in account['grants']:
                    if grant['schema'] not in schemas or not grant['privileges'] or not set(grant['privileges']) <= APP_PRIVILEGES:
                        raise ValueError('grant outside the dump scope or unsupported privilege in account manifest')
        elif (args.directory / '@.users.sql').is_file():
            native_users = True
        else:
            raise ValueError('no accounts in this dump; export with --include-user or omit --users')
    options = dict(loadUsers=native_users, threads=args.threads, dryRun=args.dry_run,
                   showProgress=False)
    # Shell identifies MariaDB 10.4 as a MySQL 5.6-family source. Its
    # cross-version gate rejects loading that dump into supported MySQL 8.x.
    if 'mariadb' in metadata.get('serverVersion', '').lower():
        options['ignoreVersion'] = True
    if args.progress_file is not None:
        options['progressFile'] = str(args.progress_file)
    print('(() => {')
    print(f'const accounts = {json.dumps(accounts)};')
    print('''
const session = shell.getSession();
for (const account of accounts) {
    if (session.runSql('SELECT 1 FROM mysql.user WHERE User=? AND Host=?',
            [account.user, account.host]).fetchOne()) {
        throw new Error(`Target account already exists: ${account.user}@${account.host}`);
    }
}
''')
    print(f'util.loadDump({json.dumps(str(args.directory))}, {json.dumps(options)});')
    if args.dry_run or not accounts:
        print('})();')
        return
    print(r'''
const partialRevokes = Number(session.runSql('SELECT @@GLOBAL.partial_revokes').fetchOne()[0]);
const identifier = value => '`' + value.replace(/`/g, '``') + '`';
for (const account of accounts) {
    const recipient = `'${account.user}'@'${account.host}'`;
    session.runSql(`CREATE USER ${recipient} IDENTIFIED BY RANDOM PASSWORD ACCOUNT LOCK`);
    for (const grant of account.grants) {
        let schema = grant.schema;
        if (grant.table === '*' && !partialRevokes) {
            schema = schema.replace(/[\\_%]/g, char => '\\' + char);
        }
        const table = grant.table === '*' ? '*' : identifier(grant.table);
        const option = grant.grantOption ? ' WITH GRANT OPTION' : '';
        session.runSql(`GRANT ${grant.privileges.join(', ')} ON ${identifier(schema)}.${table} TO ${recipient}${option}`);
    }
    print(`Created locked account ${account.user}@${account.host}.`);
}
''')
    print('})();')


def main():
    parser = argparse.ArgumentParser()
    actions = parser.add_subparsers(dest='action', required=True)
    dump = actions.add_parser('dump-command')
    dump.add_argument('directory', type=Path)
    dump.add_argument('--target-version', required=True)
    dump.add_argument('--threads', type=int, required=True)
    dump.add_argument('--include-schema', action='append', default=[])
    dump.add_argument('--compatibility', action='append', default=[])
    for flag in ('heatwave', 'events', 'triggers', 'routines'):
        dump.add_argument(f'--{flag}', action='store_true')
    normalize_parser = actions.add_parser('normalize')
    normalize_parser.add_argument('directory', type=Path)
    accounts = actions.add_parser('accounts')
    accounts.add_argument('directory', type=Path)
    accounts.add_argument('users')
    accounts.add_argument('client', nargs=argparse.REMAINDER)
    load = actions.add_parser('load-command')
    load.add_argument('directory', type=Path)
    load.add_argument('--threads', type=int, required=True)
    load.add_argument('--progress-file', type=Path)
    for flag in ('heatwave', 'users', 'dry-run'):
        load.add_argument(f'--{flag}', action='store_true')
    args = parser.parse_args()
    if args.action == 'normalize':
        normalize(args.directory)
    elif args.action == 'accounts':
        collect_accounts(args.directory, json.loads(args.users), args.client)
    elif args.action == 'dump-command':
        make_dump(args)
    else:
        make_load(args)


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        sys.exit(f'Full dump: {error}')
