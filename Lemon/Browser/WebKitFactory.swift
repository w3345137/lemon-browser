import SwiftUI
import WebKit
import Network
import SystemConfiguration

/// WebKit can resolve and connect directly even when CFNetwork reports a manual proxy.
@MainActor
private final class SystemWebProxy {
    static let shared = SystemWebProxy()
    private let stores = NSHashTable<WKWebsiteDataStore>.weakObjects()
    private var observer: SCDynamicStore?

    private init() {
        observer = SCDynamicStoreCreate(nil, "Lemon system proxy" as CFString, { _, _, _ in
            Task { @MainActor in SystemWebProxy.shared.refresh() }
        }, nil)
        if let observer {
            SCDynamicStoreSetNotificationKeys(observer, ["State:/Network/Global/Proxies"] as CFArray, nil)
            SCDynamicStoreSetDispatchQueue(observer, .main)
        }
    }

    func register(_ store: WKWebsiteDataStore) {
        guard !stores.contains(store) else { return }
        stores.add(store)
        store.proxyConfigurations = configurations()
    }

    private func refresh() {
        let proxies = configurations()
        for store in stores.allObjects { store.proxyConfigurations = proxies }
    }

    private func configurations() -> [ProxyConfiguration] {
        guard let s = SCDynamicStoreCopyProxies(nil) as? [String:Any],
              s["ProxyAutoConfigEnable"] as? Int != 1, s["ProxyAutoDiscoveryEnable"] as? Int != 1 else { return [] }
        func endpoint(_ kind: String) -> NWEndpoint? {
            guard s[kind + "Enable"] as? Int == 1, let host = s[kind + "Proxy"] as? String,
                  !host.isEmpty, let number = s[kind + "Port"] as? Int,
                  let raw = UInt16(exactly:number), raw > 0, let port = NWEndpoint.Port(rawValue:raw) else { return nil }
            return .hostPort(host:.init(host),port:port)
        }
        let http = endpoint("HTTP"), https = endpoint("HTTPS")
        var proxy: ProxyConfiguration
        if let https, http == https {
            proxy = ProxyConfiguration(httpCONNECTProxy:https)
        } else if http == nil, https == nil, let socks = endpoint("SOCKS") {
            proxy = ProxyConfiguration(socksv5Proxy:socks)
        } else {
            // Mixed per-scheme settings and PAC require WebKit's system resolver.
            return []
        }
        var exclusions = s["ExceptionsList"] as? [String] ?? []
        if s["ExcludeSimpleHostnames"] as? Int == 1 { exclusions.append("<local>") }
        proxy.excludedDomains = exclusions
        return [proxy]
    }
}


