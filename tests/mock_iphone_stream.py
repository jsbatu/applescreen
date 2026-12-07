"""Katman C doğrulama aracı: iPhone MJPEG akışını yerel 127.0.0.1:8080 üzerinde simüle eder.

Gerçek iOS uygulamasının (Katman B) üreteceği HTTP multipart/x-mixed-replace
akışını taklit ederek pc_viewer/index.html dosyasını kablosuz/telefonsuz test etmemizi sağlar.
"""

import argparse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import sys
import time


class SafeThreadingHTTPServer(ThreadingHTTPServer):
    # Windows'ta SO_REUSEADDR baska surecin portunu sessizce ezebildigi icin kapatilir
    allow_reuse_address = sys.platform != "win32"

TESTS_DIR = Path(__file__).resolve().parent
VIEWER_HTML = TESTS_DIR.parent / "pc_viewer" / "index.html"
FRAMES = [
    (TESTS_DIR / "frame1.jpg").read_bytes(),
    (TESTS_DIR / "frame2.jpg").read_bytes(),
]


class MockStreamHandler(BaseHTTPRequestHandler):
    def do_GET(self) -> None:
        if self.path in ("/", "/index.html"):
            html_bytes = VIEWER_HTML.read_bytes()
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(html_bytes)))
            self.end_headers()
            self.wfile.write(html_bytes)
            return

        if self.path != "/stream":
            self.send_response(404)
            self.end_headers()
            return

        self.send_response(200)
        self.send_header("Content-Type", "multipart/x-mixed-replace; boundary=frame")
        self.send_header("Cache-Control", "no-store, no-cache, must-revalidate")
        self.send_header("Access-Control-Allow-Origin", "*")
        self.end_headers()

        idx = 0
        try:
            while True:
                frame = FRAMES[idx % len(FRAMES)]
                idx += 1
                part_header = (
                    f"--frame\r\n"
                    f"Content-Type: image/jpeg\r\n"
                    f"Content-Length: {len(frame)}\r\n\r\n"
                ).encode("ascii")
                self.wfile.write(part_header + frame + b"\r\n")
                self.wfile.flush()
                time.sleep(1 / 15)  # Test için saniyede 15 kare (gerçek akışta 30-60 FPS)
        except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError):
            pass

    def log_message(self, format: str, *args) -> None:
        return


def main() -> None:
    parser = argparse.ArgumentParser(description="Sahte iPhone MJPEG test sunucusu")
    parser.add_argument("--port", type=int, default=8080, help="Dinlenecek yerel port (varsayilan: 8080)")
    args = parser.parse_args()

    try:
        server = SafeThreadingHTTPServer(("127.0.0.1", args.port), MockStreamHandler)
    except OSError as exc:
        print(f"[Hata] 127.0.0.1:{args.port} portu zaten kullanimda ({exc}).")
        print("Onceki acik test sunucusu penceresini kapatin veya --port ile baska port verin.")
        sys.exit(1)

    print(f"[Test Sunucusu] Hazir: Tarayicida http://127.0.0.1:{args.port}/ adresini acin.")
    print("Durdurmak icin Ctrl+C.")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\nTest sunucusu kapatıldı.")
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
