"""Katman A: Lightning USB üzerinden sıfır bağımlılıklı TCP tüneli (usbmuxd).

Windows'taki AppleMobileDeviceProcess (127.0.0.1:27015) üzerinden
iPhone 11'deki yerel bir porta düşük gecikmeli kablolu bağlantı kurar.
"""

import argparse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import plistlib
import socket
import struct
import sys
import threading

USBMUXD_HOST = "127.0.0.1"
USBMUXD_PORT = 27015
USBMUXD_VERSION_PLIST = 1
USBMUXD_MSG_PLIST = 8
VIEWER_HTML = Path(__file__).resolve().parent.parent / "pc_viewer" / "index.html"


def _send_plist(sock: socket.socket, payload: dict, tag: int = 1) -> None:
    body = plistlib.dumps(payload, fmt=plistlib.FMT_XML)
    header = struct.pack("<IIII", 16 + len(body), USBMUXD_VERSION_PLIST, USBMUXD_MSG_PLIST, tag)
    sock.sendall(header + body)


def _recv_exact(sock: socket.socket, size: int) -> bytes:
    chunks = []
    remaining = size
    while remaining > 0:
        data = sock.recv(remaining)
        if not data:
            raise ConnectionError("usbmuxd bağlantısı kapandı.")
        chunks.append(data)
        remaining -= len(data)
    return b"".join(chunks)


def _recv_plist(sock: socket.socket) -> dict:
    header = _recv_exact(sock, 16)
    total_len, _version, _msg_type, _tag = struct.unpack("<IIII", header)
    body = _recv_exact(sock, total_len - 16)
    return plistlib.loads(body)


def list_usb_devices() -> list[dict]:
    """USB ile bağlı iOS cihazlarını listeler."""
    with socket.create_connection((USBMUXD_HOST, USBMUXD_PORT), timeout=3) as sock:
        _send_plist(
            sock,
            {
                "MessageType": "ListDevices",
                "ClientVersionString": "usb_tunnel",
                "ProgName": "usb_tunnel",
            },
        )
        resp = _recv_plist(sock)
        devices = []
        for item in resp.get("DeviceList", []):
            props = item.get("Properties", {})
            if props.get("ConnectionType") == "USB":
                devices.append(
                    {
                        "DeviceID": item.get("DeviceID"),
                        "SerialNumber": props.get("SerialNumber", "Bilinmiyor"),
                    }
                )
        return devices


def _connect_to_device(device_id: int, device_port: int) -> socket.socket:
    sock = socket.create_connection((USBMUXD_HOST, USBMUXD_PORT), timeout=5)
    _send_plist(
        sock,
        {
            "MessageType": "Connect",
            "ClientVersionString": "usb_tunnel",
            "ProgName": "usb_tunnel",
            "DeviceID": device_id,
            "PortNumber": socket.htons(device_port),
        },
    )
    resp = _recv_plist(sock)
    if resp.get("Number") != 0:
        sock.close()
        raise ConnectionError(f"Cihaz portuna ({device_port}) bağlanılamadı: {resp}")
    sock.settimeout(None)
    return sock


def _pipe(src: socket.socket, dst: socket.socket) -> None:
    try:
        while True:
            data = src.recv(65536)
            if not data:
                break
            dst.sendall(data)
    except OSError:
        pass
    finally:
        try:
            dst.shutdown(socket.SHUT_WR)
        except OSError:
            pass


def _start_viewer_http(viewer_port: int) -> None:
    if not VIEWER_HTML.exists():
        return

    class ViewerHandler(BaseHTTPRequestHandler):
        def do_GET(self) -> None:
            body = VIEWER_HTML.read_bytes()
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, format: str, *args) -> None:
            return

    try:
        httpd = ThreadingHTTPServer(("127.0.0.1", viewer_port), ViewerHandler)
        threading.Thread(target=httpd.serve_forever, daemon=True).start()
        print(f"[Katman C] Görüntüleyici adresi: http://127.0.0.1:{viewer_port}/")
    except OSError as exc:
        print(f"[Uyarı] Görüntüleyici HTTP portu ({viewer_port}) açılamadı: {exc}")


def start_tunnel(local_port: int, device_port: int, viewer_port: int = 8000) -> None:
    """PC'deki local_port'u USB üzerinden iPhone'daki device_port'a yönlendirir."""
    server = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    if sys.platform == "win32" and hasattr(socket, "SO_EXCLUSIVEADDRUSE"):
        server.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
    else:
        server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)

    try:
        server.bind(("127.0.0.1", local_port))
    except OSError as exc:
        print(f"[Hata] PC portu 127.0.0.1:{local_port} zaten kullanımda ({exc}).")
        print("-> Önceki açık python/mock_iphone_stream penceresini kapatıp tekrar deneyin.")
        sys.exit(1)

    server.listen(16)
    _start_viewer_http(viewer_port)
    print(f"[Katman A] Tünel hazır: PC 127.0.0.1:{local_port} <-> iPhone USB:{device_port}")
    print("Durdurmak için Ctrl+C basın.")

    try:
        while True:
            client_sock, _addr = server.accept()
            devices = list_usb_devices()
            if not devices:
                print("[Hata] USB ile bağlı iPhone bulunamadı.")
                client_sock.close()
                continue

            device = devices[0]
            try:
                usb_sock = _connect_to_device(device["DeviceID"], device_port)
                print(f"[Bağlandı] iPhone USB:{device_port} akışı başladı.")
            except Exception as exc:
                print(f"[Hata] iPhone portuna bağlanılamadı: {exc}")
                client_sock.close()
                continue

            t1 = threading.Thread(target=_pipe, args=(client_sock, usb_sock), daemon=True)
            t2 = threading.Thread(target=_pipe, args=(usb_sock, client_sock), daemon=True)
            t1.start()
            t2.start()
    except KeyboardInterrupt:
        print("\nTünel kapatıldı.")
    finally:
        server.close()


def main() -> int:
    parser = argparse.ArgumentParser(description="Lightning USB TCP Tüneli")
    parser.add_argument("--check", action="store_true", help="Bağlı iPhone cihazlarını doğrular")
    parser.add_argument("--local-port", type=int, default=8080, help="PC yerel portu (varsayılan: 8080)")
    parser.add_argument("--device-port", type=int, default=8080, help="iPhone hedef portu (varsayılan: 8080)")
    args = parser.parse_args()

    if args.check:
        try:
            devices = list_usb_devices()
        except Exception as exc:
            print(f"[BAŞARISIZ] usbmuxd (127.0.0.1:{USBMUXD_PORT}) erişilemedi: {exc}")
            return 1

        if not devices:
            print("[UYARI] usbmuxd çalışıyor ama USB ile bağlı iPhone görünmüyor.")
            print("-> Kabloyu takın, iPhone kilidini açın ve 'Bu Bilgisayara Güven' onayını verin.")
            return 2

        print(f"[BAŞARILI] {len(devices)} USB cihazı algılandı:")
        for d in devices:
            print(f"  - DeviceID: {d['DeviceID']}, Serial/UDID: {d['SerialNumber']}")
        return 0

    start_tunnel(args.local_port, args.device_port)
    return 0


if __name__ == "__main__":
    sys.exit(main())
