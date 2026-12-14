"""Find MySQL Community 8.0 Linux x86_64 tarballs in Oracle's download catalog."""

import re
import sys
import urllib.request

CURRENT = "https://dev.mysql.com/downloads/mysql/8.0.html?os=2"
ARCHIVE = "https://downloads.mysql.com/archives/community/"
FILE_PATTERN = re.compile(
    r"\((mysql-(8\.0\.\d+)-linux-glibc2\.(12|17|28)-x86_64"
    r"(-minimal)?\.tar\.(?:xz|gz))\)</td>\s*<td[^>]*>\s*"
    r'MD5:\s*<code class="md5">([0-9a-fA-F]{32})</code>'
)


def fetch(url):
    with urllib.request.urlopen(url, timeout=20) as response:
        return response.read().decode("utf-8")


def catalog(version, source, download_base):
    return [
        (bool(minimal), int(glibc), download_base + filename, checksum.lower())
        for filename, release, glibc, minimal, checksum in FILE_PATTERN.findall(fetch(source))
        if release == version
    ]


def main():
    if len(sys.argv) == 1:
        archive = fetch(ARCHIVE + "?os=2")
        current = fetch(CURRENT)
        releases = set(re.findall(r'<option\s+value="(8\.0\.\d+)"', archive))
        releases.update(match[1] for match in FILE_PATTERN.findall(current))
        if not releases:
            raise ValueError("no MySQL 8.0 releases found")
        ga_releases = [version for version in releases if int(version.rsplit(".", 1)[1]) >= 11]
        for version in sorted(ga_releases, key=lambda item: int(item.rsplit(".", 1)[1]), reverse=True):
            print(version)
        return

    version = sys.argv[1]
    if not re.fullmatch(r"8\.0\.[0-9]+", version) or int(version.rsplit(".", 1)[1]) < 11:
        raise ValueError("choose a MySQL 8.0 GA version (8.0.11 or later)")
    packages = catalog(
        version, ARCHIVE + f"?version={version}&os=2",
        "https://downloads.mysql.com/archives/get/p/23/file/",
    )
    if not packages:
        packages = catalog(version, CURRENT, "https://cdn.mysql.com/Downloads/MySQL-8.0/")
    if not packages:
        raise ValueError(f"no Linux x86_64 bin tarball found for MySQL {version}")
    _, _, url, checksum = max(packages)
    print(url, checksum)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError) as error:
        sys.exit(f"MySQL release catalog: {error}")
