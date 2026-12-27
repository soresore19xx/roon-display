import Cocoa
import WebKit
import os.log

let kDefaultURL     = "http://192.168.1.100:9330/display/"
let kURLKey         = "roonDisplayURL"
let kTimeoutKey     = "roonIdleTimeout"
let kZoneIdKey      = "roonDisplayZoneId"
let kDisplayKeyKey  = "roonDisplayKey"
let kKeepZoneKey    = "roonKeepZone"
let kDebugSnapshotKey = "roonDebugSnapshot"
let kLog = OSLog(subsystem: "com.hogehoge.roon-display", category: "app")
let kDefaultTimeout: TimeInterval = 300.0
let kRetryInterval: TimeInterval = 5.0
let kLoadTimeout: TimeInterval = 10.0
let kMaxLogoReloads = 15

// ゾーンを保つ設定。値が無い時 (初期状態) は ON
func keepZoneEnabled() -> Bool {
    UserDefaults.standard.object(forKey: kKeepZoneKey) == nil || UserDefaults.standard.bool(forKey: kKeepZoneKey)
}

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
    var keepZoneBox: NSButton!
    var onSave: ((String, TimeInterval) -> Void)?

    convenience init() {
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 150),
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
        urlLabel.frame = NSRect(x: 16, y: 112, width: 90, height: 20)
        cv.addSubview(urlLabel)

        urlField = NSTextField(frame: NSRect(x: 110, y: 108, width: 330, height: 24))
        urlField.stringValue = UserDefaults.standard.string(forKey: kURLKey) ?? kDefaultURL
        cv.addSubview(urlField)

        let toLabel = NSTextField(labelWithString: "Idle timeout (s):")
        toLabel.frame = NSRect(x: 16, y: 82, width: 110, height: 20)
        cv.addSubview(toLabel)

        let savedTimeout = UserDefaults.standard.double(forKey: kTimeoutKey)
        timeoutField = NSTextField(frame: NSRect(x: 130, y: 78, width: 80, height: 24))
        timeoutField.stringValue = String(Int(savedTimeout > 0 ? savedTimeout : kDefaultTimeout))
        cv.addSubview(timeoutField)

        keepZoneBox = NSButton(checkboxWithTitle: "Keep the zone when Roon Server drops it", target: nil, action: nil)
        keepZoneBox.frame = NSRect(x: 16, y: 48, width: 424, height: 20)
        keepZoneBox.state = keepZoneEnabled() ? .on : .off
        cv.addSubview(keepZoneBox)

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
        UserDefaults.standard.set(keepZoneBox.state == .on, forKey: kKeepZoneKey)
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
        } else if message.name == "roonNote", let text = message.body as? String {
            note("[page] \(text)")
        } else if message.name == "roonDisplayKey", let key = message.body as? String {
            saveIdentity(key, forKey: kDisplayKeyKey)
        } else if message.name == "roonSocketFailed" {
            note("[ws] connection refused before open")
            scheduleReload()
        } else if message.name == "roonLogo", let state = message.body as? String {
            handleLogo(state)
        }
    }

    // ログイン項目として起動すると標準出力は捨てられるので、後から追えるように macOS のログへ出す
    // (NSLog は中身が <private> に伏せられる)。読み方:
    // log show --last 1h --predicate 'subsystem == "com.hogehoge.roon-display"'
    private func note(_ text: String) {
        os_log("%{public}@", log: kLog, type: .default, text)
    }

    // Roon Server は起動直後に「曲なし」と答え、後から一時停止中の曲を読み込んでも知らせてこない。
    // つなぎ直すと曲が返るので、ロゴのままなら読み直す。本当に曲が無い時のために回数を限る
    private func handleLogo(_ state: String) {
        if state == "shown" {
            note("[logo] track screen shown")
            logoReloads = 0
        } else if logoReloads < kMaxLogoReloads {
            logoReloads += 1
            note("[logo] still on the logo, reload \(logoReloads)/\(kMaxLogoReloads)")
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
        note("[nav] didFailProvisional: \(error)")
        scheduleRetry(after: error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        note("[nav] didFail: \(error)")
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
        startDebugSnapshots()
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.charactersIgnoringModifiers?.lowercased() == "f" &&
               event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty {
                self?.window.toggleFullScreen(nil)
                return nil
            }
            return event
        }
    }

    // 確認用 (普段は何もしない): defaults write com.hogehoge.roon-display roonDebugSnapshot <PNG のパス>
    // を入れて起動すると、30 秒ごとにページの画像をそこへ書き出す。画面を直接見られない時に使う
    private func startDebugSnapshots() {
        guard let path = UserDefaults.standard.string(forKey: kDebugSnapshotKey), !path.isEmpty else { return }
        note("[debug] snapshots to \(path)")
        // 画像と一緒に、絵の層の状態 (不透明度・絵の有無・アニメーション) もログに出す
        let stateJS = """
        (function() {
            function st(sel) {
                var e = document.querySelector(sel); if (!e) return sel + ':none';
                var c = getComputedStyle(e), bi = c.backgroundImage;
                return sel + '{op=' + c.opacity + ',img=' + (bi && bi !== 'none' ? 'y' : 'n') + ',an=' + c.animationName + '/' + c.animationPlayState + ',cls=' + e.className + '}';
            }
            var nh = Object.getOwnPropertyDescriptor(Document.prototype, 'hidden');
            var anims = document.getAnimations ? document.getAnimations().map(function(a) {
                var t = a.effect && a.effect.target;
                return (a.animationName || a.transitionProperty || '?') + ':' + a.playState + '@' + Math.round(a.currentTime || 0) + (t ? '<' + (t.parentNode && t.parentNode.id || '') + '.' + t.className + '>' : '');
            }).join(',') : 'n/a';
            return 'hidden=' + (nh ? nh.get.call(document) : '?') + ' covered=' + document.documentElement.classList.contains('rd-covered') + ' '
                + ['#uiParent', '#albumart .front', '#albumart .back', '#background-albumart .front', '#background-albumart .back', '#background-dimming', '#background-artistart .front', '#background-artistart .back'].map(st).join(' ')
                + ' anims=[' + anims + ']';
        })()
        """
        Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            let visible = self.window.occlusionState.contains(.visible)
            self.webView.evaluateJavaScript(stateJS) { result, error in
                self.note("[debug] window visible=\(visible) " + ((result as? String) ?? "js error: \(String(describing: error))"))
            }
            self.webView.takeSnapshot(with: nil) { image, _ in
                guard let tiff = image?.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
                      let png = rep.representation(using: .png, properties: [:]) else { return }
                try? png.write(to: URL(fileURLWithPath: path), options: .atomic)
            }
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
        config.userContentController.add(WeakScriptMessageHandler(self), name: "roonNote")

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
        let keepZone = keepZoneEnabled() ? "true" : "false"
        let monitorJS = """
        (function() {
            const _WS = window.WebSocket;
            var displayZoneId = '\(savedZoneId)' || null;
            var savedDisplayKey = '\(savedDisplayKey)' || null;
            var keepZone = \(keepZone);
            var isTop = (window === window.top);

            function post(name, body) {
                try { window.webkit.messageHandlers[name].postMessage(body); } catch(e) {}
            }
            // ページが覚えているゾーン ("null" という文字列が入っていた版がある)
            function pageZone() {
                try {
                    var z = localStorage.getItem('active_zone');
                    return (z && z !== 'null') ? z : null;
                } catch(e) { return null; }
            }

            // Roon のページは画面の ID (zone_key) とゾーン (active_zone) を localStorage に持つ。
            // ID が消えると新しい画面として登録され、ゾーンが消えるとロゴのまま止まるので、控えから戻す。
            // ゾーンは Roon Server の側から外されることもある (下の onZoneCleared)。
            // 「ゾーンを保つ」が OFF の時は、ID ごと消えた時だけ戻す (Roon の設定で外した操作を尊重する)
            if (isTop) {
                try {
                    var key = localStorage.getItem('zone_key');
                    var lost = !key || key !== savedDisplayKey;
                    if (!key && savedDisplayKey) { localStorage.setItem('zone_key', savedDisplayKey); }
                    if (!pageZone() && displayZoneId && (keepZone || lost)) {
                        localStorage.setItem('active_zone', displayZoneId);
                        post('roonNote', 'zone ' + displayZoneId + ' restored at load');
                    }
                } catch(e) {}
            }
            function saveDisplayKey() {
                try {
                    var key = localStorage.getItem('zone_key');
                    if (key) { post('roonDisplayKey', key); }
                } catch(e) {}
            }
            // "display zone callback" はゾーンが変わった時しか出ないので、読み込み後にも ID を控える
            if (isTop) { setTimeout(saveDisplayKey, 3000); }

            // 窓が隠れている間 (ロック中を含む) は CSS のフェードが進まず、曲に切り替わってもロゴが残る。
            // ジャケットと背景は fadein のアニメーションが 0 で止まり、絵が入っていても見えないままになる。
            // 隠れている間だけ transition と animation を切る。document.hidden は上で上書きしているので元の値を読む
            if (isTop) {
                var style = document.createElement('style');
                style.textContent = 'html.rd-covered * { transition: none !important; animation: none !important; }';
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

            // Roon Server が今持っているゾーン (つないだ接続の購読から控える)
            var liveSocket = null;
            var zonesPresent = {};
            var zonesKnown = false;
            function socketLive() { return !!(liveSocket && liveSocket.readyState === 1); }
            function trackZones(text) {
                var body = null;
                try { body = JSON.parse(text.slice(text.indexOf('\\n\\n') + 2)); } catch(e) { return; }
                if (!body) { return; }
                var add = function(list) {
                    if (!Array.isArray(list)) { return; }
                    for (var i = 0; i < list.length; i++) {
                        if (list[i] && list[i].zone_id) { zonesPresent[list[i].zone_id] = true; }
                    }
                };
                if (Array.isArray(body.zones)) { zonesPresent = {}; zonesKnown = true; add(body.zones); }
                add(body.zones_added);
                add(body.zones_changed);
                if (Array.isArray(body.zones_removed)) {
                    for (var j = 0; j < body.zones_removed.length; j++) { delete zonesPresent[body.zones_removed[j]]; }
                }
            }

            // Roon Server は画面のゾーンを外してくることがある (deactivate)。ページはそれを localStorage にも
            // 書くので、以後は読み直してもアプリを起動し直してもロゴのままになる。「ゾーンを保つ」が ON なら、
            // 控えのゾーンを戻して読み直す。ゾーンが Roon にまだ無い間 (Roon Server の起動直後や、ゾーンの
            // 機器が落ちている間) は現れるまで待つ。ゾーンの有無が読めなかった時のために時間でも戻す。
            // 外され続けた時に読み直しが止まらなくなるのを防ぐため、10 分に 6 回までに限る
            var pendingSince = 0;
            function onZoneCleared(how) {
                if (!isTop || !keepZone || !displayZoneId || pendingSince) { return; }
                pendingSince = Date.now();
                post('roonNote', 'zone cleared by Roon Server (' + how + '), zone present: ' + !!zonesPresent[displayZoneId]);
            }
            function tryRestore() {
                if (!pendingSince) { return; }
                var waited = Date.now() - pendingSince;
                if (waited < 2000) { return; }
                if (pageZone()) { pendingSince = 0; return; }
                if (!socketLive()) { return; }
                if (!zonesPresent[displayZoneId] && waited < (zonesKnown ? 180000 : 30000)) { return; }
                var now = Date.now();
                var times = [];
                try {
                    times = JSON.parse(sessionStorage.getItem('rd_restores') || '[]')
                        .filter(function(t) { return now - t < 600000; });
                } catch(e) {}
                if (times.length >= 6) { return; }
                times.push(now);
                try {
                    sessionStorage.setItem('rd_restores', JSON.stringify(times));
                    localStorage.setItem('active_zone', displayZoneId);
                } catch(e) { return; }
                pendingSince = 0;
                post('roonNote', 'zone ' + displayZoneId + ' restored, reloading (' + times.length + ' in 10 min)');
                location.reload();
            }

            // つながっているのに曲の画面が 20 秒出なければアプリに知らせる
            var logoSince = 0;
            function checkLogo() {
                tryRestore();
                var ui = document.getElementById('uiParent');
                var zone = pageZone();
                // ゾーンが未設定の間と、ゾーンが Roon に無い間のロゴは、読み直しても変わらないので数えない
                if (!ui || !socketLive() || !zone || (zonesKnown && !zonesPresent[zone])) { logoSince = 0; return; }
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
                if (state) { post('roonLogo', state); }
            }
            if (isTop) { setInterval(checkLogo, 2000); }

            function ping() { post('roonActivity', 'ping'); }
            function saveZoneId(zid) {
                pendingSince = 0;
                if (zid && zid !== displayZoneId) {
                    displayZoneId = zid;
                    post('roonZoneId', zid);
                }
            }

            // console.log傍受: "display zone callback: <zone_id>" を捕捉
            var _log = console.log;
            console.log = function() {
                _log.apply(console, arguments);
                var msg = Array.prototype.slice.call(arguments).join(' ');
                var m = msg.match(/display zone callback:\\s*([0-9a-f]+)/);
                if (m) { saveZoneId(m[1]); }
                else if (msg.indexOf('display zone callback: null') === 0) { onZoneCleared('callback'); }
                if (msg.indexOf('display zone callback:') === 0) { saveDisplayKey(); }
            };

            function handleText(text) {
                if (text.indexOf('zones_seek_changed') >= 0) {
                    var match = !displayZoneId || text.indexOf(displayZoneId) >= 0;
                    if (match) { ping(); }
                }
                if (!isTop) { return; }
                if (text.indexOf('"zones":') >= 0 || text.indexOf('"zones_added"') >= 0 ||
                    text.indexOf('"zones_removed"') >= 0 || text.indexOf('"zones_changed"') >= 0) {
                    trackZones(text);
                }
                if (text.indexOf('com.roonlabs.zonedisplay:1/deactivate') >= 0) { onZoneCleared('deactivate'); }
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
                ws.addEventListener('open', function() {
                    opened = true; liveSocket = ws; zonesPresent = {}; zonesKnown = false;
                });
                ws.addEventListener('close', function() {
                    if (ws === liveSocket) { zonesPresent = {}; zonesKnown = false; }
                    if (!opened) { post('roonSocketFailed', 'closed'); }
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
        prefsController?.onSave = { [weak self] _, _ in
            guard let self = self else { return }
            // 「ゾーンを保つ」は注入スクリプトに埋め込むので、入れ直してから読み込む
            self.installUserScripts(on: self.webView.configuration.userContentController)
            self.loadCurrentURL()
        }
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
