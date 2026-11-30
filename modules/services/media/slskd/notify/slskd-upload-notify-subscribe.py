#!/usr/bin/env python3
import json
import os
import pathlib
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

endpoint = sys.argv[1]
state_home = pathlib.Path(os.environ.get("XDG_STATE_HOME", pathlib.Path.home() / ".local/state"))
state_dir = state_home / "slskd-notify"
cursor_file = state_dir / "cursor"
state_dir.mkdir(parents=True, exist_ok=True)

while True:
    cursor = cursor_file.read_text().strip() if cursor_file.exists() else "all"
    url = endpoint + "?since=" + urllib.parse.quote(cursor)
    try:
        with urllib.request.urlopen(url, timeout=90) as response:
            for raw_line in response:
                event = json.loads(raw_line)
                if event.get("event") != "message":
                    continue

                subprocess.run(
                    [
                        "notify-send",
                        "--app-name=Soulseek",
                        "--icon=folder-music-symbolic",
                        event.get("title", "Soulseek upload"),
                        event.get("message", "Upload completed"),
                    ],
                    check=True,
                )
                cursor_file.write_text(event["id"] + "\n")
    except urllib.error.HTTPError as error:
        # A cursor older than ntfy's cache can no longer be resolved. In
        # that case, replay the remaining cache and establish a new one.
        if error.code == 400:
            cursor_file.unlink(missing_ok=True)
        time.sleep(10)
    except (OSError, ValueError, json.JSONDecodeError):
        time.sleep(10)
