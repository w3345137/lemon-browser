import AppKit
import Combine
import OSLog
import WebKit

enum BrowserTabTitle {
    static func display(documentTitle: String?, url: URL?) -> String {
        if let title = documentTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return title
        }
        guard let url, url.absoluteString != "about:blank" else { return "新标签页" }
        if url.isFileURL { return url.lastPathComponent.isEmpty ? "新标签页" : url.lastPathComponent }
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return "新标签页" }
        // Do not expose embedded credentials in tab titles. Keep paths and query
        // strings; only omit cosmetic URL components, not the destination.
        parts.user = nil
        parts.password = nil
        if let host = parts.host, host.hasPrefix("www.") { parts.host = String(host.dropFirst(4)) }
        if (parts.scheme == "https" && parts.port == 443) || (parts.scheme == "http" && parts.port == 80) { parts.port = nil }
        if parts.path == "/" { parts.path = "" }
        var result = parts.string ?? url.absoluteString
        if result.hasPrefix("https://") { result.removeFirst(8) }
        else if result.hasPrefix("http://") { result.removeFirst(7) }
        return result.isEmpty ? "新标签页" : result
    }
}

private let tencentMeetingPlaybackLog = Logger(
    subsystem: "com.lemon.browser",
    category: "TencentMeetingPlayback"
)

enum BrowserTabLifecycleState: String {
    case active
    case warm
    case suspended
    case discarded
}

enum BrowserTabMediaState: Equatable {
    case none
    case playing
    case paused
    case suspended
}

@MainActor
final class BrowserTab: NSObject, ObservableObject, Identifiable {
    let id = UUID()
    let isPrivate: Bool
    private let sessionDataStore: WKWebsiteDataStore?

    @Published var title: String
    @Published var url: URL?
    @Published var isStartPage: Bool
    @Published var isLoading = false
    @Published private(set) var navigationError: String?
    @Published private(set) var isContentBlocked = false
    private(set) var contentBlockingBypassURL: URL?
    @Published private(set) var slowPageNotice: String?
    @Published private(set) var canRetrySlowPage = false
    @Published var estimatedProgress: Double = 0
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var favicon: NSImage?
    @Published var hoveredLink: String = ""
    @Published var findText = ""
    @Published var pageZoom: Double = 1
    @Published var isPinned = false
    @Published var lifecycleState: BrowserTabLifecycleState = .active
    @Published var lastAccessedAt = Date()
    @Published var mediaState: BrowserTabMediaState = .none
    /// WebContent 进程崩溃或被系统终止后置为 true；WKWebView 本身变成白屏，
    /// 由窗口层显示“页面已崩溃”占位，用户重新载入后清除。
    /// PageStage 观察的是 BrowserWindowState 而非单个 tab，因此这里必须
    /// 显式转发 objectWillChange，否则进程被杀后占位永远不会出现。
    @Published var webContentDidCrash = false {
        didSet {
            guard webContentDidCrash != oldValue else { return }
            windowState?.tabWebViewDidChange(self)
        }
    }

    private(set) var webView: WKWebView?
    private var loadingObserver: NSKeyValueObservation?
    private var loadingWasStopped = false
    private var titleObserver: NSKeyValueObservation?
    private var urlObserver: NSKeyValueObservation?
    private var lastOfferedCredential: (scope: String, username: String, password: String)?
    /// 页面内嵌的同站登录框（如 App Store Connect 内嵌的 idmsa.apple.com）。
    /// 键是 WebKit 给出的框架源；凭据只会填进源完全一致的框架。
    private var credentialFrames: [String: WKFrameInfo] = [:]
    /// 当前页面可用的凭据源：主框架在前，其后是内嵌登录框。
    @Published private(set) var credentialFrameScopes: [String] = []
    private(set) var savedScrollPosition: CGPoint?
    private var ownsScriptMessageHandlers = false
    private var localFileAccess: LocalFileAccessLease?
    private var fullscreenExitObserver: NSKeyValueObservation?
    private var fullscreenExitCompletions: [() -> Void] = []
    private weak var fullscreenExitWebView: WKWebView?
    private var lastTrustedUserGestureAt: Date?
    private var lastExternalApplicationOpen: (scheme: String, date: Date)?
    private var tencentLiveActivity: NSObjectProtocol?
    private(set) var tencentLivePlaybackMode = ""
    private var pageDialog: PageDialogPresenter?

    /// 从腾讯会议直播页被动观测到的 HLS（.m3u8）流地址，首个优先视为主清单。
    @Published private(set) var detectedLiveStreamURLs: [URL] = []
    /// 当前标签页接管中的原生 AVPlayer 低功耗控制器；非空时 PageStage 展示原生播放视图。
    @Published private(set) var nativeLivePlayer: NativeLivePlayerController?
    /// “刷新流地址”时短暂回到网页自动填密并拉取新流，拿到新流后自动切回原生播放。
    @Published private(set) var isReacquiringLiveStream = false
    @Published var nativeLivePlayerNotice: String?
    private var reacquireAudioOnlyPreference = false
    private var pendingTencentRoomPassword: (roomKey: String, password: String)?
    private var privateTencentRoomPasswords: [String: String] = [:]
    private var hasAttemptedTencentPasswordFill = false
    private var livePasswordStore: TencentLivePasswordStore = .shared

    var isNativeLivePlayerActive: Bool {
        nativeLivePlayer != nil
    }

    var canEnterNativeLivePlayer: Bool {
        !isNativeLivePlayerActive
            && !detectedLiveStreamURLs.isEmpty
            && TencentMeetingPlaybackBridge.isLivePage(url)
    }

    var hasSavedTencentLivePassword: Bool {
        guard let roomKey = TencentMeetingPlaybackBridge.liveRoomKey(for: url) else { return false }
        return savedTencentLivePassword(forRoomKey: roomKey) != nil
    }

    weak var windowState: BrowserWindowState?

    init(isPrivate: Bool, startURL: URL? = nil, loadsImmediately: Bool = true, dataStore: WKWebsiteDataStore? = nil) {
        self.isPrivate = isPrivate
        self.sessionDataStore = dataStore
        self.isStartPage = startURL == nil
        self.title = startURL == nil ? "起始页面" : "新标签页"
        self.url = startURL
        super.init()
        if let startURL, loadsImmediately {
            load(startURL)
        } else if startURL != nil {
            lifecycleState = .suspended
        }
    }

    var hasLoadedPage: Bool {
        !isStartPage && url != nil
    }

    var hasCommittedDocument: Bool {
        webView?.backForwardList.currentItem != nil
    }

    func resetToStartPageAfterDownload() {
        stopNativeLivePlayer()
        dismissPageDialog()
        dismissSlowPageNotice()
        failedRequest = nil
        pendingRequest = nil
        recoveryRequest = nil
        mainFrameMIMEType = nil
        navigationError = nil
        isContentBlocked = false
        isStartPage = true
        url = nil
        title = "起始页面"
        favicon = nil
        releaseWebView()
    }

    func goBack() {
        webView?.goBack()
    }

    func goForward() {
        webView?.goForward()
    }

    private var topResetNavigation: WKNavigation?
    private var pendingRequest: URLRequest?
    private var failedRequest: URLRequest?
    private var provisionalNavigation: WKNavigation?
    private var recoveryRequest: URLRequest?
    private var mainFrameMIMEType: String?
    private var slowPageWork: DispatchWorkItem?
    private var slowPageEpoch = UUID()
    private var slowPageDeadline = Date.distantPast
    static var slowPageDelay: TimeInterval = 30

    func dismissSlowPageNotice() {
        slowPageEpoch = UUID()
        slowPageWork?.cancel()
        slowPageWork = nil
        slowPageNotice = nil
        canRetrySlowPage = false
    }

    /// Only a user action can retry; authentication submissions are never replayed.
    func retrySlowPage() {
        guard canRetrySlowPage, let request = recoveryRequest,
              ["GET", "HEAD"].contains(request.httpMethod ?? "GET") else { return }
        let destination = Self.loginRestartURL(for: request.url)
        let revision = navigationRevision
        // Recheck at click time, not merely at the previous polling interval.
        webView?.evaluateJavaScript("""
            ![...document.querySelectorAll('input,textarea,[contenteditable=true]')].some(e =>
              e.isContentEditable ? !!e.textContent : !['hidden','submit','button','checkbox','radio'].includes(e.type) && !!e.value)
            """) { [weak self] result, _ in
                guard let self, self.navigationRevision == revision, self.canRetrySlowPage else { return }
                guard result as? Bool == true else {
                    self.canRetrySlowPage = false
                    self.slowPageNotice = "页面已有输入或暂时无法检查，请先保留填写内容后再手动操作。"
                    return
                }
                self.dismissSlowPageNotice()
                self.webView?.stopLoading()
                if let destination { self.load(destination) }
                else { self.topResetNavigation = self.ensureWebView().load(request) }
            }
    }

    static func loginRestartURL(for url: URL?) -> URL? {
        guard let url, url.scheme == "https", url.host == "login.microsoftonline.com",
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let redirect = parts.queryItems?.first(where: { $0.name == "redirect_uri" })?.value,
              let target = URL(string: redirect), target.scheme == "https", target.host == "partner.microsoft.com" else { return nil }
        return URL(string: "https://partner.microsoft.com/dashboard")
    }

