"""Fingerprint a captured MariaDB binary log through a checkpoint."""

import hashlib
import sys
from pathlib import Path


def fingerprint(path, position):
    with path.open('rb') as stream:
        first = bytearray(stream.read(min(position, 23)))
        if first[:4] != b'\xfebin' or len(first) != min(position, 23):
            raise ValueError('invalid or incomplete binary log header')
        # The format event can be marked as in use while a binlog is open.
        if len(first) > 21 and first[8] == 15:
            first[21] &= ~1
        digest = hashlib.sha256(first)
        remaining = position - len(first)
        while remaining:
            block = stream.read(min(remaining, 1024 * 1024))
            if not block:
                raise ValueError('binary log ends before the checkpoint')
            digest.update(block)
            remaining -= len(block)
        return 'sha256:' + digest.hexdigest()


if __name__ == '__main__':
    try:
        print(fingerprint(Path(sys.argv[1]), int(sys.argv[2])))
    except (OSError, ValueError) as error:
        sys.exit(f'Binlog checkpoint: {error}')