enum WebKitFactory {
    /// Capture only the Enter used to confirm an IME composition. The isolated
    /// world shares DOM events with the page, without exporting app state to it.
    static let inputMethodCompatibilityScript = WKUserScript(
        source: #"""
        (() => {
          const states = new WeakMap();
          const editorFor = (event) => {
            const target = event.composedPath()[0] || event.target;
            if (!(target instanceof Element)) return null;
            if (target instanceof HTMLTextAreaElement) return target;
            if (target instanceof HTMLInputElement) {
              return /^(text|search|email|url|tel|password|number)$/.test(target.type) ? target : null;
            }
            return target.isContentEditable ? target.closest('[contenteditable]') : null;
          };
          const stateFor = (editor) => {
            if (!states.has(editor)) states.set(editor, {
              composing: false, endedAt: null, confirmedAt: null, suppressKeyUp: false
            });
            return states.get(editor);
          };
          const isEnter = (event) => event.key === 'Enter'
            || event.code === 'Enter' || event.code === 'NumpadEnter';
          window.addEventListener('compositionstart', (event) => {
            const editor = editorFor(event); if (!editor) return;
            const state = stateFor(editor);
            state.composing = true; state.endedAt = null; state.confirmedAt = null;
            state.suppressKeyUp = false;
          }, true);
          window.addEventListener('compositionend', (event) => {
            const editor = editorFor(event); if (!editor) return;
            const state = stateFor(editor);
            state.composing = false;
            // In spec-order engines, the confirming keydown was handled already.
            state.endedAt = state.confirmedAt !== null
              && Math.abs(event.timeStamp - state.confirmedAt) < 50 ? null : event.timeStamp;
            state.confirmedAt = null;
          }, true);
          window.addEventListener('keydown', (event) => {
            const editor = editorFor(event); if (!editor || !isEnter(event)) return;
            const state = stateFor(editor);
            // Explicit modified shortcuts keep their normal meaning.
            if (event.metaKey || event.ctrlKey || event.altKey || event.shiftKey) {
              state.suppressKeyUp = false; return;
            }
            const justEnded = state.endedAt !== null && Math.abs(event.timeStamp - state.endedAt) < 50;
            const confirming = event.isComposing || event.keyCode === 229 || state.composing || justEnded;
            state.suppressKeyUp = confirming;
            if (!confirming) return;
            state.endedAt = null;
            state.confirmedAt = event.timeStamp;
            // Do not cancel native text confirmation while composition is active.
            // Older WebKit commits before keydown; suppress implicit form submit then.
            if (!event.isComposing && !state.composing) event.preventDefault();
            event.stopImmediatePropagation();
          }, true);
          window.addEventListener('keyup', (event) => {
            const editor = editorFor(event); if (!editor || !isEnter(event)) return;
            const state = stateFor(editor);
            if (!state.suppressKeyUp) return;
            state.suppressKeyUp = false;
            event.preventDefault(); event.stopImmediatePropagation();
          }, true);
        })();
        """#,
        injectionTime: .atDocumentStart,
        forMainFrameOnly: false,
        in: .defaultClient
    )

    @MainActor
    static func makeConfiguration(isPrivate: Bool, dataStore: WKWebsiteDataStore? = nil) -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore ?? (isPrivate ? .nonPersistent() : .default())
        SystemWebProxy.shared.register(configuration.websiteDataStore)
        MicrosoftLoginResourcePolicy.configure(configuration)
        configuration.applicationNameForUserAgent = SafariIdentity.applicationName
        configuration.defaultWebpagePreferences.preferredContentMode = .desktop
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        configuration.preferences.isElementFullscreenEnabled = true
        configuration.mediaTypesRequiringUserActionForPlayback = []

        let hoverScript = WKUserScript(
            source: """
            document.addEventListener('mouseover', function(event) {
              const link = event.target.closest('a');
              if (link && link.href) {
                window.webkit.messageHandlers.lemonHover.postMessage(link.href);
              }
            }, true);
            document.addEventListener('mouseout', function(event) {
              const link = event.target.closest('a');
              if (link) {
                window.webkit.messageHandlers.lemonHover.postMessage('');
              }
            }, true);
            """,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: false
        )
        configuration.userContentController.addUserScript(inputMethodCompatibilityScript)
        configuration.userContentController.addUserScript(hoverScript)
        configuration.userContentController.addUserScript(CredentialBridge.captureScript)
        configuration.userContentController.addUserScript(MediaAudibilityBridge.userScript)
        configuration.userContentController.addUserScript(MediaAudibilityBridge.webAudioScript)
        configuration.userContentController.addUserScript(MediaAudibilityBridge.tabMuteScript)
        configuration.userContentController.addUserScript(ExternalApplicationPolicy.userGestureScript)
        configuration.userContentController.addUserScript(TencentMeetingPlaybackBridge.userScript)
        #if !APP_STORE
        // 特定第三方影视站的兼容脚本不属于通用浏览器能力，也不进入商店版本。
        configuration.userContentController.addUserScript(WangfeiPlaybackBridge.userScript)
        #endif
        ContentBlocker.shared.install(on: configuration)
        return configuration
    }

    @MainActor
    static func makeWebView(isPrivate: Bool, dataStore: WKWebsiteDataStore? = nil) -> WKWebView {
        let webView = WKWebView(frame: .zero, configuration: makeConfiguration(isPrivate: isPrivate, dataStore: dataStore))
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsMagnification = true
        webView.allowsLinkPreview = true
        // 公开 API：允许 Safari“开发”菜单检查本应用网页。
        // 不使用 WebKit 私有 SPI，以满足 Mac App Store 审核要求。
        webView.isInspectable = true
        return webView
    }
}

struct WebViewStackEntry {
    let id: UUID
    let webView: WKWebView
}

/// 一个窗口只创建一个原生 WebView 宿主。所有已加载标签持续留在这个宿主中，
/// 切换标签只改变可见性，避免反复 remove/addSubview 导致 WebKit 重新布局、
/// 后台页面被节流后恢复，以及元素全屏期间父视图被替换。
struct WebViewStackPane: NSViewRepresentable {
    let entries: [WebViewStackEntry]
    let selectedID: UUID?
    let focusRequestID: UUID?

    func makeNSView(context: Context) -> WebViewStackContainer {
        let container = WebViewStackContainer()
        container.sync(entries: entries, selectedID: selectedID, focusRequestID: focusRequestID)
        return container
    }

    func updateNSView(_ nsView: WebViewStackContainer, context: Context) {
        nsView.sync(entries: entries, selectedID: selectedID, focusRequestID: focusRequestID)
    }
}

final class WebViewStackContainer: NSView {
    private var webViews: [UUID: WKWebView] = [:]
    private var fullscreenObservers: [UUID: NSKeyValueObservation] = [:]
    private var selectedID: UUID?
    private var handledFocusRequestID: UUID?
    private var windowKeyObserver: NSObjectProtocol?
    private final class SavedFocus {
        weak var view: NSView?
        init(_ view: NSView) { self.view = view }
    }
    private var savedFocus: [UUID: SavedFocus] = [:]

    deinit {
        if let windowKeyObserver {
            NotificationCenter.default.removeObserver(windowKeyObserver)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let observer = windowKeyObserver {
            NotificationCenter.default.removeObserver(observer)
            windowKeyObserver = nil
        }
        guard let window else { return }
        // ⌘Tab 回浏览器、点 Dock 图标或点窗口 chrome 激活时，AppKit 只恢复窗口
        // 记住的 first responder；若它落在页签条/工具栏上，或随已关闭的查找栏
        // 一起丢给窗口本身，空格等按键就到不了页面（视频空格暂停失效）。
        // 窗口重新成为 key 时把焦点还给出选中页的 WKWebView。
        windowKeyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.restorePageFocusOnWindowKey() }
        }
    }

    func sync(entries: [WebViewStackEntry], selectedID: UUID?, focusRequestID: UUID? = nil) {
        if let oldID = self.selectedID, let oldView = webViews[oldID],
           let responder = window?.firstResponder as? NSView,
           responder === oldView || responder.isDescendant(of: oldView) {
            savedFocus[oldID] = SavedFocus(responder)
        }
        self.selectedID = selectedID
        let desiredIDs = Set(entries.map(\.id))
        savedFocus = savedFocus.filter { desiredIDs.contains($0.key) }

        for id in Array(webViews.keys) where !desiredIDs.contains(id) {
            removeWebView(id: id)
        }

        for entry in entries {
            if webViews[entry.id] !== entry.webView {
                removeWebView(id: entry.id)
                webViews[entry.id] = entry.webView
                observeFullscreen(of: entry.webView, id: entry.id)
            }
            installIfAvailable(entry.webView, id: entry.id)
        }
        needsLayout = true

        if let focusRequestID, focusRequestID != handledFocusRequestID {
            handledFocusRequestID = focusRequestID
            focusSelectedWebView(requestID: focusRequestID, attemptsRemaining: 2)
        }
    }

    override func layout() {
        super.layout()
        for view in webViews.values where view.superview === self {
            view.frame = bounds
        }
    }

    private func installIfAvailable(_ webView: WKWebView, id: UUID) {
        // WebKit 在元素全屏期间拥有 WKWebView 的父视图。进入和退出动画结束前
        // 都不触碰层级，等 KVO 回到 notInFullscreen 后再恢复到稳定宿主。
        guard webView.fullscreenState == .notInFullscreen else { return }
        if webView.superview !== self {
            webView.translatesAutoresizingMaskIntoConstraints = true
            webView.autoresizingMask = [.width, .height]
            webView.frame = bounds
            addSubview(webView)
        }
        webView.frame = bounds
        let isHidden = id != selectedID
        if isHidden { relinquishKeyboardFocus(in: webView) }
        webView.isHidden = isHidden
    }

    /// NSCollectionView 在点击页签后会继续持有键盘焦点。等 SwiftUI/AppKit
    /// 完成本轮显隐与布局，再把 first responder 交给目标 WKWebView；若窗口
    /// 挂载慢一拍，最多重试两轮主队列，不做固定时间等待。
    private func focusSelectedWebView(requestID: UUID, attemptsRemaining: Int) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.handledFocusRequestID == requestID,
                  let selectedID = self.selectedID,
                  let webView = self.webViews[selectedID] else { return }
            guard webView.superview === self, !webView.isHidden, let window = webView.window else {
                guard attemptsRemaining > 0 else { return }
                self.focusSelectedWebView(
                    requestID: requestID,
                    attemptsRemaining: attemptsRemaining - 1
                )
                return
            }
            // Preserve WebKit's internal responder (and its focused frame) when
            // possible. Never force DOM focus onto body or synthesize a click.
            if let responder = self.savedFocus[selectedID]?.view,
               responder.window === window,
               responder === webView || responder.isDescendant(of: webView),
               window.makeFirstResponder(responder) { return }
            window.makeFirstResponder(webView)
        }
    }

    /// 窗口重新成为 key 时恢复页面焦点。仅处理 first responder 不在页面里的
    /// 情况：页面本就持有焦点时不碰（保留 WebKit 内部 responder 与 DOM 焦点），
    /// 地址栏/查找栏等文本编辑持有焦点时不抢。
    private func restorePageFocusOnWindowKey() {
        guard let window,
              let selectedID, let webView = webViews[selectedID],
              webView.superview === self, !webView.isHidden else { return }
        if let responder = window.firstResponder as? NSView {
            if responder === webView || responder.isDescendant(of: webView) { return }
            // 文本编辑的 first responder 是共享 field editor（NSTextView），
            // 未进入编辑的 NSTextField 则直接占据；两者都不抢。
            if responder is NSTextView || responder is NSTextField { return }
        }
        if let responder = savedFocus[selectedID]?.view,
           responder.window === window,
           responder === webView || responder.isDescendant(of: webView),
           window.makeFirstResponder(responder) { return }
        window.makeFirstResponder(webView)
    }

    private func observeFullscreen(of webView: WKWebView, id: UUID) {
        fullscreenObservers[id]?.invalidate()
        fullscreenObservers[id] = webView.observe(\.fullscreenState, options: [.new]) { [weak self, weak webView] _, _ in
            DispatchQueue.main.async {
                guard let self, let webView,
                      webView.fullscreenState == .notInFullscreen else { return }
                guard self.webViews[id] === webView else {
                    if webView.superview === self { webView.removeFromSuperview() }
                    return
                }
                self.installIfAvailable(webView, id: id)
            }
        }
    }

    private func relinquishKeyboardFocus(in webView: WKWebView) {
        guard let window, let responder = window.firstResponder as? NSView,
              responder === webView || responder.isDescendant(of: webView) else { return }
        // WebKit releases Secure Event Input when its responder resigns.
        // Do that while the view is still attached and eligible for focus.
        window.makeFirstResponder(nil)
    }

    private func removeWebView(id: UUID) {
        fullscreenObservers[id]?.invalidate()
        fullscreenObservers.removeValue(forKey: id)
        guard let webView = webViews.removeValue(forKey: id) else { return }
        // 正在全屏时由 WebKit 管理层级；关闭流程会先退出全屏，回到普通状态后
        // WebKit 自行清理占位视图。这里绝不能从全屏窗口强行拔出 WebView。
        if webView.fullscreenState == .notInFullscreen, webView.superview === self {
            relinquishKeyboardFocus(in: webView)
            webView.removeFromSuperview()
        }
    }
}