    private func checkSlowPage(revision: UUID) {
        guard navigationRevision == revision, !loadingWasStopped, !webContentDidCrash,
              navigationError == nil, Self.supportsSlowPageInspection(mimeType: mainFrameMIMEType),
              let view = webView else { return }
        let epoch = slowPageEpoch
        var receivedResult = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self, weak view] in
            guard !receivedResult, let self, let view, self.webView === view,
                  self.navigationRevision == revision, self.slowPageEpoch == epoch else { return }
            self.slowPageNotice = "网页响应较慢，暂时无法检查页面内容。可继续等待，或通过地址栏重新打开网站入口。"
            self.canRetrySlowPage = false
        }
        // No page text, field values, OAuth parameters or resource URLs leave the page.
        view.evaluateJavaScript("""
            (() => {
                const visible = e => { const r=e.getBoundingClientRect(); const s=getComputedStyle(e); return r.width>0 && r.height>0 && s.visibility!=='hidden' && s.display!=='none'; };
                const fields = [...document.querySelectorAll('input,textarea')];
                const edited = fields.some(e => !['hidden','submit','button','checkbox','radio'].includes(e.type) && !!e.value);
                const content = (document.readyState==='complete' && document.scripts.length===0) ||
                    (document.body?.innerText.trim().length || 0)>80 ||
                    [...document.querySelectorAll('input:not([type=hidden]),textarea,video,canvas,iframe')].some(visible);
                return {content, edited};
            })()
            """) { [weak self, weak view] value, _ in
                receivedResult = true
                guard let self, let view, self.webView === view, self.navigationRevision == revision,
                      self.slowPageEpoch == epoch, !self.loadingWasStopped, self.navigationError == nil else { return }
                let result = value as? [String: Bool]
                if result?["content"] == true {
                    self.dismissSlowPageNotice()
                    return
                }
                self.slowPageNotice = "页面长时间未显示内容，可能仍在等待网络或网站脚本。可继续等待，或重新打开。"
                self.canRetrySlowPage = result?["edited"] == false &&
                    ["GET", "HEAD"].contains(self.recoveryRequest?.httpMethod ?? "")
                if Date() < self.slowPageDeadline { self.scheduleSlowPageCheck(revision: revision, delay: 5) }
            }
    }

    private func scheduleSlowPageCheck(revision: UUID, delay: TimeInterval) {
        slowPageWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.checkSlowPage(revision: revision) }
        slowPageWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func reload() {
        if let player = nativeLivePlayer {
            if case .failed = player.state {
                exitNativeLivePlayer(reacquireAndReturn: true)
            } else {
                player.reconnect()
            }
            return
        }
        resetContentBlockingBypass()
        savedScrollPosition = nil
        hasAttemptedTencentPasswordFill = false
        detectedLiveStreamURLs.removeAll()
        // 崩溃占位上的“重新载入”和菜单 ⌘R 走同一条路径；崩溃后
        // webView.reload() 会让 WebKit 重新拉起 WebContent 进程。
        webContentDidCrash = false
        // 崩溃后 WebKit 可能已把 webView.url 清空，此时 reload() 是空操作；
        // 用 tab 记住的 URL 重新加载（Chromium 对崩溃后台标签也是这个语义）。
        if let request = failedRequest {
            guard ["GET", "HEAD"].contains(request.httpMethod ?? "GET") else {
                navigationError = "该请求包含表单提交，不能安全地自动重发。请回到原表单重新提交。"
                return
            }
            topResetNavigation = ensureWebView().load(request)
            return
        }
        if webView?.url == nil, let remembered = url {
            load(remembered)
            return
        }
        topResetNavigation = webView?.reload()
    }

    func stopLoading() {
        navigationPolicyRevision = UUID()
        dismissSlowPageNotice()
        loadingWasStopped = true
        webView?.stopLoading()
        isLoading = false
        estimatedProgress = 0
    }

    func returnToLoadedPage() {
        guard webView?.backForwardList.currentItem != nil else { return }
        resetContentBlockingBypass()
        isContentBlocked = false
        failedRequest = nil
        pendingRequest = nil
        navigationError = nil
        syncNavigationState()
    }

    /// 页面侧媒体桥（MediaAudibilityBridge）上报的“可闻”状态。
    /// DOM 媒体与 Web Audio 分别在隔离世界和页面世界统计，Swift 侧做并集。
    private var audibleMediaSources = Set<String>()
    private var mediaFrames: [String: (WKFrameInfo, WKContentWorld)] = [:]
    private var mediaFrameTimer: Timer?

    func mediaAudibilityDidChange(source: String, audible: Bool, documentID: String = "main") {
        let key = "\(documentID):\(source == "webaudio" ? "webaudio" : "dom")"
        if audible { audibleMediaSources.insert(key) }
        else { audibleMediaSources.remove(key) }
        let newState: BrowserTabMediaState = audibleMediaSources.isEmpty ? .none : .playing
        if mediaState != newState { mediaState = newState }
    }

    func resetMediaAudibility() {
        audibleMediaSources.removeAll()
        mediaFrames.removeAll()
        mediaFrameTimer?.invalidate()
        mediaFrameTimer = nil
        if mediaState != .none { mediaState = .none }
    }

    /// 标签级静音（点击页签喇叭图标切换，对齐 Chromium）。页面侧由
    /// MediaAudibilityBridge.tabMuteScript 强制执行；标记本身跨导航保留，
    /// 直到用户再次点击或标签关闭。
    @Published var isAudioMuted = false {
        didSet {
            guard isAudioMuted != oldValue else { return }
            applyTabMuteToPage()
            nativeLivePlayer?.setMuted(isAudioMuted)
        }
    }

    func toggleAudioMute() {
        isAudioMuted.toggle()
    }

    /// 把当前静音状态注入主帧；页面脚本会经 postMessage 扇出到全部子帧。
    private func applyTabMuteToPage() {
        guard let webView else { return }
        let flag = isAudioMuted ? "true" : "false"
        webView.evaluateJavaScript(
            "window.__lemonApplyTabMute && window.__lemonApplyTabMute(\(flag))",
            in: nil,
            in: .page
        ) { _ in }
    }

    /// 新文档的页面脚本加载后主动查询静音状态；按发来消息的帧定向回注，
    /// 跨域 iframe 不等主帧扇出也能第一时间静音。
    func replyTabMuteQuery(to frame: WKFrameInfo) {
        guard let webView else { return }
        let flag = isAudioMuted ? "true" : "false"
        webView.evaluateJavaScript(
            "window.__lemonApplyTabMute && window.__lemonApplyTabMute(\(flag))",
            in: frame,
            in: .page
        ) { _ in }
    }

    var isElementFullscreenActive: Bool {
        guard let webView else { return false }
        return webView.fullscreenState != .notInFullscreen
    }

    /// WebKit 元素全屏会把整个 WKWebView 移进自己的全屏窗口。标签切换和
    /// 关闭必须等它完整回到普通层级后再继续，调用 close 后立即换标签仍会竞态。
    func exitElementFullscreenIfNeeded(completion: @escaping () -> Void = {}) {
        guard let view = webView, view.fullscreenState != .notInFullscreen else {
            completion()
            return
        }

        fullscreenExitCompletions.append(completion)
        guard fullscreenExitObserver == nil else { return }
        fullscreenExitWebView = view
        fullscreenExitObserver = view.observe(\.fullscreenState, options: [.new]) { [weak self, weak view] _, _ in
            DispatchQueue.main.async {
                guard let self, let view,
                      self.fullscreenExitWebView === view,
                      view.fullscreenState == .notInFullscreen else { return }
                self.finishFullscreenExit()
            }
        }

        view.closeAllMediaPresentations { [weak self, weak view] in
            DispatchQueue.main.async {
                guard let self, let view,
                      self.fullscreenExitWebView === view else { return }
                if view.fullscreenState == .notInFullscreen {
                    self.finishFullscreenExit()
                }
            }
        }
    }

    private func finishFullscreenExit() {
        fullscreenExitObserver?.invalidate()
        fullscreenExitObserver = nil
        fullscreenExitWebView = nil
        let completions = fullscreenExitCompletions
        fullscreenExitCompletions.removeAll()
        completions.forEach { $0() }
    }

    func zoomIn() {
        pageZoom = min(pageZoom + 0.1, 3)
        webView?.pageZoom = pageZoom
    }

    func zoomOut() {
        pageZoom = max(pageZoom - 0.1, 0.5)
        webView?.pageZoom = pageZoom
    }

    func resetZoom() {
        pageZoom = 1
        webView?.pageZoom = 1
    }

    func find(_ text: String, backwards: Bool = false) {
        findText = text
        guard let webView else { return }
        let config = WKFindConfiguration()
        config.backwards = backwards
        config.wraps = true
        webView.find(text, configuration: config) { _ in }
    }

    /// 关闭查找栏或切换标签时清掉页面高亮；从未查找过的标签直接跳过 IPC。
    func clearFindHighlights() {
        guard let webView, !findText.isEmpty else { return }
        findText = ""
        webView.find("", configuration: WKFindConfiguration()) { _ in }
    }

    /// 填充结果回执。超时未收到任何成功回执即视为失败，由调用方决定重试或提示。
    private var pendingFillToken: String?
    private var pendingFillCompletion: ((Bool) -> Void)?
    private var pendingFillTimeout: DispatchWorkItem?

    /// 保存密码提示的延迟确认：捕获到提交后，等“登录可能成功”的信号
    /// （导航完成且 URL 变化、SPA 路由变化，或验证表单已消失）再弹保存提示。
    /// 同 URL 重载视为登录失败，直接丢弃。
    struct PendingCredentialCapture {
        let scope: String
        let username: String
        let password: String
        let pageURL: URL?
        /// 来自内嵌登录框时记录该框架，登录是否完成要在原框架里判断。
        var frame: WKFrameInfo? = nil
    }
    private var pendingCredentialCapture: PendingCredentialCapture?
    private(set) var navigationRevision = UUID()
    private var navigationPolicyRevision = UUID()
    private var credentialCaptureWorkItem: DispatchWorkItem?
    /// 延迟后检查 SPA 表单是否已消失；经过时间不代表登录成功。
    static var credentialCaptureConfirmDelay: TimeInterval = 6

    /// 当前页面可用于查询凭据的源：页面自身 + 已报告登录表单的同站内嵌框架。
    var credentialScopes: [String] {
        let pageScope = webView?.url.flatMap(CredentialStore.scope(for:))
        return (pageScope.map { [$0] } ?? []) + credentialFrameScopes.filter { $0 != pageScope }
    }

    /// 在凭据所属的框架里执行脚本：主框架同源走主框架，否则只走源完全一致的内嵌框架。
    func evaluateCredentialScript(_ script: String, scope: String, completion: @escaping (Any?) -> Void) {
        guard let webView else { return completion(nil) }
        if CredentialStore.sharesSite(origin: scope, with: webView.url) {
            webView.evaluateJavaScript(script) { result, _ in completion(result) }
        } else if let frame = credentialFrames[scope] {
            webView.evaluateJavaScript(script, in: frame, in: .page) { result in
                if case let .success(value) = result { completion(value) } else { completion(nil) }
            }
        } else {
            completion(nil)
        }
    }

    func fill(_ credential: WebCredential, password: String, automatic: Bool = false, completion: @escaping (Bool) -> Void) {
        guard let webView else {
            completion(false)
            return
        }
        guard CredentialStore.sharesSite(origin: credential.scope, with: webView.url) else {
            fillFrame(credential, password: password, automatic: automatic, webView: webView, completion: completion)
            return
        }
        let token = UUID().uuidString
        pendingFillToken = token
        pendingFillCompletion = completion
        let payload: [String: Any] = [
            "automatic": automatic,
            "origin": credential.scope,
            "token": token,
            "username": credential.username,
            "password": password
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else {
            completeFill(token: token, ok: false)
            return
        }

        let timeout = DispatchWorkItem { [weak self] in
            self?.completeFill(token: token, ok: false)
        }
        pendingFillTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7, execute: timeout)

        webView.evaluateJavaScript(CredentialBridge.fillDispatcherScript(payloadJSON: json)) {
            [weak self] result, _ in
            Task { @MainActor in
                guard let self, self.pendingFillToken == token else { return }
                // 主框架同步直填成功：立即完成，不再等 iframe 回执。
                if let dict = result as? [String: Any], dict["direct"] as? Bool == true {
                    self.completeFill(token: token, ok: true)
                }
            }
        }
    }

    /// 填充内嵌的同站登录框。WKFrameInfo 只是快照，框架可能已经跳到别的源，
    /// 因此脚本在框架内再次核对 location.origin，不一致就不写入任何值。
    private func fillFrame(_ credential: WebCredential, password: String, automatic: Bool,
                           webView: WKWebView, completion: @escaping (Bool) -> Void) {
        guard let frame = credentialFrames[credential.scope],
              CredentialStore.isSameSite(origin: credential.scope, with: webView.url) else {
            completion(false)
            return
        }
        let script = """
            if (location.origin !== expectedOrigin) return false;
            if (typeof window.__lemonPerformFill !== 'function') return false;
            return !!window.__lemonPerformFill(username, password, automatic);
            """
        webView.callAsyncJavaScript(
            script,
            arguments: [
                "expectedOrigin": credential.scope,
                "username": credential.username,
                "password": password,
                "automatic": automatic
            ],
            in: frame,
            in: .page
        ) { result in
            Task { @MainActor in
                if case let .success(value) = result { completion(value as? Bool == true) } else { completion(false) }
            }
        }
    }

    private func rememberCredentialFrame(_ frame: WKFrameInfo, scope: String) {
        credentialFrames[scope] = frame
        if !credentialFrameScopes.contains(scope) { credentialFrameScopes.append(scope) }
    }

    private func resetCredentialFrames() {
        credentialFrames.removeAll()
        if !credentialFrameScopes.isEmpty { credentialFrameScopes.removeAll() }
    }

    private func completeFill(token: String, ok: Bool) {
        guard pendingFillToken == token, let completion = pendingFillCompletion else { return }
        pendingFillToken = nil
        pendingFillCompletion = nil
        pendingFillTimeout?.cancel()
        pendingFillTimeout = nil
        completion(ok)
    }

    func recordCredentialCapture(scope: String, username: String, password: String, pageURL: URL?,
                                 frame: WKFrameInfo? = nil) {
        if let previous = lastOfferedCredential,
           previous.scope == scope,
           previous.username == username,
           previous.password == password {
            return
        }
        pendingCredentialCapture = PendingCredentialCapture(
            scope: scope, username: username, password: password, pageURL: pageURL, frame: frame
        )
        credentialCaptureWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, let view = self.webView else { return }
            let captured = self.pendingCredentialCapture
            let probe = "typeof window.__lemonHasCredentialChallenge === 'function' && !window.__lemonHasCredentialChallenge()"
            let handle: (Any?, Error?) -> Void = { [weak self, weak view] result, error in
                DispatchQueue.main.async {
                    guard let self, let view, self.webView === view,
                          error == nil, result as? Bool == true,
                          let pending = self.pendingCredentialCapture,
                          pending.scope == captured?.scope,
                          pending.username == captured?.username,
                          pending.password == captured?.password else { return }
                    self.flushCredentialCapture()
                }
            }
            // 内嵌登录框的验证码/二次验证仍在原框架里，必须在原框架判断。
            if let frame = captured?.frame {
                view.evaluateJavaScript(probe, in: frame, in: .page) { result in
                    switch result {
                    case let .success(value): handle(value, nil)
                    case let .failure(error): handle(nil, error)
                    }
                }
            } else {
                view.evaluateJavaScript(probe) { result, error in handle(result, error) }
            }
        }
        credentialCaptureWorkItem = workItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.credentialCaptureConfirmDelay,
            execute: workItem
        )
    }

    /// 导航完成：URL 变化说明登录大概率成功并跳转了；同 URL 重载视为失败。
    func handleNavigationFinished(url: URL?) {
        guard let pending = pendingCredentialCapture else { return }
        if let url, let captured = pending.pageURL, url == captured {
            pendingCredentialCapture = nil
            credentialCaptureWorkItem?.cancel()
            credentialCaptureWorkItem = nil
            return
        }
        flushCredentialCapture()
    }

    /// SPA 路由切换只改 URL 不产生导航回调，由 KVO 捕获。
    func handleURLChange(url: URL?) {
        guard let pending = pendingCredentialCapture,
              let captured = pending.pageURL,
              let url, url != captured else { return }
        flushCredentialCapture()
    }

    private func flushCredentialCapture() {
        guard let pending = pendingCredentialCapture else { return }
        pendingCredentialCapture = nil
        credentialCaptureWorkItem?.cancel()
        credentialCaptureWorkItem = nil
        lastOfferedCredential = (pending.scope, pending.username, pending.password)
        windowState?.offerToSaveCredential(
            scope: pending.scope,
            username: pending.username,
            password: pending.password
        )
    }

    func load(_ destination: URL) {
        if nativeLivePlayer != nil {
            stopNativeLivePlayer()
        }
        if !TencentMeetingPlaybackBridge.isLivePage(destination) {
            isReacquiringLiveStream = false
            nativeLivePlayerNotice = nil
        }
        detectedLiveStreamURLs.removeAll()
        hasAttemptedTencentPasswordFill = false
        resetContentBlockingBypass()
        hasStartedNavigation = true
        lastAccessedAt = Date()
        lifecycleState = .active
        isStartPage = false
        webContentDidCrash = false
        let view = ensureWebView()

        applySitePlaybackIdentity(for: destination, to: view)

        if destination.isFileURL {
            let access = LocalFileAccessStore.access(destination)
            localFileAccess = access
            url = access.fileURL
            title = access.fileURL.lastPathComponent
            favicon = NSWorkspace.shared.icon(forFile: access.fileURL.path)
            // 沙盒通常只对“这一个文件”放行，没有父目录权限。此时把目录交给
            // WebKit 会让整次导航被静默丢弃（页面永久空白转圈），所以只有
            // 目录确实可读时才申请目录范围，让同目录样式和图片照常加载。
            let dirURL = access.readAccessURL
            let readAccess = FileManager.default.isReadableFile(atPath: dirURL.path)
                ? dirURL
                : access.fileURL
            if readAccess == access.fileURL {
                localFileNeedsDirectoryAccess = true
                requestDirectoryAccessUpgrade()
            } else {
                localFileNeedsDirectoryAccess = false
            }
            view.loadFileURL(access.fileURL, allowingReadAccessTo: readAccess)
            return
        }

        localFileAccess = nil
        url = destination
        title = BrowserTabTitle.display(documentTitle: nil, url: destination)
        view.load(URLRequest(url: destination))
        guard !isPrivate else { return }
        FaviconService.load(for: destination) { [weak self] image in
            // 异步图标晚到时不允许覆盖已经导航到新地址的标签。
            guard let self, self.url == destination else { return }
            self.favicon = image
        }
    }

    /// 是否已经发起过第一次导航；启动激活用它避免重复加载。
    private var hasStartedNavigation = false
    /// 冷启动打开本地文件时，系统只给文件本身授权，同目录样式和图片读不到。
    /// 标记下来，并在稍后重新请求一次带目录权限的打开。
    private(set) var localFileNeedsDirectoryAccess = false
    private var didRequestDirectoryAccessUpgrade = false

    func ensureWebView() -> WKWebView {
        if let webView { return webView }

        let view = WebKitFactory.makeWebView(isPrivate: isPrivate, dataStore: sessionDataStore)
        configure(view)
        return view
    }

    func activate() {
        lastAccessedAt = Date()
        lifecycleState = .active
        guard !isStartPage, !hasStartedNavigation, let url else { return }
        load(url)
    }

    /// 冷启动时 LaunchServices 只授予单个文件的安全作用域。稍后把同一个文件
    /// 再交给本应用打开一次，系统会连目录一起授权；收到第二次投递后由
    /// adoptDirectoryAccessUpgrade 重载同一个标签，页面就能带样式和图片。
    private func requestDirectoryAccessUpgrade() {
        guard !didRequestDirectoryAccessUpgrade else { return }
        didRequestDirectoryAccessUpgrade = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self, self.localFileNeedsDirectoryAccess, let url = self.url else { return }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            NSWorkspace.shared.open(
                [url],
                withApplicationAt: Bundle.main.bundleURL,
                configuration: configuration
            )
        }
    }

    func canAdoptDirectoryAccessUpgrade(for url: URL) -> Bool {
        guard localFileNeedsDirectoryAccess,
              let current = self.url?.standardizedFileURL else { return false }
        return current == url.standardizedFileURL
    }

    /// 第二次投递只用来升级权限：命中同一个本地文件时重载该标签，不再开新标签。
    func adoptDirectoryAccessUpgrade(for url: URL) {
        localFileNeedsDirectoryAccess = false
        load(url)
    }

    /// 启动阶段先只建 WebView，等它挂到窗口后再由 activate() 发起第一次导航。
    /// WebView 还没有窗口时开始的导航会被丢弃，页面会一直空白转圈。
    func prepareWebViewForStartup() {
        _ = ensureWebView()
    }

    func markWarm() {
        guard lifecycleState != .suspended, lifecycleState != .discarded else { return }
        lifecycleState = .warm
        captureScrollPosition()
    }

    func restoreScroll(_ point: CGPoint) {
        savedScrollPosition = point
    }

    func captureScrollPosition(then completion: (() -> Void)? = nil) {
        guard let currentWebView = webView else {
            completion?()
            return
        }
        currentWebView.evaluateJavaScript("[window.scrollX, window.scrollY]") { [weak self, weak currentWebView] value, _ in
            Task { @MainActor in
                if let self, self.webView === currentWebView,
                   let values = value as? [Double], values.count == 2 {
                    self.savedScrollPosition = CGPoint(x: values[0], y: values[1])
                }
                completion?()
            }
        }
    }

    func applyContentBlocking() {
        guard let webView else { return }
        ContentBlocker.shared.install(on: webView.configuration,
                                      temporarilyDisabled: contentBlockingBypassURL != nil)
    }

    static func isContentBlockerError(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == "WebKitErrorDomain" && error.code == 104
    }

    /// WebKit 在代理决定 `.download` 或 `.cancel`（如附件下载、外链协议跳转）后，
    /// 会以 WebKitErrorDomain 102（Frame load interrupted）结束试探性导航，
    /// 属于策略切换而非页面故障，不应显示加载失败页。
    static func isPolicyInterruptedError(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == "WebKitErrorDomain" && error.code == 102
    }

    /// 按 RFC 6266 识别 `Content-Disposition: attachment`；不误伤 `inline; filename="attachment.pdf"`。
    static func isAttachmentDisposition(_ headerValue: String?) -> Bool {
        guard let headerValue else { return false }
        let dispositionType = headerValue
            .split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return dispositionType == "attachment"
    }

    /// `WKNavigationResponse.canShowMIMEType` 只检查 MIME 类型，不检查 `Content-Disposition`。
    /// 服务端明确指定 `attachment` 时必须转为下载，避免 PDF 等可预览类型显示白屏。
    static func shouldDownload(response: URLResponse, canShowMIMEType: Bool) -> Bool {
        if !canShowMIMEType { return true }
        if let http = response as? HTTPURLResponse,
           isAttachmentDisposition(http.value(forHTTPHeaderField: "Content-Disposition")) {
            return true
        }
        return false
    }

    /// 慢页内容脚本检查仅适用于 HTML/XHTML 文档；内联 PDF、图片和媒体文档无法执行 DOM 检查。
    static func supportsSlowPageInspection(mimeType: String?) -> Bool {
        guard let mime = mimeType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !mime.isEmpty else { return true }
        return mime == "text/html" || mime == "application/xhtml+xml"
    }

    static func sameContentBlockingOrigin(_ first: URL, _ second: URL) -> Bool {
        func port(_ url: URL) -> Int? { url.port ?? (url.scheme == "https" ? 443 : 80) }
        return first.scheme?.lowercased() == second.scheme?.lowercased()
            && first.host?.lowercased() == second.host?.lowercased()
            && port(first) == port(second)
    }

    var canAllowBlockedPage: Bool {
        guard isContentBlocked, let request = failedRequest, let destination = request.url,
              ["http", "https"].contains(destination.scheme?.lowercased() ?? ""),
              destination.host != nil,
              ["GET", "HEAD"].contains(request.httpMethod ?? "GET"),
              request.httpBody == nil, request.httpBodyStream == nil else { return false }
        return webView != nil
    }

    func allowBlockedPage() {
        // Only an explicit click can enter this path. Never replay form bodies,
        // change the global preference, or save an allowlist in profile/session data.
        guard canAllowBlockedPage, let request = failedRequest, let view = webView else { return }
        contentBlockingBypassURL = request.url
        applyContentBlocking()
        isContentBlocked = false
        navigationError = nil
        topResetNavigation = view.load(request)
    }

    private func resetContentBlockingBypass() {
        guard contentBlockingBypassURL != nil else { return }
        contentBlockingBypassURL = nil
        applyContentBlocking()
    }

    private func validateContentBlockingBypass(for destination: URL?) {
        guard let allowed = contentBlockingBypassURL, let destination else { return }
        if !Self.sameContentBlockingOrigin(allowed, destination) { resetContentBlockingBypass() }
    }

    func adoptPopupWebView(configuration: WKWebViewConfiguration) -> WKWebView {
        if let webView { return webView }
        // WebKit can supply the opener's controller here. Isolate mutable rules
        // and message handlers before constructing the child, while preserving
        // the supplied process/data store configuration and all user scripts.
        let controller = WKUserContentController()
        configuration.userContentController.userScripts.forEach { controller.addUserScript($0) }
        configuration.userContentController = controller
        ContentBlocker.shared.install(on: configuration)
        isStartPage = false
        title = BrowserTabTitle.display(documentTitle: nil, url: nil)
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.allowsBackForwardNavigationGestures = false
        view.allowsMagnification = true
        view.allowsLinkPreview = true
        configure(view)
        return view
    }

    private func configure(_ view: WKWebView, registerScriptMessageHandlers: Bool = true) {
        ScriptMessageProxy.owners.setObject(self, forKey: view)
        // 弹窗 WebView 同样允许 Safari“开发”菜单检查（公开 API）。
        view.isInspectable = true
        view.navigationDelegate = self
        view.uiDelegate = self
        ownsScriptMessageHandlers = registerScriptMessageHandlers
        if registerScriptMessageHandlers {
            // UCC 会强持有 handler；直接 add(self) 会让 WebView → UCC → Tab
            // → WebView 成环。经弱引用代理转发即可随 WebView 一起释放。
            let proxy = ScriptMessageProxy(tab: self)
            view.configuration.userContentController.add(proxy, name: "lemonHover")
            view.configuration.userContentController.add(proxy, name: CredentialBridge.handlerName)
            view.configuration.userContentController.add(
                proxy,
                contentWorld: .defaultClient,
                name: "lemonExternalGesture"
            )
            // 媒体桥横跨两个世界：webAudioScript/tabMuteScript 在页面世界上报，
            // DOM 可闻性脚本在隔离世界上报，handler 必须两边都注册。
            view.configuration.userContentController.add(proxy, name: MediaAudibilityBridge.handlerName)
            view.configuration.userContentController.add(proxy, contentWorld: .defaultClient, name: MediaAudibilityBridge.handlerName)
            view.configuration.userContentController.add(
                proxy,
                contentWorld: .page,
                name: TencentMeetingPlaybackBridge.handlerName
            )
        }

        loadingObserver = view.observe(\.isLoading, options: [.initial, .new]) { [weak self] webView, _ in
            DispatchQueue.main.async {
                guard let self, self.webView === webView else { return }
                // Read current engine state: a superseded navigation's cancellation
                // must not stop the indicator for the next navigation.
                self.syncNavigationState()
            }
        }
        titleObserver = view.observe(\.title, options: [.new]) { [weak self] webView, _ in
            DispatchQueue.main.async {
                guard let self, self.webView === webView, self.failedRequest == nil else { return }
                self.title = BrowserTabTitle.display(documentTitle: webView.title, url: webView.url ?? self.url)
            }
        }
        urlObserver = view.observe(\.url, options: [.new]) { [weak self] webView, _ in
            DispatchQueue.main.async {
                // WebContent 进程崩溃时 WebKit 会把 webView.url 清空；崩溃占位的
                // “重新载入”和会话持久化都依赖原 URL，nil 一律不覆盖已有值。
                guard let self, self.webView === webView, self.failedRequest == nil,
                      let newURL = webView.url else { return }
                self.url = newURL
                self.title = BrowserTabTitle.display(documentTitle: webView.title, url: newURL)
                self.handleURLChange(url: newURL)
            }
        }
        webView = view
        windowState?.tabWebViewDidChange(self)
    }

    func tearDown() {
        lifecycleState = .discarded
        stopNativeLivePlayer()
        dismissPageDialog()
        releaseWebView()
    }

    /// Page JavaScript dialogs belong to this tab, not to the application.
    /// Closing the tab must dismiss the dialog first and must never require a
    /// separate click on the page-controlled prompt.
    func dismissPageDialog() {
        pageDialog?.dismiss(response: .cancel)
        pageDialog = nil
    }

    private func releaseWebView() {
        contentBlockingBypassURL = nil
        navigationPolicyRevision = UUID()
        dismissSlowPageNotice()
        if let view = webView {
            view.stopLoading()
            // stopLoading 不会暂停媒体；只靠释放 WKWebView 的话，WebContent
            // 进程异步退出，期间音频会多播好几秒。completion 捕获 view，
            // 保证暂停/退出指令送达后才释放最后一个引用。
            view.closeAllMediaPresentations { _ = view }
            view.pauseAllMediaPlayback { _ = view }
        }
        fullscreenExitObserver?.invalidate()
        fullscreenExitObserver = nil
        fullscreenExitWebView = nil
        fullscreenExitCompletions.removeAll()
        webView?.navigationDelegate = nil
        webView?.uiDelegate = nil
        if let webView { ScriptMessageProxy.owners.removeObject(forKey: webView) }
        // Shared popup controllers retain only a weak router. Keep their handlers
        // alive for remaining child views rather than removing them with opener.
        ownsScriptMessageHandlers = false
        if let token = pendingFillToken {
            completeFill(token: token, ok: false)
        }
        pendingCredentialCapture = nil
        credentialCaptureWorkItem?.cancel()
        credentialCaptureWorkItem = nil
        resetCredentialFrames()
        loadingObserver = nil
        titleObserver = nil
        urlObserver = nil
        webView = nil
        windowState?.tabWebViewDidChange(self)
        localFileAccess = nil
        isLoading = false
        estimatedProgress = 0
        resetMediaAudibility()
        webContentDidCrash = false
        endTencentLiveActivity()
    }

    private func syncNavigationState() {
        canGoBack = webView?.canGoBack ?? false
        canGoForward = webView?.canGoForward ?? false
        isLoading = !loadingWasStopped && !webContentDidCrash && (webView?.isLoading ?? false)
        if failedRequest == nil, let url = webView?.url {
            self.url = url
        }
        if !isStartPage, !webContentDidCrash {
            title = BrowserTabTitle.display(documentTitle: failedRequest == nil ? webView?.title : nil, url: url)
        }
    }
}

