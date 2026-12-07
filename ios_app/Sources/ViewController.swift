import UIKit
import WebKit

final class ViewController: UIViewController, UITextFieldDelegate, WKNavigationDelegate {
    private let server = LocalMJPEGServer(port: 8080)
    private let encodeQueue = DispatchQueue(label: "com.local.usbmirror.jpeg", qos: .userInteractive)

    private var webView: WKWebView!
    private var urlField: UITextField!
    private var statusBadge: UILabel!

    private var displayLink: CADisplayLink?
    private var lastCaptureTime: CFTimeInterval = 0
    private var isCapturing = false
    private var activeClientCount = 0

    // Hedef kare hızı: 30 FPS (0.033s aralık). İhtiyaca göre 60 FPS'ye çıkarılabilir.
    private let minFrameInterval: CFTimeInterval = 1.0 / 30.0
    private let jpegQuality: CGFloat = 0.65

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 0.06, green: 0.09, blue: 0.16, alpha: 1.0)
        UIApplication.shared.isIdleTimerDisabled = true

        setupUI()
        setupServer()
        loadOfflineStarterPage()
        startCaptureLoop()
    }

    deinit {
        displayLink?.invalidate()
        server.stop()
    }

    private func setupUI() {
        let topBar = UIStackView()
        topBar.axis = .horizontal
        topBar.spacing = 6
        topBar.alignment = .center
        topBar.translatesAutoresizingMaskIntoConstraints = false

        let backBtn = makeButton(title: "◀", action: #selector(goBack))
        let reloadBtn = makeButton(title: "↻", action: #selector(reloadPage))
        let offlineBtn = makeButton(title: "Test", action: #selector(loadOfflineStarterPage))

        urlField = UITextField()
        urlField.backgroundColor = UIColor(white: 1.0, alpha: 0.08)
        urlField.textColor = .white
        urlField.font = .systemFont(ofSize: 13)
        urlField.layer.cornerRadius = 6
        urlField.leftView = UIView(frame: CGRect(x: 0, y: 0, width: 8, height: 1))
        urlField.leftViewMode = .always
        urlField.placeholder = "URL veya yerel adres..."
        urlField.autocapitalizationType = .none
        urlField.autocorrectionType = .no
        urlField.keyboardType = .URL
        urlField.returnKeyType = .go
        urlField.delegate = self

        statusBadge = UILabel()
        statusBadge.font = .monospacedSystemFont(ofSize: 11, weight: .semibold)
        statusBadge.textColor = .systemYellow
        statusBadge.text = "USB :8080..."
        statusBadge.setContentHuggingPriority(.required, for: .horizontal)

        topBar.addArrangedSubview(backBtn)
        topBar.addArrangedSubview(reloadBtn)
        topBar.addArrangedSubview(urlField)
        topBar.addArrangedSubview(offlineBtn)
        topBar.addArrangedSubview(statusBadge)

        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = self
        webView.translatesAutoresizingMaskIntoConstraints = false

        view.addSubview(topBar)
        view.addSubview(webView)

        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: safe.topAnchor, constant: 6),
            topBar.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 8),
            topBar.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -8),
            topBar.heightAnchor.constraint(equalToConstant: 36),

            webView.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: 6),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
    }

    private func makeButton(title: String, action: Selector) -> UIButton {
        let btn = UIButton(type: .system)
        btn.setTitle(title, for: .normal)
        btn.setTitleColor(.white, for: .normal)
        btn.titleLabel?.font = .systemFont(ofSize: 14, weight: .semibold)
        btn.backgroundColor = UIColor(white: 1.0, alpha: 0.1)
        btn.layer.cornerRadius = 6
        btn.contentEdgeInsets = UIEdgeInsets(top: 6, left: 9, bottom: 6, right: 9)
        btn.addTarget(self, action: action, for: .touchUpInside)
        return btn
    }

    private func setupServer() {
        server.onStatusChange = { [weak self] status, count in
            self?.activeClientCount = count
            self?.statusBadge.text = status
            self?.statusBadge.textColor = count > 0 ? .systemGreen : .systemYellow
        }
        server.start()
    }

    private func startCaptureLoop() {
        let link = CADisplayLink(target: self, selector: #selector(captureTick(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    @objc private func captureTick(_ link: CADisplayLink) {
        // PC bağlı değilse yakalama yapma (pil ve CPU tasarrufu)
        guard activeClientCount > 0 else { return }
        guard !isCapturing else { return }
        guard link.timestamp - lastCaptureTime >= minFrameInterval else { return }
        guard webView.bounds.width > 0, webView.bounds.height > 0 else { return }

        lastCaptureTime = link.timestamp
        isCapturing = true

        let snapConfig = WKSnapshotConfiguration()
        // 414 px genişlik: net görüntü + USB üzerinden çok düşük gecikme
        snapConfig.snapshotWidth = 414

        webView.takeSnapshot(with: snapConfig) { [weak self] image, _ in
            guard let self else { return }
            guard let image else {
                self.isCapturing = false
                return
            }

            let quality = self.jpegQuality
            self.encodeQueue.async {
                if let jpeg = image.jpegData(compressionQuality: quality) {
                    self.server.broadcast(jpegData: jpeg)
                }
                DispatchQueue.main.async {
                    self.isCapturing = false
                }
            }
        }
    }

    @objc private func goBack() {
        if webView.canGoBack { webView.goBack() }
    }

    @objc private func reloadPage() {
        if webView.url == nil {
            loadOfflineStarterPage()
        } else {
            webView.reload()
        }
    }

    @objc private func loadOfflineStarterPage() {
        urlField.text = "about:offline-test"
        let html = """
        <!DOCTYPE html>
        <html lang="tr">
        <head>
          <meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=1.0" />
          <style>
            body {
              margin: 0; font-family: -apple-system, sans-serif;
              background: #0b1120; color: #f8fafc;
              display: flex; flex-direction: column; align-items: center;
              justify-content: center; min-height: 100vh; padding: 20px; text-align: center;
            }
            .card {
              background: #1e293b; border: 1px solid #334155; border-radius: 16px;
              padding: 20px; width: 100%; max-width: 340px;
            }
            h2 { margin: 0 0 8px; color: #38bdf8; }
            #clock { font-size: 28px; font-weight: 700; font-variant-numeric: tabular-nums; margin: 12px 0; }
            canvas { width: 100%; height: 140px; background: #020617; border-radius: 10px; }
            button {
              margin-top: 14px; padding: 10px 18px; border: 0; border-radius: 8px;
              background: #0284c7; color: #fff; font-size: 15px; font-weight: 600;
            }
          </style>
        </head>
        <body>
          <div class="card">
            <h2>0 İnternet USB Testi</h2>
            <div>WKWebView Aktif</div>
            <div id="clock">00:00:00.000</div>
            <canvas id="c" width="300" height="140"></canvas>
            <button onclick="count++; document.getElementById('cnt').innerText=count;">
              Dokunma Testi: <span id="cnt">0</span>
            </button>
          </div>
          <script>
            let count = 0, x = 20, vx = 4;
            const c = document.getElementById('c');
            const ctx = c.getContext('2d');
            function loop() {
              const d = new Date();
              document.getElementById('clock').innerText =
                d.toTimeString().slice(0,8) + '.' + String(d.getMilliseconds()).padStart(3,'0');
              ctx.fillStyle = '#020617';
              ctx.fillRect(0, 0, c.width, c.height);
              x += vx;
              if (x > c.width - 24 || x < 24) vx *= -1;
              ctx.fillStyle = '#34d399';
              ctx.beginPath();
              ctx.arc(x, 70, 20, 0, Math.PI * 2);
              ctx.fill();
              requestAnimationFrame(loop);
            }
            loop();
          </script>
        </body>
        </html>
        """
        webView.loadHTMLString(html, baseURL: nil)
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        guard var raw = textField.text?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return true
        }
        if raw == "about:offline-test" {
            loadOfflineStarterPage()
            return true
        }
        if !raw.contains("://") {
            raw = "http://" + raw
        }
        if let url = URL(string: raw) {
            webView.load(URLRequest(url: url))
        }
        return true
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if let urlStr = webView.url?.absoluteString, urlStr != "about:blank" {
            urlField.text = urlStr
        }
    }
}
