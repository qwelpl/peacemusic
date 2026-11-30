import AppKit
import OSLog
import WebKit

// Plays Spotify inside Peace, the way AppleMusicEngine plays Apple Music: Spotify's web
// player runs in a hidden web view, so the Spotify app never has to be open. Peace reads
// what's playing from the page and presses the page's own buttons. Songs are picked in
// the Spotify window, or from any Spotify app through Connect, where Peace shows up as
// "Web Player".
@MainActor
final class SpotifyEngine: NSObject {
    private(set) var snapshot = PlayerSnapshot()
    private(set) var status: BridgeStatus = .signedOut
    private(set) var artworkURL: URL?
    var onChange: () -> Void = {}

    private var webView: WKWebView!
    private var hostWindow: NSWindow?
    private var browseWindow: NSWindow?
    private var popupWindows: [WKWebView: NSWindow] = [:]
    private var started = false

    // Set once someone signs in, so Peace only loads Spotify for people who use it.
    private static let usedKey = "spotifySignedIn"
    var isEnabled: Bool { UserDefaults.standard.bool(forKey: Self.usedKey) }

    private static let logger = Logger(subsystem: "com.qwelpl.peacemusic", category: "spotify")
    private static let home = URL(string: "https://open.spotify.com/")!
    private static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"

