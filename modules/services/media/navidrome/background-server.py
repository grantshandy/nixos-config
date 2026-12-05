import os
import secrets
import shutil
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

wallpaper_dir = Path(os.environ["NAVIDROME_WALLPAPERS"])
background_port = int(os.environ["NAVIDROME_BACKGROUND_PORT"])
wallpapers = tuple(
    path
    for path in wallpaper_dir.iterdir()
    if path.is_file() and path.suffix.lower() in {".jpg", ".jpeg", ".png"}
)

if not wallpapers:
    raise RuntimeError(f"No wallpapers found in {wallpaper_dir}")


class BackgroundHandler(BaseHTTPRequestHandler):
    def do_GET(self):
        wallpaper = secrets.choice(wallpapers)
        content_type = "image/png" if wallpaper.suffix.lower() == ".png" else "image/jpeg"
        self.send_response(200)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(wallpaper.stat().st_size))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        with wallpaper.open("rb") as image:
            shutil.copyfileobj(image, self.wfile)

    def log_message(self, format, *args):
        return


ThreadingHTTPServer(("127.0.0.1", background_port), BackgroundHandler).serve_forever()