extension BrowserTab: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        provisionalNavigation = navigation
        failedRequest = nil
        navigationError = nil
        isContentBlocked = false
        mainFrameMIMEType = nil
        navigationRevision = UUID()
        hasAttemptedTencentPasswordFill = false
        detectedLiveStreamURLs.removeAll()
        resetCredentialFrames()
        dismissSlowPageNotice()
        recoveryRequest = pendingRequest
        slowPageDeadline = Date().addingTimeInterval(120)
        scheduleSlowPageCheck(revision: navigationRevision, delay: Self.slowPageDelay)
        loadingWasStopped = false
        // 任何新导航都说明 WebContent 进程已经恢复，清掉崩溃占位。
        webContentDidCrash = false
        isLoading = true
        estimatedProgress = 0.05
        // The old document may keep playing if this navigation fails or is stopped.
        dismissPageDialog()
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        validateContentBlockingBypass(for: webView.url)
        failedRequest = nil
        pendingRequest = nil
        resetMediaAudibility()
    }

    /// WebContent 进程崩溃或被系统终止时 WKWebView 只剩白屏，不会触发任何
    /// 导航失败回调。标记后由窗口层显示崩溃占位，重新载入由 reload() 完成。
    /// tearDown / 释放阶段的进程退出是正常路径，绝不能误标。
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === self.webView, lifecycleState != .discarded else { return }
        webContentDidCrash = true
        dismissSlowPageNotice()
        isLoading = false
        estimatedProgress = 0
        resetMediaAudibility()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        syncNavigationState()
        handleNavigationFinished(url: webView.url)
        if let url = webView.url {
            windowState?.history.record(title: title, url: url)
            if url.isFileURL {
                favicon = NSWorkspace.shared.icon(forFile: url.path)
            } else if !isPrivate {
                FaviconService.load(for: url) { [weak self] image in
                    guard let self, self.url == url, let image else { return }
                    self.favicon = image
                }
                FaviconService.loadFromPage(url, webView: webView) { [weak self] image in
                    guard let self, self.url == url, let image else { return }
                    self.favicon = image
                }
            }
        }
        windowState?.tabDidFinishNavigation(self)
        if let reset = topResetNavigation, reset === navigation {
            topResetNavigation = nil
            savedScrollPosition = nil
            webView.evaluateJavaScript("""
                (() => {
                    window.scrollTo({top: 0, left: 0, behavior: 'instant'});
                    for (const element of document.querySelectorAll('*')) {
                        if (element.scrollTop !== 0) {
                            element.scrollTo({top: 0, left: element.scrollLeft, behavior: 'instant'});
                        }
                    }
                })()
                """)
        } else if let savedScrollPosition {
            self.savedScrollPosition = nil
            webView.evaluateJavaScript(
                "window.scrollTo(\(savedScrollPosition.x), \(savedScrollPosition.y))"
            )
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if Self.isPolicyInterruptedError(error) {
            if navigation === provisionalNavigation {
                dismissSlowPageNotice()
                pendingRequest = nil
                recoveryRequest = nil
            }
        } else if navigation === provisionalNavigation, (error as NSError).code != NSURLErrorCancelled {
            dismissSlowPageNotice()
            navigationError = error.localizedDescription
            isContentBlocked = Self.isContentBlockerError(error)
            if isContentBlocked { failedRequest = pendingRequest }
        }
        syncNavigationState()
    }

    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        validateContentBlockingBypass(for: webView.url)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if Self.isPolicyInterruptedError(error) {
            if navigation === provisionalNavigation {
                dismissSlowPageNotice()
                pendingRequest = nil
                recoveryRequest = nil
            }
        } else if navigation === provisionalNavigation, (error as NSError).code != NSURLErrorCancelled {
            dismissSlowPageNotice()
            failedRequest = pendingRequest
            navigationError = error.localizedDescription
            isContentBlocked = Self.isContentBlockerError(error)
            if let destination = failedRequest?.url { url = destination }
        }
        syncNavigationState()
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        if let url = navigationAction.request.url,
           let scheme = ExternalApplicationPolicy.externalScheme(for: url) {
            openExternalApplicationIfAllowed(
                url,
                scheme: scheme,
                navigationAction: navigationAction,
                webView: webView
            )
            return .cancel
        }
        if navigationAction.modifierFlags.contains(.command),
           let url = navigationAction.request.url,
           url.scheme != "about" {
            // ⌘点击链接与 Safari/Chrome 一致：新标签后台打开，不切换当前页面。
            windowState?.openInNewTab(url, select: false)
            return .cancel
        }
        if navigationAction.shouldPerformDownload { return .download }
        if navigationAction.targetFrame?.isMainFrame == true,
           let destination = navigationAction.request.url {
            validateContentBlockingBypass(for: destination)
            let policyRevision = UUID()
            navigationPolicyRevision = policyRevision
            pendingRequest = navigationAction.request
            await MicrosoftLoginResourcePolicy.installIfNeeded(for: destination, on: webView)
            guard self.webView === webView, navigationPolicyRevision == policyRevision else { return .cancel }
            applySitePlaybackIdentity(for: destination, to: webView)
        }
        return .allow
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        if navigationResponse.isForMainFrame {
            validateContentBlockingBypass(for: navigationResponse.response.url)
        }
        if Self.shouldDownload(
            response: navigationResponse.response,
            canShowMIMEType: navigationResponse.canShowMIMEType
        ) {
            if navigationResponse.isForMainFrame {
                dismissSlowPageNotice()
            }
            return .download
        }
        if navigationResponse.isForMainFrame {
            mainFrameMIMEType = navigationResponse.response.mimeType
            if !Self.supportsSlowPageInspection(mimeType: mainFrameMIMEType) {
                dismissSlowPageNotice()
            }
        }
        return .allow
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        dismissSlowPageNotice()
        windowState?.registerDownload(download, from: self)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        dismissSlowPageNotice()
        windowState?.registerDownload(download, from: self)
    }
}

