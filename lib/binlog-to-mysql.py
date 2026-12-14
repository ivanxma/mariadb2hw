"""Remove MariaDB replay metadata from a statement-only mariadb-binlog dump."""

import re
import shutil
import struct
import sys
import tempfile
from pathlib import Path

# MariaDB's numeric sql_mode values include modes MySQL 8.0 removed.
MYSQL_MODES = {
    0: "REAL_AS_FLOAT", 1: "PIPES_AS_CONCAT", 2: "ANSI_QUOTES",
    3: "IGNORE_SPACE", 5: "ONLY_FULL_GROUP_BY", 6: "NO_UNSIGNED_SUBTRACTION",
    7: "NO_DIR_IN_CREATE", 18: "ANSI", 19: "NO_AUTO_VALUE_ON_ZERO",
    20: "NO_BACKSLASH_ESCAPES", 21: "STRICT_TRANS_TABLES", 22: "STRICT_ALL_TABLES",
    23: "NO_ZERO_IN_DATE", 24: "NO_ZERO_DATE", 25: "ALLOW_INVALID_DATES",
    26: "ERROR_FOR_DIVISION_BY_ZERO", 27: "TRADITIONAL", 29: "HIGH_NOT_PRECEDENCE",
    30: "NO_ENGINE_SUBSTITUTION", 31: "PAD_CHAR_TO_FULL_LENGTH",
}
NO_AUTO_CREATE_USER = 1 << 28
MYSQL_MODE_MASK = sum(1 << bit for bit in MYSQL_MODES) | NO_AUTO_CREATE_USER

SERVER_METADATA = re.compile(
    rb"/\*M?![0-9]+ SET (?:@@(?:session\.)?)?"
    rb"(?:max_(?:insert_)?delayed_threads|skip_replication|skip_parallel_replication|"
    rb"gtid_domain_id|gtid_seq_no|server_id|gtid_triplet|gtid_multi_engine)"
    rb"=[0-9'\-]+\s*\*/",
    re.IGNORECASE,
)
# A statement-only import uses an ordinary client connection. These replay
# controls require replication-specific privileges on MySQL.
REPLAY_CONTROL = re.compile(
    rb"(?:/\*!50530 SET @@SESSION\.PSEUDO_SLAVE_MODE=[01]\*/|"
    rb"SET @@session\.pseudo_thread_id=[0-9]+)", re.IGNORECASE,
)
SQL_MODE = re.compile(rb"SET @@session\.sql_mode=([0-9]+)", re.IGNORECASE)
FLAG_NAMES = (
    rb"foreign_key_checks|sql_auto_is_null|unique_checks|autocommit|"
    rb"explicit_defaults_for_timestamp|check_constraint_checks|sql_if_exists|"
    rb"system_versioning_insert_history"
)
FLAG = rb"@@session\.(?:" + FLAG_NAMES + rb")=[01]"
SESSION_FLAGS = re.compile(rb"SET " + FLAG + rb"(?:, ?" + FLAG + rb")*", re.IGNORECASE)
MARIADB_FLAGS = {
    b"@@session.check_constraint_checks": b"1",
    b"@@session.sql_if_exists": b"0",
    b"@@session.system_versioning_insert_history": b"0",
}
TOKENS = re.compile(rb"/\*!\*/;|/\*|\*/|--(?=\s)|#|['\"`\\;]")

# MariaDB's reader can silently omit row events with --base64-output=never.
# Inspect the wire headers before relying on its statement-only output.
ROW_EVENTS = {19, 39, 160} | set(range(20, 26)) | set(range(30, 33)) | set(range(166, 172))
LOAD_EVENTS = {6, 8, 9, 10, 11, 12, 17, 18}
# Query and transaction events, session values, and binlog/GTID metadata.
STATEMENT_EVENTS = {1, 2, 3, 4, 5, 13, 14, 15, 16, 161, 162, 163, 165}
EVENT_HEADER = struct.Struct("<IBIIIH")


def check_events(start, stop, paths):
    for index, name in enumerate(paths):
        path = Path(name)
        with path.open("rb") as log:
            if log.read(4) != b"\xfebin":
                raise ValueError(f"{path.name} does not have a standard binlog header")
            position = start if index == 0 else 4
            end = stop if index == len(paths) - 1 else log.seek(0, 2)
            while position < end:
                log.seek(position)
                header = log.read(EVENT_HEADER.size)
                if len(header) != EVENT_HEADER.size:
                    raise ValueError(f"{path.name}:{position} has an incomplete event header")
                _, event, _, size, _, _ = EVENT_HEADER.unpack(header)
                if size < EVENT_HEADER.size or position + size > end:
                    raise ValueError(f"{path.name}:{position} is not a complete event in the range")
                if event in ROW_EVENTS:
                    raise ValueError(f"{path.name}:{position} contains a row event")
                if event in LOAD_EVENTS:
                    raise ValueError(f"{path.name}:{position} requires LOAD DATA side files")
                if event == 164:
                    raise ValueError(f"{path.name} is encrypted and cannot be read locally")
                if event not in STATEMENT_EVENTS:
                    raise ValueError(f"{path.name}:{position} contains unsupported event type {event}")
                position += size


