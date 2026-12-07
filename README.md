# iPhone USB Mirror (0 İnternet / Lightning USB)

iPhone 11 içindeki `WKWebView` tabanlı tarayıcı uygulamasını AirPlay olmadan, sanal makine kurmadan ve çalışma anında **0 internet** ile Lightning kablosu üzerinden Windows 11 PC'de düşük gecikmeyle görüntüleme projesi.

## Katmanlar
1. **Katman A (`pc_tunnel/usb_tunnel.py`):** Sıfır dış bağımlılıklı Python `usbmuxd` (`127.0.0.1:27015`) USB TCP port yönlendiricisi (`PC :8080 <-> iPhone :8080`).
2. **Katman B (`ios_app/`):** `WKWebView` + yerel `NWListener` MJPEG sunucusu (`:8080`). `.github/workflows/build-ios.yml` ile GitHub Actions üzerinde ücretsiz olarak `iPhoneUSBMirror.ipa` çıktısı üretir.
3. **Katman C (`pc_viewer/index.html`):** Sıfır kurulumlu Windows 11 tarayıcı alıcısı (`fetch` + `ReadableStream` + `<canvas>`, ara kare kuyruklama olmadan).

## Çalıştırma (0 İnternet)
1. iPhone 11'i Lightning kablosuyla PC'ye bağlayın ve `iPhoneUSBMirror` uygulamasını açın.
2. PC'de USB tünelini başlatın:
   ```powershell
   & "$env:LOCALAPPDATA\Programs\Python\Python312\python.exe" .\pc_tunnel\usb_tunnel.py
   ```
3. `pc_viewer/index.html` dosyasını tarayıcıda açın.