extension BrowserTab: WKUIDelegate {
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url,
           let scheme = ExternalApplicationPolicy.externalScheme(for: url) {
            openExternalApplicationIfAllowed(
                url,
                scheme: scheme,
                navigationAction: navigationAction,
                webView: webView
            )
            return nil
        }

        if ExternalApplicationPolicy.allowsUserInitiatedPopup(
            navigationType: navigationAction.navigationType,
            gestureDate: lastTrustedUserGestureAt
        ) {
            // 一次真实操作只放行一个新标签，防止页面在有效期内连续弹窗。
            lastTrustedUserGestureAt = nil
            return windowState?.openPopup(with: configuration)
        }

        let host = webView.url?.host ?? navigationAction.request.url?.host ?? ""
        let store = windowState?.permissions ?? SitePermissionStore.shared
        let choice = store.choice(for: host, kind: .popups)
        if choice == .ask, !host.isEmpty {
            let revision = navigationRevision
            Task { @MainActor [weak self] in
                guard let self, self.navigationRevision == revision else { return }
                let response = await self.presentPageDialog(
                    message: "允许 \(host) 打开弹出式窗口？允许后请再次点击网页中的链接。可在网站权限中撤销。",
                    confirm: true)
                guard self.navigationRevision == revision, response == .alertFirstButtonReturn else { return }
                store.set(.allow, for: host, kind: .popups)
            }
            // WKUIDelegate requires a synchronous return. Do not create an
            // unapproved window or run a nested application-modal event loop.
            return nil
        }
        if choice != .allow {
            return nil
        }
        return windowState?.openPopup(with: configuration)
    }

    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping (WKPermissionDecision) -> Void
    ) {
        let host = origin.host
        let store = windowState?.permissions ?? SitePermissionStore.shared
        let choice: SitePermissionChoice
        switch type {
        case .camera:
            choice = store.choice(for: host, kind: .camera)
        case .microphone:
            choice = store.choice(for: host, kind: .microphone)
        case .cameraAndMicrophone:
            let camera = store.choice(for: host, kind: .camera)
            let microphone = store.choice(for: host, kind: .microphone)
            if camera == .block || microphone == .block {
                choice = .block
            } else if camera == .allow && microphone == .allow {
                choice = .allow
            } else {
                choice = .ask
            }
        @unknown default:
            choice = .ask
        }
        decisionHandler(choice.webKitDecision)
    }

    func webView(
        _ webView: WKWebView,
        runOpenPanelWith parameters: WKOpenPanelParameters,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping ([URL]?) -> Void
    ) {
        // WebKit 不会自己弹 NSOpenPanel，委托不实现时相当于直接取消。
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.canChooseFiles = true
        guard let window = webView.window ?? NSApp.mainWindow else {
            completionHandler(nil)
            return
        }
        panel.beginSheetModal(for: window) { response in
            completionHandler(response == .OK ? panel.urls : nil)
        }
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async {
        _ = await presentPageDialog(message: message, confirm: false)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async -> Bool {
        await presentPageDialog(message: message, confirm: true) == .alertFirstButtonReturn
    }

    private func presentPageDialog(message: String, confirm: Bool) async -> NSApplication.ModalResponse {
        // WebKit serializes JavaScript dialogs for a page. Still resolve any
        // stale presenter defensively so no continuation survives navigation
        // teardown or a WebContent process replacement.
        dismissPageDialog()
        guard let view = webView, !view.isHidden, let parentWindow = view.window else { return .cancel }
        return await withCheckedContinuation { continuation in
            let presenter = PageDialogPresenter(
                title: title,
                message: message,
                confirm: confirm,
                parentWindow: parentWindow,
                onCloseTab: { [weak self] in
                    guard let self else { return }
                    self.windowState?.closeTab(self.id)
                }
            ) { [weak self] response in
                self?.pageDialog = nil
                continuation.resume(returning: response)
            }
            pageDialog = presenter
            presenter.show()
        }
    }

    func webViewDidClose(_ webView: WKWebView) {
        windowState?.closeTab(id)
    }
}

/// NSAlert.runModal() creates an application-modal event loop: Cmd-W and tab
/// controls reach the alert before the browser. Chromium instead scopes page
/// dialogs to their tab. This presenter keeps NSAlert's native appearance but
/// displays its window as a non-modal child of the browser window.
@MainActor
private final class PageDialogPresenter: NSObject {
    private let panel: PageDialogPanel
    private weak var parentWindow: NSWindow?
    private var completion: ((NSApplication.ModalResponse) -> Void)?

    init(
        title: String,
        message: String,
        confirm: Bool,
        parentWindow: NSWindow,
        onCloseTab: @escaping () -> Void,
        completion: @escaping (NSApplication.ModalResponse) -> Void
    ) {
        self.panel = PageDialogPanel(onCloseTab: onCloseTab)
        self.parentWindow = parentWindow
        self.completion = completion
        super.init()
        configureContent(title: title, message: message, confirm: confirm)
    }

    func show() {
        guard let parentWindow else {
            resolve(.cancel)
            return
        }
        parentWindow.addChildWindow(panel, ordered: .above)
        let parentFrame = parentWindow.frame
        let dialogSize = panel.frame.size
        panel.setFrameOrigin(NSPoint(
            x: parentFrame.midX - dialogSize.width / 2,
            y: parentFrame.midY - dialogSize.height / 2
        ))
        panel.makeKeyAndOrderFront(nil)
    }

    func dismiss(response: NSApplication.ModalResponse) {
        resolve(response)
    }

    @objc private func accept() {
        resolve(.alertFirstButtonReturn)
    }

    @objc private func cancel() {
        resolve(.cancel)
    }

    private func resolve(_ response: NSApplication.ModalResponse) {
        guard let completion else { return }
        self.completion = nil
        parentWindow?.removeChildWindow(panel)
        panel.orderOut(nil)
        completion(response)
    }

    private func configureContent(title: String, message: String, confirm: Bool) {
        let effect = NSVisualEffectView(frame: panel.contentView!.bounds)
        effect.autoresizingMask = [.width, .height]
        effect.material = .popover
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 16
        effect.layer?.masksToBounds = true

        let icon = NSImageView(image: NSApp.applicationIconImage)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 48),
            icon.heightAnchor.constraint(equalToConstant: 48)
        ])

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        titleLabel.alignment = .center
        titleLabel.maximumNumberOfLines = 1
        titleLabel.lineBreakMode = .byTruncatingTail

        let messageLabel = NSTextField(wrappingLabelWithString: message)
        messageLabel.font = .systemFont(ofSize: 13)
        messageLabel.alignment = .center
        messageLabel.maximumNumberOfLines = 4

        let acceptButton = NSButton(title: "好", target: self, action: #selector(accept))
        acceptButton.keyEquivalent = "\r"
        acceptButton.bezelStyle = .rounded

        let buttons: NSStackView
        if confirm {
            let cancelButton = NSButton(title: "取消", target: self, action: #selector(cancel))
            cancelButton.keyEquivalent = "\u{1b}"
            cancelButton.bezelStyle = .rounded
            buttons = NSStackView(views: [cancelButton, acceptButton])
        } else {
            buttons = NSStackView(views: [acceptButton])
        }
        buttons.orientation = .horizontal
        buttons.distribution = .fillEqually
        buttons.spacing = 10

        let stack = NSStackView(views: [icon, titleLabel, messageLabel, buttons])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 12
        stack.setCustomSpacing(8, after: titleLabel)
        stack.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(stack)
        panel.contentView = effect

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 28),
            stack.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -28),
            stack.centerYAnchor.constraint(equalTo: effect.centerYAnchor),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor),
            buttons.heightAnchor.constraint(equalToConstant: 32)
        ])
    }
}

