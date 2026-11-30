#!/usr/bin/env python3
"""Download and atomically install sapics/ip-location-db's IPv4 city MMDB."""

import argparse
import hashlib
import os
import tempfile
import urllib.request

import maxminddb


def download(url: str, destination: str) -> None:
    request = urllib.request.Request(
        url, headers={"User-Agent": "nixos-peer-observer/1"}
    )
    with (
        urllib.request.urlopen(request, timeout=120) as response,
        open(destination, "wb") as output,
    ):
        while chunk := response.read(1024 * 1024):
            output.write(chunk)


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--database", required=True)
    parser.add_argument("--url", required=True)
    parser.add_argument("--checksum-url", required=True)
    args = parser.parse_args()

    directory = os.path.dirname(args.database)
    os.makedirs(directory, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=directory) as temporary:
        candidate = os.path.join(temporary, "city.mmdb")
        checksum_file = os.path.join(temporary, "city.mmdb.sha256")
        download(args.url, candidate)
        download(args.checksum_url, checksum_file)

        with open(checksum_file, encoding="ascii") as source:
            expected = source.read().split()[0].lower()
        digest = hashlib.sha256()
        with open(candidate, "rb") as source:
            while chunk := source.read(1024 * 1024):
                digest.update(chunk)
        if digest.hexdigest() != expected:
            raise RuntimeError("downloaded geolocation database failed its SHA-256 check")

        # Reject a damaged or wrong-format release before replacing the live DB.
        with maxminddb.open_database(candidate) as database:
            metadata = database.metadata()
            if metadata.ip_version != 4 or metadata.database_type != "city ipv4":
                raise RuntimeError("downloaded geolocation database is not an IPv4 city MMDB")

        os.chmod(candidate, 0o644)
        os.replace(candidate, args.database)

    # The old SQLite index is no longer needed once the MMDB is in place.
    legacy_database = os.path.splitext(args.database)[0] + ".sqlite"
    if os.path.exists(legacy_database):
        os.unlink(legacy_database)


if __name__ == "__main__":
    main()