    func start() {
        guard !started else { return }
        started = true
        status = .loading
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.userContentController.add(SpotifyMessageHandler(self), name: "peaceSpotify")
        configuration.userContentController.addUserScript(WKUserScript(
            source: Self.hookScript, injectionTime: .atDocumentStart, forMainFrameOnly: true
        ))
        configuration.userContentController.addUserScript(WKUserScript(
            source: Self.bridgeScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true
        ))
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 1100, height: 760), configuration: configuration)
        webView.customUserAgent = Self.userAgent
        webView.uiDelegate = self
        webView.navigationDelegate = self
        webView.isInspectable = true
        keepPageAwake()
        hide()
        webView.load(URLRequest(url: Self.home))
    }

    private func hide() {
        let window = hostWindow ?? {
            let window = NSWindow(contentRect: webView.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            window.isReleasedWhenClosed = false
            window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
            window.level = .init(rawValue: NSWindow.Level.normal.rawValue - 1)
            hostWindow = window
            return window
        }()
        window.contentView = webView
        window.orderBack(nil)
        setPageHidden(true)
    }

    // Hidden web views are throttled unless WebKit is told they're never covered.
    private func keepPageAwake() {
        let selector = NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")
        guard let method = class_getInstanceMethod(WKWebView.self, selector) else { return }
        typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
        unsafeBitCast(method_getImplementation(method), to: Setter.self)(webView, selector, false)
    }

    private func setPageHidden(_ hidden: Bool) {
        let css = hidden ? "html { visibility: hidden !important; } * { animation: none !important; transition: none !important; }" : ""
        webView?.evaluateJavaScript("""
        (() => {
            let style = document.getElementById('peace-hide');
            if (!style) { style = document.createElement('style'); style.id = 'peace-hide'; document.documentElement.appendChild(style); }
            style.textContent = \(String(reflecting: css));
        })();
        """)
    }

    /// Shows the web player in a window: to log in, or to pick something to play.
    func showWindow() {
        start()
        let window = browseWindow ?? {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1100, height: 760),
                styleMask: [.titled, .closable, .resizable, .miniaturizable],
                backing: .buffered, defer: false
            )
            window.title = "Spotify"
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            browseWindow = window
            return window
        }()
        window.contentView = webView
        setPageHidden(false)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if status == .signedOut { run("peace.press('login-button')") }
    }

    func signOut() {
        UserDefaults.standard.set(false, forKey: Self.usedKey)
        let store = WKWebsiteDataStore.default()
        store.fetchDataRecords(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes()) { records in
            let spotify = records.filter { $0.displayName.contains("spotify") }
            store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), for: spotify) {
                MainActor.assumeIsolated { _ = self.webView?.load(URLRequest(url: Self.home)) }
            }
        }
        status = .signedOut
        snapshot = PlayerSnapshot()
        artworkURL = nil
        onChange()
    }

    fileprivate func receive(_ body: Any) {
        guard let message = body as? [String: Any] else { return }
        let signedIn = message["signedIn"] as? Bool ?? false
        let newStatus: BridgeStatus = signedIn ? .ok : .signedOut
        if newStatus != status { Self.logger.notice("signed in: \(signedIn)") }
        status = newStatus
        if signedIn { UserDefaults.standard.set(true, forKey: Self.usedKey) }

        var next = PlayerSnapshot()
        next.state = message["playing"] as? Bool == true ? .playing : .paused
        next.position = message["time"] as? Double ?? 0
        next.volume = message["volume"] as? Double ?? 1
        next.shuffle = message["shuffle"] as? Bool ?? false
        next.repeatMode = switch message["repeat"] as? Int {
        case 1: .all
        case 2: .one
        default: .off
        }
        if let item = message["item"] as? [String: Any], let id = item["id"] as? String, !id.isEmpty {
            next.track = Track(
                id: id,
                title: item["title"] as? String ?? "",
                artist: item["artist"] as? String ?? "",
                album: item["album"] as? String ?? "",
                duration: item["duration"] as? Double ?? 0
            )
            artworkURL = (item["artwork"] as? String).flatMap(URL.init(string:))
        } else {
            next.state = .stopped
            artworkURL = nil
        }
        next.capturedAt = Date()
        snapshot = next
        onChange()
    }

    func fetchSnapshot() -> PlayerSnapshot {
        var current = snapshot
        if current.state == .playing {
            current.position += Date().timeIntervalSince(current.capturedAt)
        }
        current.capturedAt = Date()
        return current
    }

    func fetchCurrentArtwork() async -> Data? {
        guard let artworkURL else { return nil }
        return try? await URLSession.shared.data(from: artworkURL).0
    }

    // MARK: Commands

    func playPause() { run("peace.press('control-button-playpause')") }
    func pause() { run("if (peace.playing()) peace.press('control-button-playpause')") }
    func next() { run("peace.press('control-button-skip-forward')") }
    func previous() { run("peace.press('control-button-skip-back')") }
    func seek(to seconds: Double) { run("peace.seek(\(max(seconds, 0)))") }
    func setVolume(_ volume: Double) { run("peace.volume(\(min(max(volume, 0), 1)))") }
    func setShuffle(_ on: Bool) { run("peace.shuffle(\(on))") }
    func setRepeat(_ mode: RepeatMode) { run("peace.repeat(\(mode == .all ? 1 : mode == .one ? 2 : 0))") }

    private func run(_ script: String) {
        webView?.evaluateJavaScript("(() => { if (window.peace) { \(script); } })()") { _, error in
            if let error { Self.logger.error("command failed: \(error.localizedDescription)") }
        }
    }

    // MARK: Scripts

    // Runs before the page: keeps the media element Spotify plays through, and the media
    // key handlers it registers, which seek more reliably than the progress bar.
    private static let hookScript = """
    (() => {
        window.__peaceHandlers = {};
        const session = navigator.mediaSession;
        if (session && session.setActionHandler) {
            const set = session.setActionHandler.bind(session);
            session.setActionHandler = (action, handler) => { window.__peaceHandlers[action] = handler; return set(action, handler); };
        }
        const play = HTMLMediaElement.prototype.play;
        HTMLMediaElement.prototype.play = function () { window.__peaceMedia = this; return play.apply(this, arguments); };
    })();
    """

    private static let bridgeScript = """
    (() => {
        const find = id => document.querySelector(`[data-testid="${id}"]`);
        const attribute = (id, name) => { const element = find(id); return element ? element.getAttribute(name) || '' : ''; };
        const clock = text => {
            if (!text) return NaN;
            const parts = text.replace('-', '').trim().split(':').map(Number);
            return parts.some(isNaN) ? NaN : parts.reduce((total, part) => total * 60 + part, 0);
        };
        const range = id => document.querySelector(`[data-testid="${id}"] input[type="range"]`);
        const repeatState = () => {
            const checked = attribute('control-button-repeat', 'aria-checked');
            if (checked === 'mixed') return 2;
            if (checked === 'true') return /one/i.test(attribute('control-button-repeat', 'aria-label')) ? 2 : 1;
            return 0;
        };
        const peace = window.peace = {
            press: id => { const button = find(id); if (button) button.click(); },
            playing: () => {
                const media = window.__peaceMedia;
                if (media && !media.paused && media.readyState > 1) return true;
                const state = navigator.mediaSession && navigator.mediaSession.playbackState;
                if (state === 'playing' || state === 'paused') return state === 'playing';
                // Logged out, the button reads Pause but is disabled.
                const button = find('control-button-playpause');
                return !!button && !button.disabled && /pause/i.test(button.getAttribute('aria-label') || '');
            },
            seek: seconds => {
                const handler = window.__peaceHandlers.seekto;
                if (handler) return handler({ action: 'seekto', seekTime: seconds });
                if (window.__peaceMedia) window.__peaceMedia.currentTime = seconds;
            },
            volume: value => {
                const input = range('volume-bar');
                if (input) {
                    const max = Number(input.max) || 1;
                    Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set.call(input, String(value * max));
                    input.dispatchEvent(new Event('input', { bubbles: true }));
                    input.dispatchEvent(new Event('change', { bubbles: true }));
                } else if (window.__peaceMedia) {
                    window.__peaceMedia.volume = value;
                }
            },
            shuffle: on => {
                if ((attribute('control-button-shuffle', 'aria-checked') === 'true') !== on) peace.press('control-button-shuffle');
            },
            repeat: mode => {
                for (let i = 0; i < 3 && repeatState() !== mode; i++) peace.press('control-button-repeat');
            },
        };
        const trackID = widget => {
            for (const link of (widget ? widget.querySelectorAll('a[href]') : [])) {
                const match = decodeURIComponent(link.getAttribute('href')).match(/track[:\\/]([A-Za-z0-9]{22})/);
                if (match) return 'spotify:track:' + match[1];
            }
            return null;
        };
        const post = () => {
            const metadata = navigator.mediaSession && navigator.mediaSession.metadata;
            const widget = find('now-playing-widget');
            const progress = range('playback-progressbar');
            let time = clock((find('playback-position') || {}).textContent);
            let duration = clock((find('playback-duration') || {}).textContent);
            if (progress && Number(progress.max) > 0) {
                time = Number(progress.value) / 1000;
                duration = Number(progress.max) / 1000;
            }
            // The media element's clock is finer than the page's, when they agree.
            const media = window.__peaceMedia;
            if (media && isFinite(media.currentTime) && Math.abs(media.currentTime - time) < 1.5) time = media.currentTime;
            const volumeInput = range('volume-bar');
            const volume = volumeInput ? Number(volumeInput.value) / (Number(volumeInput.max) || 1) : (media ? media.volume : 1);
            const title = metadata ? metadata.title : '';
            const artist = metadata ? metadata.artist : '';
            const artwork = metadata && metadata.artwork && metadata.artwork.length
                ? metadata.artwork.slice().sort((a, b) => parseInt(b.sizes || '0') - parseInt(a.sizes || '0'))[0].src : null;
            window.webkit.messageHandlers.peaceSpotify.postMessage({
                signedIn: !find('login-button') && !!(find('user-widget-link') || widget),
                playing: peace.playing(),
                time: isFinite(time) ? time : 0,
                volume: isFinite(volume) ? volume : 1,
                shuffle: attribute('control-button-shuffle', 'aria-checked') === 'true',
                repeat: repeatState(),
                item: title ? {
                    id: trackID(widget) || ('spotify:' + title + '|' + artist),
                    title, artist,
                    album: metadata.album || '',
                    duration: isFinite(duration) ? duration : 0,
                    artwork,
                } : null,
            });
        };
        setInterval(post, 500);
        post();
    })();
    """
}