@MainActor
private final class PageDialogPanel: NSPanel {
    private let onCloseTab: () -> Void

    init(onCloseTab: @escaping () -> Void) {
        self.onCloseTab = onCloseTab
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 250),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .floating
        collectionBehavior = [.transient, .fullScreenAuxiliary]
        preventsApplicationTerminationWhenModal = false
    }

    override var canBecomeKey: Bool { true }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers?.lowercased() == "w" {
            onCloseTab()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// WKUserContentController 会强持有 handler；这个代理只弱引用标签，
/// 避免 WebView → configuration → UCC → BrowserTab → WebView 的保留环，
/// 也避免弹窗标签继承的 configuration 把父标签一直留在内存里。
private final class ScriptMessageProxy: NSObject, WKScriptMessageHandler {
    static let owners = NSMapTable<WKWebView, BrowserTab>(keyOptions: .weakMemory, valueOptions: .weakMemory)
    weak var tab: BrowserTab?

    init(tab: BrowserTab) {
        self.tab = tab
        super.init()
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let source = message.webView, let owner = Self.owners.object(forKey: source),
              owner.webView === source else { return }
        owner.receiveScriptMessage(message)
    }
}

extension BrowserTab {
    func receiveScriptMessage(_ message: WKScriptMessage) {
        if message.name == "lemonExternalGesture" {
            lastTrustedUserGestureAt = Date()
            return
        }
        if message.name == "lemonHover" {
            hoveredLink = message.body as? String ?? ""
            return
        }
        if message.name == MediaAudibilityBridge.handlerName {
            guard let body = message.body as? [String: Any] else { return }
            if body["type"] as? String == "queryTabMute" {
                replyTabMuteQuery(to: message.frameInfo)
                return
            }
            guard let audible = body["audible"] as? Bool else { return }
            let source = body["source"] as? String ?? "dom"
            let documentID = body["documentID"] as? String ?? "main"
            let key = "\(documentID):\(source)"
            mediaAudibilityDidChange(source: source, audible: audible, documentID: documentID)
            if audible {
                mediaFrames[key] = (message.frameInfo, source == "webaudio" ? .page : .defaultClient)
                if mediaFrameTimer == nil {
                    mediaFrameTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                        Task { @MainActor [weak self] in self?.validateMediaFrames() }
                    }
                }
            } else { mediaFrames.removeValue(forKey: key) }
            return
        }
        if message.name == TencentMeetingPlaybackBridge.handlerName {
            guard TencentMeetingPlaybackBridge.isLivePage(webView?.url ?? url),
                  let body = message.body as? [String: Any] else { return }
            handleTencentMeetingMessage(body)
            return
        }
        guard message.name == CredentialBridge.handlerName,
              let body = message.body as? [String: Any],
              let type = body["type"] as? String,
              let origin = body["origin"] as? String else { return }
        // 腾讯会议直播页的房间密码由 TencentMeetingPlaybackBridge 静默按直播间管理，
        // 不进入通用密码保存/弹窗流程。
        if message.frameInfo.isMainFrame,
           TencentMeetingPlaybackBridge.isLivePage(webView?.url ?? url) {
            return
        }
        // The body's origin is page-controlled. Verify WebKit's frame identity.
        let frameOrigin = message.frameInfo.securityOrigin
        var frameComponents = URLComponents()
        frameComponents.scheme = frameOrigin.protocol
        frameComponents.host = frameOrigin.host
        frameComponents.port = frameOrigin.port == 0 ? nil : frameOrigin.port
        guard let trustedOrigin = frameComponents.string.flatMap(CredentialStore.normalizedScope),
              CredentialStore.normalizedScope(origin) == trustedOrigin else { return }

        if !CredentialStore.sharesSite(origin: trustedOrigin, with: webView?.url) {
            // 同站内嵌登录框：凭据按框架自己的源保存和填充，不与页面源混用。
            guard !message.frameInfo.isMainFrame,
                  CredentialStore.isSameSite(origin: trustedOrigin, with: webView?.url) else { return }
            switch type {
            case "formReady":
                rememberCredentialFrame(message.frameInfo, scope: trustedOrigin)
                windowState?.tryAutomaticCredentialFill(self)
            case "submit":
                guard !isPrivate,
                      let username = body["username"] as? String,
                      let password = body["password"] as? String,
                      !password.isEmpty else { return }
                rememberCredentialFrame(message.frameInfo, scope: trustedOrigin)
                recordCredentialCapture(
                    scope: trustedOrigin,
                    username: username,
                    password: password,
                    pageURL: webView?.url,
                    frame: message.frameInfo
                )
            default:
                break
            }
            return
        }

        if type == "formReady" {
            // The JS notification carries no credentials. Native readiness probe
            // still verifies visible, empty, same-origin form controls.
            windowState?.tryAutomaticCredentialFill(self)
            return
        }
        // 跨域 iframe 的填充回执：只认与当前页同站、且令牌匹配的框架。
        if type == "fillResult" {
            if let token = body["token"] as? String, body["ok"] as? Bool == true {
                completeFill(token: token, ok: true)
            }
            return
        }

        guard type == "submit", !isPrivate,
              let username = body["username"] as? String,
              let password = body["password"] as? String,
              !password.isEmpty,
              let pageScope = webView?.url.flatMap(CredentialStore.scope(for:))
                    ?? CredentialStore.normalizedScope(origin) else { return }
        recordCredentialCapture(
            scope: pageScope,
            username: username,
            password: password,
            pageURL: webView?.url
        )
    }
}

