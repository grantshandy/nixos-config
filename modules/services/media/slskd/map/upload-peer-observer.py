#!/usr/bin/env python3
"""Export privacy-preserving geographic cells for the peers slskd uploads to.

slskd calls this over HTTP for every completed upload (an `UploadFileComplete`
webhook). Only the peer's username is in the event, so the address is resolved
through slskd's own API while the peer is still connected, geolocated, and then
discarded: nothing but a half-degree cell is ever written to disk.
"""

import argparse
import http.server
import ipaddress
import json
import math
import os
import queue
import signal
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

import maxminddb


def label(value: object) -> str:
    return str(value).replace("\\", "\\\\").replace("\n", "\\n").replace('"', '\\"')


def atomic_write(path: str, content: str) -> None:
    os.makedirs(os.path.dirname(path), exist_ok=True)
    descriptor, temporary = tempfile.mkstemp(
        prefix=".upload-peer-observer-", dir=os.path.dirname(path), text=True
    )
    try:
        with os.fdopen(descriptor, "w", encoding="utf-8") as output:
            output.write(content)
        os.chmod(temporary, 0o644)
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def load_state(path: str) -> dict:
    empty = {
        "cells": {},
        "uploads": 0,
        "resolve_failures": 0,
        "lookup_failures": 0,
        "last_event": 0,
    }
    try:
        with open(path, encoding="utf-8") as source:
            state = json.load(source)
    except (FileNotFoundError, json.JSONDecodeError):
        return empty
    if not isinstance(state, dict):
        return empty
    return {key: state.get(key, value) for key, value in empty.items()}


def save_state(path: str, state: dict) -> None:
    atomic_write(path, json.dumps(state, separators=(",", ":"), sort_keys=True) + "\n")


def render_metrics(path: str, state: dict, service: str) -> None:
    lines = [
        "# HELP service_upload_peer_last_seen_seconds Unix timestamp of the newest upload to a peer in a geographic cell.",
        "# TYPE service_upload_peer_last_seen_seconds gauge",
        "# HELP service_upload_peer_files_total Files uploaded to peers in a geographic cell.",
        "# TYPE service_upload_peer_files_total counter",
        "# HELP service_upload_peer_bytes_total Bytes uploaded to peers in a geographic cell.",
        "# TYPE service_upload_peer_bytes_total counter",
        "# HELP service_upload_peer_average_speed_bytes_per_second Mean of valid completed-upload speeds in a geographic cell.",
        "# TYPE service_upload_peer_average_speed_bytes_per_second gauge",
    ]
    for cell in state["cells"].values():
        labels = {
            "service": service,
            "cell": cell["cell"],
            "country": cell["country"],
            "region": cell["region"],
            "city": cell["city"],
            "label": cell["label"],
            "latitude": cell["latitude"],
            "longitude": cell["longitude"],
        }
        encoded = ",".join(f'{key}="{label(value)}"' for key, value in labels.items())
        lines.append(
            f"service_upload_peer_last_seen_seconds{{{encoded}}} {cell['last_seen']}"
        )
        lines.append(f"service_upload_peer_files_total{{{encoded}}} {cell['files']}")
        lines.append(f"service_upload_peer_bytes_total{{{encoded}}} {cell['bytes']}")
        if cell.get("speed_samples", 0) > 0:
            lines.append(
                f"service_upload_peer_average_speed_bytes_per_second{{{encoded}}} "
                f"{cell['speed_sum'] / cell['speed_samples']}"
            )
    tag = f'service="{label(service)}"'
    lines.extend(
        [
            "# HELP upload_peer_observer_uploads_total Completed uploads observed.",
            "# TYPE upload_peer_observer_uploads_total counter",
            f'upload_peer_observer_uploads_total{{{tag}}} {state["uploads"]}',
            "# HELP upload_peer_observer_resolve_failures_total Uploads whose peer address could no longer be resolved.",
            "# TYPE upload_peer_observer_resolve_failures_total counter",
            f'upload_peer_observer_resolve_failures_total{{{tag}}} {state["resolve_failures"]}',
            "# HELP upload_peer_observer_geo_lookup_failures_total Resolved peer addresses absent from the location database.",
            "# TYPE upload_peer_observer_geo_lookup_failures_total counter",
            f'upload_peer_observer_geo_lookup_failures_total{{{tag}}} {state["lookup_failures"]}',
            "# HELP upload_peer_observer_unique_cells Number of retained geographic cells.",
            "# TYPE upload_peer_observer_unique_cells gauge",
            f'upload_peer_observer_unique_cells{{{tag}}} {len(state["cells"])}',
            "# HELP upload_peer_observer_last_event_timestamp_seconds Unix timestamp of the newest observed upload.",
            "# TYPE upload_peer_observer_last_event_timestamp_seconds gauge",
            f'upload_peer_observer_last_event_timestamp_seconds{{{tag}}} {state["last_event"]}',
        ]
    )
    atomic_write(path, "\n".join(lines) + "\n")


