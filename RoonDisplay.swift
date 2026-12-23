import Cocoa
import WebKit

let kDefaultURL     = "http://192.168.1.100:9330/display/"
let kURLKey         = "roonDisplayURL"
let kTimeoutKey     = "roonIdleTimeout"
let kZoneIdKey      = "roonDisplayZoneId"
let kDisplayKeyKey  = "roonDisplayKey"
let kDefaultTimeout: TimeInterval = 300.0
let kRetryInterval: TimeInterval = 5.0
let kLoadTimeout: TimeInterval = 10.0
let kMaxLogoReloads = 15

// MARK: - WKScriptMessageHandler proxy (retain cycle 防止)

class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var delegate: WKScriptMessageHandler?
    init(_ delegate: WKScriptMessageHandler) { self.delegate = delegate }
    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        delegate?.userContentController(ucc, didReceive: message)
    }
}

// MARK: - Preferences Window

class PreferencesWindowController: NSWindowController {
    var urlField: NSTextField!
    var timeoutField: NSTextField!
    var onSave: ((String, TimeInterval) -> Void)?

    convenience init() {
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 120),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = "Preferences"
        win.center()
        self.init(window: win)
        setupUI()
    }

    private func setupUI() {
        guard let cv = window?.contentView else { return }

        let urlLabel = NSTextField(labelWithString: "Display URL:")
        urlLabel.frame = NSRect(x: 16, y: 82, width: 90, height: 20)
        cv.addSubview(urlLabel)

        urlField = NSTextField(frame: NSRect(x: 110, y: 78, width: 330, height: 24))
        urlField.stringValue = UserDefaults.standard.string(forKey: kURLKey) ?? kDefaultURL
        cv.addSubview(urlField)

        let toLabel = NSTextField(labelWithString: "Idle timeout (s):")
        toLabel.frame = NSRect(x: 16, y: 52, width: 110, height: 20)
        cv.addSubview(toLabel)

        let savedTimeout = UserDefaults.standard.double(forKey: kTimeoutKey)
        timeoutField = NSTextField(frame: NSRect(x: 130, y: 48, width: 80, height: 24))
        timeoutField.stringValue = String(Int(savedTimeout > 0 ? savedTimeout : kDefaultTimeout))
        cv.addSubview(timeoutField)

        let cancelBtn = NSButton(title: "Cancel", target: self, action: #selector(cancelAction))
        cancelBtn.frame = NSRect(x: 270, y: 12, width: 80, height: 24)
        cancelBtn.bezelStyle = .rounded
        cv.addSubview(cancelBtn)

        let saveBtn = NSButton(title: "Save", target: self, action: #selector(saveAction))
        saveBtn.frame = NSRect(x: 360, y: 12, width: 80, height: 24)
        saveBtn.bezelStyle = .rounded
        saveBtn.keyEquivalent = "\r"
        cv.addSubview(saveBtn)
    }

    @objc private func saveAction() {
        let url = urlField.stringValue.trimmingCharacters(in: .whitespaces)
        guard !url.isEmpty else { return }
        let secs = timeoutField.integerValue > 0 ? TimeInterval(timeoutField.integerValue) : kDefaultTimeout
        UserDefaults.standard.set(url, forKey: kURLKey)
        UserDefaults.standard.set(secs, forKey: kTimeoutKey)
        onSave?(url, secs)
        window?.close()
    }

    @objc private func cancelAction() {
        window?.close()
    }
}

// MARK: - App Delegate

class AppDelegate: NSObject, NSApplicationDelegate, WKNavigationDelegate, WKScriptMessageHandler {
    var window: NSWindow!
    var webView: WKWebView!
    var prefsController: PreferencesWindowController?

    private var overlayView: NSView?
    private var activityTimer: Timer?
    private var retryTimer: Timer?
    private var waitingView: NSView?
    private var logoReloads = 0

    private var idleTimeout: TimeInterval {
        let v = UserDefaults.standard.double(forKey: kTimeoutKey)
        return v > 0 ? v : kDefaultTimeout
    }

    // MARK: WKScriptMessageHandler

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.name == "roonActivity" {
            DispatchQueue.main.async { self.resetActivityTimer() }
        } else if message.name == "roonZoneId", let zid = message.body as? String {
            saveIdentity(zid, forKey: kZoneIdKey)
        } else if message.name == "roonDisplayKey", let key = message.body as? String {
            saveIdentity(key, forKey: kDisplayKeyKey)
        } else if message.name == "roonSocketFailed" {
            print("[ws] connection refused before open")
            scheduleReload()
        } else if message.name == "roonLogo", let state = message.body as? String {
            handleLogo(state)
        }
    }

    // Roon Server は起動直後に「曲なし」と答え、後から一時停止中の曲を読み込んでも知らせてこない。
    // つなぎ直すと曲が返るので、ロゴのままなら読み直す。本当に曲が無い時のために回数を限る
    private func handleLogo(_ state: String) {
        if state == "shown" {
            logoReloads = 0
        } else if logoReloads < kMaxLogoReloads {
            logoReloads += 1
            print("[logo] still on the logo, reload \(logoReloads)/\(kMaxLogoReloads)")
            webView.reload()
        }
    }

    // 保存した値は次の読み込み (⌘R を含む) で注入スクリプトに埋め込むので、16 進とハイフンだけに限る
    private func saveIdentity(_ value: String, forKey key: String) {
        guard value.range(of: "^[0-9a-f-]+$", options: .regularExpression) != nil,
              UserDefaults.standard.string(forKey: key) != value else { return }
        UserDefaults.standard.set(value, forKey: key)
        installUserScripts(on: webView.configuration.userContentController)
    }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        print("[nav] didFailProvisional: \(error)")
        scheduleRetry(after: error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        print("[nav] didFail: \(error)")
        scheduleRetry(after: error)
    }

    // Roon Server が後から起動する場合 (同時に再起動した時など) に備え、読み込めるまで再試行する
    private func scheduleRetry(after error: Error) {
        let e = error as NSError
        if e.domain == NSURLErrorDomain && e.code == NSURLErrorCancelled { return }
        scheduleReload()
    }

    private func scheduleReload() {
        logoReloads = 0
        showWaiting()
        retryTimer?.invalidate()
        retryTimer = Timer.scheduledTimer(withTimeInterval: kRetryInterval, repeats: false) { [weak self] _ in
            self?.loadCurrentURL()
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        // 読み直し待ち (WebSocket が先に断られた時) なら待機画面を残す
        if retryTimer == nil { hideWaiting() }
        resetActivityTimer()
    }

    // MARK: Launch

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMenu()
        buildWindow()
        loadCurrentURL()
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.charactersIgnoringModifiers?.lowercased() == "f" &&
               event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty {
                self?.window.toggleFullScreen(nil)
                return nil
            }
            return event
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    // MARK: Menu

    private func buildMenu() {
        let main = NSMenu()

        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appItem.submenu = appMenu
        appMenu.addItem(NSMenuItem(title: "Preferences…", action: #selector(openPreferences), keyEquivalent: ","))
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: "Quit RoonDisplay", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))

        let viewItem = NSMenuItem()
        main.addItem(viewItem)
        let viewMenu = NSMenu(title: "View")
        viewItem.submenu = viewMenu
        viewMenu.addItem(NSMenuItem(title: "Reload", action: #selector(reloadPage), keyEquivalent: "r"))

        NSApp.mainMenu = main
    }

    // MARK: Window

    private func buildWindow() {
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 560),
            styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Roon Display"
        window.setFrameAutosaveName("RoonDisplayWindow")
        window.center()

        let config = WKWebViewConfiguration()
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        // ほかの窓に隠れてもページを止めさせない (止まると Roon Server に応答なしとして切断される)
        if #available(macOS 14.0, *) { config.preferences.inactiveSchedulingPolicy = .none }
        installUserScripts(on: config.userContentController)
        config.userContentController.add(WeakScriptMessageHandler(self), name: "roonActivity")
        config.userContentController.add(WeakScriptMessageHandler(self), name: "roonZoneId")
        config.userContentController.add(WeakScriptMessageHandler(self), name: "roonDisplayKey")
        config.userContentController.add(WeakScriptMessageHandler(self), name: "roonSocketFailed")
        config.userContentController.add(WeakScriptMessageHandler(self), name: "roonLogo")

        webView = WKWebView(frame: window.contentView!.bounds, configuration: config)
        webView.navigationDelegate = self
        let hostname: String = {
            let p = Process(); p.launchPath = "/bin/hostname"; p.arguments = ["-s"]
            let pipe = Pipe(); p.standardOutput = pipe
            try? p.run(); p.waitUntilExit()
            let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return out.isEmpty ? (Host.current().localizedName ?? "unknown") : out
        }()
        webView.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36 RoonDisplay/\(hostname)"
        if #available(macOS 13.3, *) { webView.isInspectable = true }
        webView.autoresizingMask = [.width, .height]
        window.contentView?.addSubview(webView)
        showWaiting()
        window.makeKeyAndOrderFront(nil)
    }

    // MARK: Injected Scripts

    private func installUserScripts(on controller: WKUserContentController) {
        // visibilityState override: WKWebView may report 'hidden' causing Roon JS to skip WebSocket init
        let visibilityJS = """
        Object.defineProperty(document, 'visibilityState', { get: function(){ return 'visible'; } });
        Object.defineProperty(document, 'hidden', { get: function(){ return false; } });
        """

        // console.log傍受で"display zone callback: <zone_id>"からdisplayZoneId確定
        let savedZoneId = UserDefaults.standard.string(forKey: kZoneIdKey) ?? ""
        let savedDisplayKey = UserDefaults.standard.string(forKey: kDisplayKeyKey) ?? ""
        let monitorJS = """
        (function() {
            const _WS = window.WebSocket;
            var displayZoneId = '\(savedZoneId)' || null;
            var savedDisplayKey = '\(savedDisplayKey)' || null;

            // Roon のページは画面の ID (zone_key) とゾーン (active_zone) を localStorage に持つ。
            // これが消えると新しい画面として登録され、ゾーン未設定でロゴのまま止まるので、控えから戻す。
            // ID が控えと同じなら触らない (Roon 側でゾーンを外した操作を尊重する)
            if (window === window.top) {
                try {
                    var key = localStorage.getItem('zone_key');
                    if (!key || key !== savedDisplayKey) {
                        if (!key && savedDisplayKey) { localStorage.setItem('zone_key', savedDisplayKey); }
                        if (!localStorage.getItem('active_zone') && displayZoneId) {
                            localStorage.setItem('active_zone', displayZoneId);
                        }
                    }
                } catch(e) {}
            }
            function saveDisplayKey() {
                try {
                    var key = localStorage.getItem('zone_key');
                    if (key) { window.webkit.messageHandlers.roonDisplayKey.postMessage(key); }
                } catch(e) {}
            }
            // "display zone callback" はゾーンが変わった時しか出ないので、読み込み後にも ID を控える
            if (window === window.top) { setTimeout(saveDisplayKey, 3000); }

            // 窓が隠れている間 (ロック中を含む) は CSS のフェードが進まず、曲に切り替わってもロゴが残る。
            // 隠れている間だけフェードを切る。document.hidden は上で上書きしているので元の値を読む
            if (window === window.top) {
                var style = document.createElement('style');
                style.textContent = 'html.rd-covered * { transition: none !important; }';
                document.documentElement.appendChild(style);
                var nativeHidden = Object.getOwnPropertyDescriptor(Document.prototype, 'hidden');
                var updateCovered = function() {
                    document.documentElement.classList.toggle('rd-covered', !!nativeHidden.get.call(document));
                };
                if (nativeHidden) {
                    updateCovered();
                    document.addEventListener('visibilitychange', updateCovered);
                }
            }

            // つながっているのに曲の画面が 20 秒出なければアプリに知らせる
            var liveSocket = null;
            var logoSince = 0;
            function checkLogo() {
                var ui = document.getElementById('uiParent');
                if (!ui || !liveSocket || liveSocket.readyState !== 1) { logoSince = 0; return; }
                var state = null;
                // 隠れている間はフェードが進まず計算後の値は 0 のままなので、ページが指定した値を見る
                if (parseFloat(ui.style.opacity) >= 0.5) {
                    if (logoSince !== -1) { logoSince = -1; state = 'shown'; }
                } else if (logoSince <= 0) {
                    logoSince = Date.now();
                } else if (Date.now() - logoSince >= 20000) {
                    logoSince = Date.now();
                    state = 'logo';
                }
                if (state) { try { window.webkit.messageHandlers.roonLogo.postMessage(state); } catch(e) {} }
            }
            if (window === window.top) { setInterval(checkLogo, 2000); }

            function ping() {
                try { window.webkit.messageHandlers.roonActivity.postMessage('ping'); } catch(e) {}
            }
            function saveZoneId(zid) {
                if (zid && zid !== displayZoneId) {
                    displayZoneId = zid;
                    try { window.webkit.messageHandlers.roonZoneId.postMessage(zid); } catch(e) {}
                }
            }

            // console.log傍受: "display zone callback: <zone_id>" を捕捉
            var _log = console.log;
            console.log = function() {
                _log.apply(console, arguments);
                var msg = Array.prototype.slice.call(arguments).join(' ');
                var m = msg.match(/display zone callback:\\s*([0-9a-f]+)/);
                if (m) { saveZoneId(m[1]); }
                if (msg.indexOf('display zone callback:') === 0) { saveDisplayKey(); }
            };

            function handleText(text) {
                if (text.indexOf('zones_seek_changed') >= 0) {
                    var match = !displayZoneId || text.indexOf(displayZoneId) >= 0;
                    if (match) { ping(); }
                }
            }
            function handleData(data) {
                if (typeof data === 'string') {
                    handleText(data);
                } else if (data instanceof Blob) {
                    data.arrayBuffer().then(function(buf) {
                        handleText(new TextDecoder('utf-8', {fatal:false}).decode(buf));
                    });
                } else if (data instanceof ArrayBuffer) {
                    handleText(new TextDecoder('utf-8', {fatal:false}).decode(data));
                }
            }
            function PatchedWS(url, protocols) {
                const ws = protocols !== undefined ? new _WS(url, protocols) : new _WS(url);
                ws.addEventListener('message', function(e) { handleData(e.data); });
                // Roon Server は起動直後、ページは返すが WebSocket を断る。Roon のページは一度も
                // 開けずに閉じた時は例外で止まり再接続しないので、アプリ側でページごと読み直す
                var opened = false;
                ws.addEventListener('open', function() { opened = true; liveSocket = ws; });
                ws.addEventListener('close', function() {
                    if (!opened) {
                        try { window.webkit.messageHandlers.roonSocketFailed.postMessage('closed'); } catch(e) {}
                    }
                });
                return ws;
            }
            PatchedWS.prototype = _WS.prototype;
            PatchedWS.CONNECTING = _WS.CONNECTING;
            PatchedWS.OPEN     = _WS.OPEN;
            PatchedWS.CLOSING  = _WS.CLOSING;
            PatchedWS.CLOSED   = _WS.CLOSED;
            window.WebSocket = PatchedWS;
        })();
        """

        controller.removeAllUserScripts()
        controller.addUserScript(
            WKUserScript(source: visibilityJS, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        controller.addUserScript(
            WKUserScript(source: monitorJS, injectionTime: .atDocumentStart, forMainFrameOnly: false))
    }

    // MARK: Waiting View (読み込めるまで白い画面の代わりに出す)

    private func showWaiting() {
        guard waitingView == nil, let contentView = window?.contentView else { return }

        let view = NSView(frame: contentView.bounds)
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.black.cgColor
        view.autoresizingMask = [.width, .height]

        let label = NSTextField(labelWithString: "Roon Server に接続中...")
        label.font = NSFont.systemFont(ofSize: 20)
        label.textColor = .gray
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ])

        contentView.addSubview(view, positioned: .above, relativeTo: webView)
        waitingView = view
    }

    private func hideWaiting() {
        waitingView?.removeFromSuperview()
        waitingView = nil
    }

    // MARK: Activity Timer & Overlay

    private func resetActivityTimer() {
        hideOverlay()
        activityTimer?.invalidate()
        activityTimer = Timer.scheduledTimer(withTimeInterval: idleTimeout, repeats: false) { [weak self] _ in
            self?.showOverlay()
        }
    }

    private func showOverlay() {
        guard overlayView == nil, let contentView = window?.contentView else { return }

        let overlay = NSView(frame: contentView.bounds)
        overlay.wantsLayer = true
        overlay.layer?.backgroundColor = NSColor.black.cgColor
        overlay.autoresizingMask = [.width, .height]


        overlay.alphaValue = 0
        contentView.addSubview(overlay)
        overlayView = overlay

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 1.5
            overlay.animator().alphaValue = 1.0
        }
    }

    private func hideOverlay() {
        guard let overlay = overlayView else { return }
        overlayView = nil
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.5
            overlay.animator().alphaValue = 0
        }) {
            overlay.removeFromSuperview()
        }
    }

    // MARK: Actions

    func loadCurrentURL() {
        retryTimer?.invalidate()
        retryTimer = nil
        let str = UserDefaults.standard.string(forKey: kURLKey) ?? kDefaultURL
        guard let url = URL(string: str) else { return }
        // 既定の 60 秒だと、Roon Server の起動前に始めた読み込みが長く居座って再試行が遅れる
        webView.load(URLRequest(url: url, timeoutInterval: kLoadTimeout))
    }

    @objc func openPreferences() {
        prefsController = PreferencesWindowController()
        prefsController?.onSave = { [weak self] _, _ in self?.loadCurrentURL() }
        prefsController?.showWindow(nil)
        prefsController?.window?.makeKeyAndOrderFront(nil)
    }

    @objc func reloadPage() {
        // 初回読み込みに失敗した後は webView.url が nil で reload() が効かないため、設定の URL から読み直す
        if webView.url == nil {
            loadCurrentURL()
        } else {
            webView.reload()
        }
    }
}

// MARK: - Entry point

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate()
app.delegate = delegate
app.activate(ignoringOtherApps: true)
app.run()