extension SpotifyEngine: WKUIDelegate, WKNavigationDelegate, NSWindowDelegate {
    // Log in with Google, Apple or Facebook opens a popup.
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        let popup = WKWebView(frame: NSRect(x: 0, y: 0, width: 520, height: 680), configuration: configuration)
        popup.customUserAgent = Self.userAgent
        popup.uiDelegate = self
        popup.navigationDelegate = self
        let window = NSWindow(contentRect: popup.frame, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Log in to Spotify"
        window.isReleasedWhenClosed = false
        window.contentView = popup
        window.center()
        window.makeKeyAndOrderFront(nil)
        popupWindows[popup] = window
        return popup
    }

    func webViewDidClose(_ webView: WKWebView) {
        popupWindows.removeValue(forKey: webView)?.orderOut(nil)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if webView == self.webView, browseWindow?.isVisible != true { setPageHidden(true) }
        Self.logger.notice("loaded: \(webView.url?.absoluteString ?? "-")")
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Self.logger.error("failed: \(error.localizedDescription)")
    }

    func windowWillClose(_ notification: Notification) {
        guard (notification.object as? NSWindow) === browseWindow else { return }
        DispatchQueue.main.async {
            self.hide()
            // Login finishes on accounts.spotify.com; come back to the player.
            if self.webView.url?.host != Self.home.host { self.webView.load(URLRequest(url: Self.home)) }
        }
    }
}

private final class SpotifyMessageHandler: NSObject, WKScriptMessageHandler {
    weak var engine: SpotifyEngine?

    init(_ engine: SpotifyEngine) { self.engine = engine }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        let body = message.body
        MainActor.assumeIsolated { engine?.receive(body) }
    }
}
