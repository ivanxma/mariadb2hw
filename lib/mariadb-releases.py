"""List stable-series MariaDB releases that have a Linux x86_64 server tarball."""

import concurrent.futures
import json
import re
import sys
import urllib.request


API = "https://downloads.mariadb.org/rest-api/mariadb/"


def fetch(path=""):
    with urllib.request.urlopen(API + path, timeout=20) as response:
        return json.load(response)


def bintar_releases(series):
    for version, release in fetch(series)["releases"].items():
        if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
            continue
        archive = f"mariadb-{version}-linux-systemd-x86_64.tar.gz"
        if any(item["file_name"] == archive for item in release["files"]):
            yield version


def main():
    series = [
        item["release_id"]
        for item in fetch()["major_releases"]
        if item["release_status"] == "Stable"
        and re.fullmatch(r"[0-9]+\.[0-9]+", item["release_id"])
    ]
    with concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
        versions = set().union(*pool.map(lambda item: list(bintar_releases(item)), series))
    if not versions:
        raise ValueError("no Linux x86_64 server tarballs found")
    for version in sorted(versions, key=lambda item: tuple(map(int, item.split("."))), reverse=True):
        print(version)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError) as error:
        sys.exit(f"MariaDB release catalog: {error}")