class SqlBoundary:
    """Track multi-line statements so their contents pass through untouched."""

    def __init__(self):
        self.delimiter = b";"
        self.pending = False
        self.quote = None
        self.comment = False
        self.no_backslash_escapes = False
        self.ansi_quotes = False
        self.timestamp_defaults = None

    def scan(self, line):
        offset = 0
        for match in TOKENS.finditer(line):
            if match.start() < offset:
                continue
            token = match.group()
            if self.quote:
                if (token == b"\\" and self.quote != b"`" and not self.no_backslash_escapes
                        and not (self.quote == b'"' and self.ansi_quotes)):
                    offset = match.end() + 1
                    continue
                if token == self.quote:
                    if line[match.end():match.end() + 1] == token:
                        offset = match.end() + 1
                        continue
                    self.quote = None
            elif self.comment:
                if token == b"*/":
                    self.comment = False
            else:
                self.pending = self.pending or bool(line[offset:match.start()].strip())
                if token in (b"--", b"#"):
                    return
                if token == self.delimiter:
                    self.pending = False
                elif token == b"/*":
                    self.comment = True
                    self.pending = self.pending or line[match.end():match.end() + 1] == b"!"
                elif token in (b"'", b'"', b"`"):
                    self.quote = token
                    self.pending = True
            offset = match.end()
        if not self.comment and not self.quote:
            self.pending = self.pending or bool(line[offset:].strip())

    def convert(self, line):
        if not self.pending and not self.comment:
            text = line.strip()
            if text in (b"DELIMITER ;", b"DELIMITER /*!*/;"):
                self.delimiter = text.split()[1]
                return line
            if text.startswith(b"/*M!999999") and b"enable the sandbox mode" in text:
                return b""
            if text.endswith(self.delimiter):
                stmt = text[:-len(self.delimiter)].rstrip()
                if SERVER_METADATA.fullmatch(stmt) or REPLAY_CONTROL.fullmatch(stmt):
                    return b""
                if match := SQL_MODE.fullmatch(stmt):
                    mode = int(match.group(1))
                    if mode & ~MYSQL_MODE_MASK:
                        raise ValueError(f"unsupported MariaDB sql_mode flags: {mode & ~MYSQL_MODE_MASK:#x}")
                    self.no_backslash_escapes = bool(mode & (1 << 20))
                    self.ansi_quotes = bool(mode & (1 << 2))
                    names = ",".join(name for bit, name in MYSQL_MODES.items() if mode & (1 << bit))
                    return b"SET @@session.sql_mode='" + names.encode() + b"'" + self.delimiter + b"\n"
                if SESSION_FLAGS.fullmatch(stmt):
                    flags = []
                    for flag in stmt[4:].split(b","):
                        name, value = flag.strip().lower().split(b"=")
                        if name == b"@@session.explicit_defaults_for_timestamp":
                            if self.timestamp_defaults not in (None, value):
                                raise ValueError("explicit_defaults_for_timestamp changed within the binlog range")
                            self.timestamp_defaults = value
                        elif name not in MARIADB_FLAGS:
                            flags.append(flag.strip())
                        elif value != MARIADB_FLAGS[name]:
                            raise ValueError(f"MySQL cannot replay sessions with {name.decode()}={value.decode()}")
                    return b"SET " + b", ".join(flags) + self.delimiter + b"\n" if flags else b""
        self.scan(line)
        return line


def main():
    if sys.argv[1] == "--check":
        check_events(int(sys.argv[2]), int(sys.argv[3]), sys.argv[4:])
        return
    boundary = SqlBoundary()
    # MySQL can only set explicit_defaults_for_timestamp outside a transaction.
    with tempfile.TemporaryFile(dir=sys.argv[1]) as body:
        for line in sys.stdin.buffer:
            body.write(boundary.convert(line))
        if boundary.timestamp_defaults is not None:
            sys.stdout.buffer.write(b"SET SESSION explicit_defaults_for_timestamp=" + boundary.timestamp_defaults + b";\n")
        body.seek(0)
        shutil.copyfileobj(body, sys.stdout.buffer)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError) as error:
        sys.exit(f"MySQL binlog conversion: {error}")