extension BrowserTab {
    /// 帧销毁不保证发送 pagehide；在原帧中验证文档身份，清理悬挂状态。
    private func validateMediaFrames() {
        guard !mediaFrames.isEmpty else {
            mediaFrameTimer?.invalidate()
            mediaFrameTimer = nil
            return
        }
        for (key, entry) in mediaFrames {
            webView?.evaluateJavaScript("window.__lemonAudibilityDocumentID || ''", in: entry.0, in: entry.1) { [weak self] result in
                guard let self, self.mediaFrames[key] != nil else { return }
                let id = key.components(separatedBy: ":").first ?? ""
                if case .success(let value) = result, value as? String == id { return }
                self.mediaFrames.removeValue(forKey: key)
                self.audibleMediaSources.remove(key)
                self.mediaState = self.audibleMediaSources.isEmpty ? .none : .playing
            }
        }
    }
}

private extension BrowserTab {
    func applySitePlaybackIdentity(for destination: URL, to webView: WKWebView) {
        let isTencentLive = TencentMeetingPlaybackBridge.isLivePage(destination)
        webView.customUserAgent = isTencentLive
            ? TencentMeetingPlaybackBridge.chromeCompatibleUserAgent
            : nil
        if !isTencentLive {
            tencentLivePlaybackMode = ""
            endTencentLiveActivity()
        }
    }