class Locator:
    def __init__(self, path: str):
        self.path = path
        self.inode = None
        self.database = None

    def lookup(self, address: ipaddress.IPv4Address):
        # The updater replaces the MMDB atomically; reopen the mmap when the
        # file changes so new lookups use the current release.
        inode = os.stat(self.path).st_ino
        if self.database is None or inode != self.inode:
            database = maxminddb.open_database(self.path)
            if self.database is not None:
                self.database.close()
            self.database = database
            self.inode = inode

        record = self.database.get(str(address))
        if not record or not isinstance(record.get("latitude"), (int, float)) or not isinstance(record.get("longitude"), (int, float)):
            return None
        return (
            record.get("country_code") or "",
            record.get("state2") or record.get("state1") or "",
            record.get("city") or "",
            record["latitude"],
            record["longitude"],
        )


def peer_upload(event: dict):
    """Pull the peer's username, transferred bytes, and speed out of a webhook body.

    Webhook bodies carry the serialised event itself; tolerate a future version
    nesting it under `data` rather than silently stopping to record peers.
    """
    for candidate in (event, event.get("data") or {}):
        if not isinstance(candidate, dict):
            continue
        transfer = candidate.get("transfer") or {}
        username = transfer.get("username") or candidate.get("username")
        if not isinstance(username, str) or not username:
            continue
        size = transfer.get("bytesTransferred") or transfer.get("size") or 0
        try:
            transferred = int(size)
        except (TypeError, ValueError):
            transferred = 0
        speed = transfer.get("averageSpeed")
        # Missing, zero, and non-finite speeds cannot contribute to a useful mean.
        if isinstance(speed, bool) or not isinstance(speed, (int, float)) or not math.isfinite(speed) or speed <= 0:
            speed = None
        return username, transferred, speed
    return None


class Resolver:
    """Looks a peer's address up through slskd's API."""

    def __init__(self, api: str, attempts: int, timeout: float):
        self.api = api.rstrip("/")
        self.attempts = attempts
        self.timeout = timeout

    def resolve(self, username: str):
        url = f"{self.api}/api/v0/users/{urllib.parse.quote(username, safe='')}/endpoint"
        for attempt in range(self.attempts):
            if attempt:
                time.sleep(2)
            try:
                with urllib.request.urlopen(url, timeout=self.timeout) as response:
                    body = json.load(response)
            except (urllib.error.URLError, OSError, ValueError) as error:
                # A peer that disconnected the moment its upload finished is
                # answered with 404 and can never be resolved; retrying only
                # helps when slskd itself was briefly unavailable.
                print(f"resolving {username}: {error}", flush=True)
                continue
            try:
                return ipaddress.ip_address(body["address"])
            except (KeyError, TypeError, ValueError):
                return None
        return None


