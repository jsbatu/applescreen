import UIKit
import WebKit

final class ViewController: UIViewController, UITextFieldDelegate, WKNavigationDelegate, WKUIDelegate {
    private let server = LocalMJPEGServer(port: 8080)
    private let encodeQueue = DispatchQueue(label: "com.local.usbmirror.jpeg", qos: .userInteractive)

    private var topBar: UIStackView!
    private var showBarBtn: UIButton!
    private var webView: WKWebView!
    private var urlField: UITextField!
    private var statusBadge: UILabel!
    private var webTopToBarConstraint: NSLayoutConstraint!
    private var webTopToSafeConstraint: NSLayoutConstraint!

    private var displayLink: CADisplayLink?
    private var lastCaptureTime: CFTimeInterval = 0
    private var isCapturing = false
    private var activeClientCount = 0

    // Hedef kare hızı: 30 FPS. Native @2x Retina çözünürlük + yüksek JPEG kalitesi.
    private let minFrameInterval: CFTimeInterval = 1.0 / 30.0
    private let jpegQuality: CGFloat = 0.78

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 0.06, green: 0.09, blue: 0.16, alpha: 1.0)
        UIApplication.shared.isIdleTimerDisabled = true

        setupUI()
        setupServer()
        loadOfflineStarterPage()
        startCaptureLoop()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appWillEnterForeground),
            name: UIApplication.willEnterForegroundNotification,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        displayLink?.invalidate()
        server.stop()
    }

    private func setupUI() {
        topBar = UIStackView()
        topBar.axis = .horizontal
        topBar.spacing = 5
        topBar.alignment = .center
        topBar.translatesAutoresizingMaskIntoConstraints = false

        let backBtn = makeButton(title: "◀", action: #selector(goBack))
        let fwdBtn = makeButton(title: "▶", action: #selector(goForward))
        let reloadBtn = makeButton(title: "↻", action: #selector(reloadPage))
        let homeBtn = makeButton(title: "⌂", action: #selector(loadOfflineStarterPage))
        let hideBtn = makeButton(title: "⛶", action: #selector(toggleToolbar))

        urlField = UITextField()
        urlField.backgroundColor = UIColor(white: 1.0, alpha: 0.1)
        urlField.textColor = .white
        urlField.tintColor = .systemTeal
        urlField.font = .systemFont(ofSize: 13)
        urlField.layer.cornerRadius = 6
        urlField.leftView = UIView(frame: CGRect(x: 0, y: 0, width: 8, height: 1))
        urlField.leftViewMode = .always
        urlField.clearButtonMode = .whileEditing
        urlField.attributedPlaceholder = NSAttributedString(
            string: "Site adresi veya arama...",
            attributes: [.foregroundColor: UIColor(white: 1.0, alpha: 0.45)]
        )
        urlField.autocapitalizationType = .none
        urlField.autocorrectionType = .no
        urlField.keyboardType = .webSearch
        urlField.returnKeyType = .go
        urlField.delegate = self

        statusBadge = UILabel()
        statusBadge.font = .monospacedSystemFont(ofSize: 10, weight: .semibold)
        statusBadge.textColor = .systemYellow
        statusBadge.text = "USB :8080..."
        statusBadge.setContentHuggingPriority(.required, for: .horizontal)

        topBar.addArrangedSubview(backBtn)
        topBar.addArrangedSubview(fwdBtn)
        topBar.addArrangedSubview(reloadBtn)
        topBar.addArrangedSubview(urlField)
        topBar.addArrangedSubview(homeBtn)
        topBar.addArrangedSubview(hideBtn)
        topBar.addArrangedSubview(statusBadge)

        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.allowsPictureInPictureMediaPlayback = true
        config.applicationNameForUserAgent = "Version/17.0 Mobile/15E148 Safari/604.1"

        webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.translatesAutoresizingMaskIntoConstraints = false

        showBarBtn = UIButton(type: .system)
        showBarBtn.setTitle("☰", for: .normal)
        showBarBtn.setTitleColor(.white, for: .normal)
        showBarBtn.backgroundColor = UIColor(white: 0.0, alpha: 0.55)
        showBarBtn.layer.cornerRadius = 16
        showBarBtn.isHidden = true
        showBarBtn.translatesAutoresizingMaskIntoConstraints = false
        showBarBtn.addTarget(self, action: #selector(toggleToolbar), for: .touchUpInside)

        view.addSubview(topBar)
        view.addSubview(webView)
        view.addSubview(showBarBtn)

        let safe = view.safeAreaLayoutGuide
        webTopToBarConstraint = webView.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: 6)
        webTopToSafeConstraint = webView.topAnchor.constraint(equalTo: safe.topAnchor)

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: safe.topAnchor, constant: 4),
            topBar.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 8),
            topBar.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -8),
            topBar.heightAnchor.constraint(equalToConstant: 36),

            webTopToBarConstraint,
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            showBarBtn.topAnchor.constraint(equalTo: safe.topAnchor, constant: 8),
            showBarBtn.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 8),
            showBarBtn.widthAnchor.constraint(equalToConstant: 32),
            showBarBtn.heightAnchor.constraint(equalToConstant: 32)
        ])
    }

    private func makeButton(title: String, action: Selector) -> UIButton {
        let btn = UIButton(type: .system)
        btn.setTitle(title, for: .normal)
        btn.setTitleColor(.white, for: .normal)
        btn.titleLabel?.font = .systemFont(ofSize: 13, weight: .semibold)
        btn.backgroundColor = UIColor(white: 1.0, alpha: 0.12)
        btn.layer.cornerRadius = 6
        btn.contentEdgeInsets = UIEdgeInsets(top: 6, left: 7, bottom: 6, right: 7)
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
        guard activeClientCount > 0 else { return }
        guard !isCapturing else { return }
        guard link.timestamp - lastCaptureTime >= minFrameInterval else { return }
        guard webView.bounds.width > 0, webView.bounds.height > 0 else { return }

        lastCaptureTime = link.timestamp
        isCapturing = true

        let snapConfig = WKSnapshotConfiguration()
        // iPhone 11 native @2x (828px dikey / maks 1280px yatay) yüksek netlik
        let nativeWidth = min(webView.bounds.width * UIScreen.main.scale, 1280)
        snapConfig.snapshotWidth = NSNumber(value: Double(nativeWidth))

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

    @objc private func appDidEnterBackground() {
        server.stop()
    }

    @objc private func appWillEnterForeground() {
        server.start()
    }

    @objc private func toggleToolbar() {
        let willHide = !topBar.isHidden
        topBar.isHidden = willHide
        showBarBtn.isHidden = !willHide
        webTopToBarConstraint.isActive = !willHide
        webTopToSafeConstraint.isActive = willHide
    }

    @objc private func goBack() {
        if webView.canGoBack { webView.goBack() }
    }

    @objc private func goForward() {
        if webView.canGoForward { webView.goForward() }
    }

    @objc private func reloadPage() {
        if webView.url == nil || webView.url?.absoluteString == "about:blank" {
            loadOfflineStarterPage()
        } else {
            webView.reload()
        }
    }

    @objc private func loadOfflineStarterPage() {
        urlField.text = ""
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
              justify-content: center; min-height: 100vh; padding: 18px; text-align: center;
            }
            .card {
              background: #1e293b; border: 1px solid #334155; border-radius: 16px;
              padding: 18px; width: 100%; max-width: 350px;
            }
            h2 { margin: 0 0 6px; color: #38bdf8; font-size: 20px; }
            .sub { font-size: 13px; color: #94a3b8; margin-bottom: 10px; }
            #clock { font-size: 26px; font-weight: 700; font-variant-numeric: tabular-nums; margin: 10px 0; }
            canvas { width: 100%; height: 120px; background: #020617; border-radius: 10px; }
            .links { display: flex; flex-wrap: wrap; gap: 8px; justify-content: center; margin-top: 14px; }
            a.pill, button {
              padding: 9px 14px; border: 0; border-radius: 8px; text-decoration: none;
              background: #0284c7; color: #fff; font-size: 14px; font-weight: 600;
            }
            a.pill { background: #334155; }
          </style>
        </head>
        <body>
          <div class="card">
            <h2>Mini Tarayıcı & USB Akış</h2>
            <div class="sub">Akış Lightning USB üzerinden 0 internetle çalışır</div>
            <div id="clock">00:00:00.000</div>
            <canvas id="c" width="300" height="120"></canvas>
            <div class="links">
              <button onclick="count++; document.getElementById('cnt').innerText=count;">
                Dokunma: <span id="cnt">0</span>
              </button>
              <a class="pill" href="https://m.youtube.com">YouTube</a>
              <a class="pill" href="https://www.google.com">Google</a>
            </div>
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
              ctx.arc(x, 60, 18, 0, Math.PI * 2);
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

    func textFieldDidBeginEditing(_ textField: UITextField) {
        DispatchQueue.main.async {
            textField.selectAll(nil)
        }
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        guard let raw = textField.text?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return true
        }

        let targetURLString: String
        if raw.contains("://") {
            targetURLString = raw
        } else if !raw.contains(" ") && (raw.contains(".") || raw.hasPrefix("localhost")) {
            let isLocal = raw.hasPrefix("localhost") || raw.hasPrefix("127.") || raw.hasPrefix("192.168.") || raw.hasPrefix("10.")
            targetURLString = (isLocal ? "http://" : "https://") + raw
        } else {
            let encoded = raw.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? raw
            targetURLString = "https://www.google.com/search?q=\(encoded)"
        }

        if let url = URL(string: targetURLString) {
            webView.load(URLRequest(url: url))
        }
        return true
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if let urlStr = webView.url?.absoluteString, urlStr != "about:blank" {
            urlField.text = urlStr
        }
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }

        let scheme = url.scheme?.lowercased() ?? ""
        let allowedSchemes = ["http", "https", "about", "data", "blob"]
        guard allowedSchemes.contains(scheme) else {
            // youtube:// gibi harici uygulamalara yönlendiren şemaları engelle
            decisionHandler(.cancel)
            return
        }

        // Universal Link'lerin (ör. YouTube uygulamasının) açılmasını önlemek için
        // link tıklamalarını programatik olarak aynı WebView içinde yükle
        if navigationAction.navigationType == .linkActivated,
           navigationAction.targetFrame?.isMainFrame != false {
            decisionHandler(.cancel)
            webView.load(navigationAction.request)
            return
        }

        decisionHandler(.allow)
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if navigationAction.targetFrame == nil {
            webView.load(navigationAction.request)
        }
        return nil
    }
}