    func beginTencentLiveActivity() {
        guard tencentLiveActivity == nil else { return }
        // 仅在缓冲/卡顿恢复阶段防止 App Nap 冻结定时重试；不使用 latencyCritical，
        // 避免无谓拉高 CPU 调度频率和电池消耗。
        tencentLiveActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep],
            reason: "腾讯会议直播缓冲恢复"
        )
    }

    func endTencentLiveActivity() {
        guard let activity = tencentLiveActivity else { return }
        ProcessInfo.processInfo.endActivity(activity)
        tencentLiveActivity = nil
    }

    func handleTencentMeetingMessage(_ body: [String: Any]) {
        let messageType = body["type"] as? String ?? "mediaPhase"
        let currentURL = webView?.url ?? url
        switch messageType {
        case "streamURL":
            guard let raw = body["url"] as? String,
                  let streamURL = TencentMeetingPlaybackBridge.validatedHLSStreamURL(raw) else { return }
            let priority = body["priority"] as? String ?? "explicit"
            if !detectedLiveStreamURLs.contains(streamURL) {
                if priority == "explicit" {
                    detectedLiveStreamURLs.insert(streamURL, at: 0)
                } else {
                    detectedLiveStreamURLs.append(streamURL)
                }
                tencentMeetingPlaybackLog.notice("Detected playable live stream (priority=\(priority, privacy: .public), total=\(self.detectedLiveStreamURLs.count))")
            }
            if let roomKey = TencentMeetingPlaybackBridge.liveRoomKey(for: currentURL) {
                commitPendingTencentRoomPasswordIfMatching(roomKey: roomKey)
            }
            if isReacquiringLiveStream && !isNativeLivePlayerActive {
                let audioOnly = reacquireAudioOnlyPreference
                isReacquiringLiveStream = false
                enterNativeLivePlayer(audioOnly: audioOnly)
            }

        case "passwordPromptVisible":
            guard !hasAttemptedTencentPasswordFill,
                  let view = webView,
                  let roomKey = TencentMeetingPlaybackBridge.liveRoomKey(for: currentURL),
                  let savedPassword = savedTencentLivePassword(forRoomKey: roomKey) else { return }
            hasAttemptedTencentPasswordFill = true
            let revision = navigationRevision
            let script = """
                return typeof window.__lemonFillTencentLivePassword === 'function'
                    ? !!window.__lemonFillTencentLivePassword(password)
                    : false;
                """
            view.callAsyncJavaScript(
                script,
                arguments: ["password": savedPassword],
                in: nil,
                in: .page
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.navigationRevision == revision else { return }
                    tencentMeetingPlaybackLog.notice("Auto-filled remembered live room password")
                }
            }

        case "passwordSubmitted":
            guard let password = body["password"] as? String,
                  !password.isEmpty,
                  let roomKey = TencentMeetingPlaybackBridge.liveRoomKey(for: currentURL) else { return }
            pendingTencentRoomPassword = (roomKey, password)

        case "passwordConfirmed":
            guard let roomKey = TencentMeetingPlaybackBridge.liveRoomKey(for: currentURL) else { return }
            if let password = body["password"] as? String, !password.isEmpty {
                saveTencentLivePassword(password, forRoomKey: roomKey)
                pendingTencentRoomPassword = nil
            } else {
                commitPendingTencentRoomPasswordIfMatching(roomKey: roomKey)
            }

        case "passwordRejected":
            pendingTencentRoomPassword = nil
            if let roomKey = TencentMeetingPlaybackBridge.liveRoomKey(for: currentURL) {
                removeSavedTencentLivePassword(forRoomKey: roomKey)
            }
            if isReacquiringLiveStream {
                isReacquiringLiveStream = false
            }

        case "passwordAutoFilled":
            break

        default:
            guard let phase = body["phase"] as? String else { return }
            if let mode = body["mode"] as? String,
               !mode.isEmpty,
               mode != tencentLivePlaybackMode {
                tencentLivePlaybackMode = mode
                tencentMeetingPlaybackLog.info("Playback mode: \(mode, privacy: .public)")
            }
            if phase == "playing",
               let roomKey = TencentMeetingPlaybackBridge.liveRoomKey(for: currentURL) {
                commitPendingTencentRoomPasswordIfMatching(roomKey: roomKey)
            }
            if TencentMeetingPlaybackBridge.keepsProcessActive(phase: phase) {
                beginTencentLiveActivity()
            } else {
                endTencentLiveActivity()
            }
        }
    }

    func savedTencentLivePassword(forRoomKey roomKey: String) -> String? {
        if isPrivate || windowState?.isDemo == true {
            return privateTencentRoomPasswords[roomKey]
        }
        return livePasswordStore.password(forRoomKey: roomKey)
    }

    func saveTencentLivePassword(_ password: String, forRoomKey roomKey: String) {
        if isPrivate || windowState?.isDemo == true {
            privateTencentRoomPasswords[roomKey] = password
            objectWillChange.send()
            return
        }
        livePasswordStore.save(password: password, forRoomKey: roomKey)
        objectWillChange.send()
    }

    func removeSavedTencentLivePassword(forRoomKey roomKey: String) {
        privateTencentRoomPasswords.removeValue(forKey: roomKey)
        if !isPrivate && windowState?.isDemo != true {
            livePasswordStore.remove(forRoomKey: roomKey)
        }
        objectWillChange.send()
    }

    func commitPendingTencentRoomPasswordIfMatching(roomKey: String) {
        guard let pending = pendingTencentRoomPassword,
              pending.roomKey == roomKey else { return }
        pendingTencentRoomPassword = nil
        saveTencentLivePassword(pending.password, forRoomKey: roomKey)
    }

    func suspendWebViewForNativePlayer() {
        guard webView != nil else { return }
        let keptStreams = detectedLiveStreamURLs
        let keptPlayer = nativeLivePlayer
        releaseWebView()
        detectedLiveStreamURLs = keptStreams
        nativeLivePlayer = keptPlayer
        keptPlayer?.webPageSuspended = true
        if let keptPlayer {
            let audible = keptPlayer.state == .playing && !isAudioMuted
            mediaAudibilityDidChange(source: "native", audible: audible, documentID: "native")
        }
        windowState?.tabWebViewDidChange(self)
    }

    func stopNativeLivePlayer() {
        guard let player = nativeLivePlayer else { return }
        player.stop()
        nativeLivePlayer = nil
        mediaAudibilityDidChange(source: "native", audible: false, documentID: "native")
        windowState?.tabWebViewDidChange(self)
    }
}