class Observer:
    def __init__(self, args):
        self.args = args
        self.state = load_state(args.state)
        self.locator = Locator(args.database)
        self.resolver = Resolver(args.api, args.resolve_attempts, args.timeout)
        self.events: queue.Queue = queue.Queue(maxsize=1024)

    def record(self, username: str, transferred: int, speed: float | None) -> None:
        now = int(time.time())
        self.state["uploads"] += 1
        self.state["last_event"] = now

        address = self.resolver.resolve(username)
        if (
            address is None
            or not isinstance(address, ipaddress.IPv4Address)
            or not address.is_global
        ):
            self.state["resolve_failures"] += 1
            self.flush()
            return

        location = self.locator.lookup(address)
        if location is None:
            self.state["lookup_failures"] += 1
            self.flush()
            return

        country, region, city, latitude, longitude = location
        cell_latitude = round(float(latitude) * 2) / 2
        cell_longitude = round(float(longitude) * 2) / 2
        cell_name = f"{cell_latitude:.1f},{cell_longitude:.1f}"
        cell = self.state["cells"].setdefault(
            cell_name,
            {
                "cell": cell_name,
                "country": country,
                "region": region,
                "city": city,
                "label": ", ".join(value for value in (city, region, country) if value),
                "latitude": f"{cell_latitude:.1f}",
                "longitude": f"{cell_longitude:.1f}",
                "files": 0,
                "bytes": 0,
                "speed_sum": 0.0,
                "speed_samples": 0,
                "last_seen": 0,
            },
        )
        cell["files"] += 1
        cell["bytes"] += transferred
        if speed is not None:
            # Older saved cells have no speed fields; start counting from now.
            cell["speed_sum"] = cell.get("speed_sum", 0.0) + speed
            cell["speed_samples"] = cell.get("speed_samples", 0) + 1
        cell["last_seen"] = now
        print(f"recorded upload to {cell['label'] or cell_name}", flush=True)
        self.flush()

    def flush(self) -> None:
        cutoff = int(time.time()) - self.args.retention_days * 86400
        self.state["cells"] = {
            name: cell
            for name, cell in self.state["cells"].items()
            if cell["last_seen"] >= cutoff
        }
        save_state(self.args.state, self.state)
        render_metrics(self.args.metrics, self.state, self.args.service)

    def work(self) -> None:
        while True:
            event = self.events.get()
            if event is None:
                return
            try:
                self.record(*event)
            except Exception as error:  # noqa: BLE001 - one bad event must not end the service
                print(f"recording upload failed: {error}", flush=True)


def handler_class(observer: Observer):
    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def do_POST(self) -> None:  # noqa: N802 - BaseHTTPRequestHandler's naming
            length = int(self.headers.get("Content-Length") or 0)
            body = self.rfile.read(length)
            # Answered before the peer lookup happens, so slskd's webhook never
            # waits on the Soulseek server and never retries a slow success.
            self.send_response(202)
            self.send_header("Content-Length", "0")
            self.end_headers()
            try:
                event = json.loads(body)
            except (ValueError, UnicodeDecodeError):
                print("ignoring unparseable webhook body", flush=True)
                return
            if not isinstance(event, dict):
                return
            upload = peer_upload(event)
            if upload is None:
                print("ignoring webhook event without a username", flush=True)
                return
            try:
                observer.events.put_nowait(upload)
            except queue.Full:
                print("dropping webhook event: queue is full", flush=True)

        def log_message(self, format: str, *args) -> None:
            pass

    return Handler


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--listen", required=True, help="address:port to serve on")
    parser.add_argument("--api", required=True, help="base URL of slskd's API")
    parser.add_argument("--service", required=True)
    parser.add_argument("--database", required=True)
    parser.add_argument("--state", required=True)
    parser.add_argument("--metrics", required=True)
    parser.add_argument("--retention-days", type=int, default=90)
    parser.add_argument("--resolve-attempts", type=int, default=3)
    parser.add_argument("--timeout", type=float, default=10.0)
    args = parser.parse_args()

    address, _, port = args.listen.rpartition(":")
    observer = Observer(args)
    # Re-render on startup so a retention expiry or a rename of the metrics
    # file does not wait for the next upload to take effect.
    observer.flush()

    worker = threading.Thread(target=observer.work, daemon=True)
    worker.start()

    server = http.server.ThreadingHTTPServer(
        (address, int(port)), handler_class(observer)
    )

    def stop(_signum, _frame):
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    server.serve_forever()
    observer.events.put(None)
    worker.join(timeout=15)
    observer.flush()


if __name__ == "__main__":
    main()