extension BrowserTab {
    func forgetSavedTencentLivePassword() {
        guard let roomKey = TencentMeetingPlaybackBridge.liveRoomKey(for: url) else { return }
        removeSavedTencentLivePassword(forRoomKey: roomKey)
    }

    func enterNativeLivePlayer(audioOnly: Bool = false) {
        guard !isNativeLivePlayerActive,
              !detectedLiveStreamURLs.isEmpty else { return }
        nativeLivePlayerNotice = nil
        let streams = detectedLiveStreamURLs
        let liveTitle = title
        let userAgent = webView?.customUserAgent ?? TencentMeetingPlaybackBridge.chromeCompatibleUserAgent
        let referer = url?.absoluteString ?? "https://meeting.tencent.com/"
        let headers = [
            "Referer": referer,
            "Origin": "https://meeting.tencent.com",
            "User-Agent": userAgent
        ]
        let cookieStore = webView?.configuration.websiteDataStore.httpCookieStore

        // 先暂停网页媒体，避免原生播放器握手期间出现双音轨重叠。
        webView?.pauseAllMediaPlayback {}
        endTencentLiveActivity()

        let controller = NativeLivePlayerController()
        nativeLivePlayer = controller
        windowState?.tabWebViewDidChange(self)

        let launch: ([HTTPCookie]) -> Void = { [weak self, weak controller] cookies in
            guard let self, let controller, self.nativeLivePlayer === controller else { return }
            controller.start(
                streamURLs: streams,
                headers: headers,
                cookies: cookies,
                title: liveTitle,
                muted: self.isAudioMuted,
                audioOnly: audioOnly,
                onReady: { [weak self, weak controller] in
                    guard let self, let controller, self.nativeLivePlayer === controller else { return }
                    self.suspendWebViewForNativePlayer()
                },
                onFailedBeforeReady: { [weak self, weak controller] reason in
                    guard let self, let controller, self.nativeLivePlayer === controller else { return }
                    self.stopNativeLivePlayer()
                    self.nativeLivePlayerNotice = "未能切入原生低功耗播放器（\(reason)），已保留原网页。"
                },
                onAudibilityChanged: { [weak self, weak controller] audible in
                    guard let self, let controller, self.nativeLivePlayer === controller else { return }
                    self.mediaAudibilityDidChange(source: "native", audible: audible, documentID: "native")
                }
            )
        }

        if let cookieStore {
            cookieStore.getAllCookies { cookies in
                DispatchQueue.main.async {
                    launch(cookies)
                }
            }
        } else {
            launch([])
        }
    }

    func exitNativeLivePlayer(reacquireAndReturn: Bool = false) {
        let wasAudioOnly = nativeLivePlayer?.isAudioOnly ?? false
        stopNativeLivePlayer()
        nativeLivePlayerNotice = nil
        isReacquiringLiveStream = reacquireAndReturn
        reacquireAudioOnlyPreference = wasAudioOnly
        if let currentURL = url {
            if webView == nil {
                load(currentURL)
            } else if reacquireAndReturn {
                reload()
            }
        }
    }
}

private extension BrowserTab {
    func openExternalApplicationIfAllowed(
        _ url: URL,
        scheme: String,
        navigationAction: WKNavigationAction,
        webView: WKWebView
    ) {
        let wasExplicitLink = navigationAction.navigationType == .linkActivated
        let hasRecentGesture = ExternalApplicationPolicy.isRecentGesture(at: lastTrustedUserGestureAt)
        guard wasExplicitLink || hasRecentGesture else { return }

        // 一些页面会按顺序试探同一协议的多个 URL，防止短时间内
        // 重复打开客户端。
        if let previous = lastExternalApplicationOpen,
           previous.scheme == scheme,
           Date().timeIntervalSince(previous.date) < 1.5 {
            return
        }

        let sourceHost = navigationAction.sourceFrame.request.url?.host
            ?? webView.url?.host
            ?? self.url?.host
            ?? "当前网站"
        let store = windowState?.permissions ?? SitePermissionStore.shared
        let choice = store.externalApplicationChoice(for: sourceHost, scheme: scheme)

        guard let applicationURL = NSWorkspace.shared.urlForApplication(toOpen: url) else {
            Task { @MainActor [weak self] in
                _ = await self?.presentPageDialog(message: "Mac 上没有找到可以处理 \(scheme) 链接的应用。", confirm: false)
            }
            return
        }
        let applicationName = applicationDisplayName(at: applicationURL)

        if choice == .ask {
            let revision = navigationRevision
            Task { @MainActor [weak self, weak webView] in
                guard let self, self.navigationRevision == revision else { return }
                let response = await self.presentPageDialog(
                    message: "\(sourceHost) 请求打开“\(applicationName)”。是否允许本次打开？", confirm: true)
                guard response == .alertFirstButtonReturn, self.navigationRevision == revision,
                      self.webView === webView else { return }
                self.lastExternalApplicationOpen = (scheme, Date())
                NSWorkspace.shared.open(url)
            }
            return
        }
        guard choice == .allow else { return }

        lastExternalApplicationOpen = (scheme, Date())
        NSWorkspace.shared.open(url)
    }

    func applicationDisplayName(at applicationURL: URL) -> String {
        let bundleName = Bundle(url: applicationURL)?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
        let fallbackName = Bundle(url: applicationURL)?.object(forInfoDictionaryKey: "CFBundleName") as? String
        return bundleName ?? fallbackName ?? applicationURL.deletingPathExtension().lastPathComponent
    }
}
