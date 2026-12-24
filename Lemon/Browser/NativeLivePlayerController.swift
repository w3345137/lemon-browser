import AVFoundation
import Combine
import Foundation
import LocalAuthentication
import Security

/// 按直播间标识（如 `meeting.tencent.com/live/13947538141511876465`）加密保存
/// 用户已手动输入并通过校验的会议直播密码。与通用网站账号密码库隔离，
/// 既不会污染“设置 -> 密码”列表，也能在刷新页面或重新取流时自动回填。
@MainActor
final class TencentLivePasswordStore: ObservableObject {
    static let shared = TencentLivePasswordStore()
    static let service = "com.lemon.browser.tencent-live-password.v1"

    let inMemory: Bool
    private var memoryCache: [String: String] = [:]

    init(inMemory: Bool = false) {
        self.inMemory = inMemory
    }

    func password(forRoomKey roomKey: String) -> String? {
        let normalized = roomKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return nil }
        if let cached = memoryCache[normalized] {
            return cached
        }
        if inMemory {
            return nil
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: normalized,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              let password = String(data: data, encoding: .utf8),
              !password.isEmpty else {
            return nil
        }
        memoryCache[normalized] = password
        return password
    }

    func hasSavedPassword(forRoomKey roomKey: String) -> Bool {
        password(forRoomKey: roomKey) != nil
    }

    func save(password: String, forRoomKey roomKey: String) {
        let normalized = roomKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty, !password.isEmpty else { return }
        memoryCache[normalized] = password
        if inMemory {
            objectWillChange.send()
            return
        }
        let data = Data(password.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: normalized
        ]
        let updates: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrLabel as String: "Lemon · 腾讯会议直播密码"
        ]
        let status = SecItemUpdate(query as CFDictionary, updates as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            updates.forEach { item[$0.key] = $0.value }
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            _ = SecItemAdd(item as CFDictionary, nil)
        }
        objectWillChange.send()
    }

    func remove(forRoomKey roomKey: String) {
        let normalized = roomKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return }
        memoryCache.removeValue(forKey: normalized)
        if inMemory {
            objectWillChange.send()
            return
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: normalized
        ]
        _ = SecItemDelete(query as CFDictionary)
        objectWillChange.send()
    }
}

/// 原生 HLS 低功耗播放器控制器（AVFoundation + VideoToolbox 硬解）。
/// 接管直播 `.m3u8` 后允许标签页释放 WKWebView（终止 WebContent 进程），
/// 同时支持纯音频模式（直接停用视频轨道解码）、无刷新重连与静音同步。
@MainActor
final class NativeLivePlayerController: ObservableObject {
    enum State: Equatable {
        case idle
        case connecting
        case playing
        case paused
        case buffering
        case failed(String)
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var isAudioOnly: Bool = false
    @Published private(set) var isMuted: Bool = false
    @Published private(set) var streamURL: URL?
    @Published private(set) var liveTitle: String = ""
    @Published var webPageSuspended: Bool = false

    let player: AVPlayer

    private var candidateURLs: [URL] = []
    private var currentCandidateIndex: Int = 0
    private var requestHeaders: [String: String] = [:]
    private var requestCookies: [HTTPCookie] = []
    private var didReachReady = false
    private var onReadyHandler: (() -> Void)?
    private var onFailedBeforeReadyHandler: ((String) -> Void)?
    private var onAudibilityChanged: ((Bool) -> Void)?

    private var itemStatusObserver: NSKeyValueObservation?
    private var itemTracksObserver: NSKeyValueObservation?
    private var timeControlObserver: NSKeyValueObservation?
    private var failedToEndObserver: NSObjectProtocol?
    private var stalledObserver: NSObjectProtocol?
    private var accessLogObserver: NSObjectProtocol?

    init(player: AVPlayer = AVPlayer()) {
        self.player = player
        self.player.automaticallyWaitsToMinimizeStalling = true
        self.player.actionAtItemEnd = .none
    }

    deinit {
        itemStatusObserver?.invalidate()
        itemTracksObserver?.invalidate()
        timeControlObserver?.invalidate()
        if let failedToEndObserver { NotificationCenter.default.removeObserver(failedToEndObserver) }
        if let stalledObserver { NotificationCenter.default.removeObserver(stalledObserver) }
        if let accessLogObserver { NotificationCenter.default.removeObserver(accessLogObserver) }
    }

    var isPlaying: Bool {
        state == .playing || state == .buffering
    }

    var statusSummary: String {
        switch state {
        case .idle:
            return "未连接"
        case .connecting:
            return "正在连接原生低功耗播放器…"
        case .buffering:
            return "正在缓冲…"
        case .paused:
            return "已暂停"
        case .playing:
            if isAudioOnly {
                return webPageSuspended ? "纯音频省电中 · 已停用视频解码与网页进程" : "纯音频省电中"
            }
            return webPageSuspended ? "硬件解码省电中 · 网页进程已释放" : "硬件解码播放中"
        case .failed(let message):
            return message
        }
    }

    func start(
        streamURLs: [URL],
        headers: [String: String],
        cookies: [HTTPCookie],
        title: String,
        muted: Bool,
        audioOnly: Bool,
        onReady: @escaping () -> Void,
        onFailedBeforeReady: @escaping (String) -> Void,
        onAudibilityChanged: @escaping (Bool) -> Void
    ) {
        guard !streamURLs.isEmpty else {
            onFailedBeforeReady("未找到可用的 HLS 流地址")
            return
        }
        stopObservers()
        self.candidateURLs = streamURLs
        self.currentCandidateIndex = 0
        self.requestHeaders = headers
        self.requestCookies = cookies
        self.liveTitle = title
        self.isAudioOnly = audioOnly
        self.isMuted = muted
        self.webPageSuspended = false
        self.didReachReady = false
        self.onReadyHandler = onReady
        self.onFailedBeforeReadyHandler = onFailedBeforeReady
        self.onAudibilityChanged = onAudibilityChanged

        player.isMuted = muted
        player.preventsDisplaySleepDuringVideoPlayback = !audioOnly
        loadCandidate(at: 0)
    }

    func reconnect() {
        guard !candidateURLs.isEmpty else { return }
        let index = min(currentCandidateIndex, candidateURLs.count - 1)
        loadCandidate(at: index)
    }

    func togglePlayPause() {
        if player.timeControlStatus == .playing || player.timeControlStatus == .waitingToPlayAtSpecifiedRate {
            player.pause()
            state = .paused
            updateAudibility()
        } else {
            if case .failed = state {
                reconnect()
            } else {
                player.play()
            }
        }
    }

    func toggleAudioOnly() {
        setAudioOnly(!isAudioOnly)
    }

    func setAudioOnly(_ audioOnly: Bool) {
        guard isAudioOnly != audioOnly else { return }
        isAudioOnly = audioOnly
        player.preventsDisplaySleepDuringVideoPlayback = !audioOnly
        applyAudioOnlyTracks()
    }

    func setMuted(_ muted: Bool) {
        isMuted = muted
        player.isMuted = muted
        updateAudibility()
    }

    func stop() {
        stopObservers()
        player.pause()
        player.replaceCurrentItem(with: nil)
        state = .idle
        webPageSuspended = false
        onReadyHandler = nil
        onFailedBeforeReadyHandler = nil
        onAudibilityChanged?(false)
        onAudibilityChanged = nil
    }

    private func loadCandidate(at index: Int) {
        guard candidateURLs.indices.contains(index) else { return }
        stopObservers()
        currentCandidateIndex = index
        let url = candidateURLs[index]
        streamURL = url
        state = .connecting

        var options: [String: Any] = [:]
        if !requestHeaders.isEmpty {
            options["AVURLAssetHTTPHeaderFieldsKey"] = requestHeaders
        }
        if !requestCookies.isEmpty {
            options[AVURLAssetHTTPCookiesKey] = requestCookies
        }
        let asset = AVURLAsset(url: url, options: options)
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 6
        item.preferredPeakBitRate = isAudioOnly ? 128_000 : 0

        itemStatusObserver = item.observe(\.status, options: [.new]) { [weak self] observedItem, _ in
            Task { @MainActor [weak self] in
                guard let self, self.player.currentItem === observedItem else { return }
                self.handleItemStatus(observedItem)
            }
        }
        itemTracksObserver = item.observe(\.tracks, options: [.new]) { [weak self] observedItem, _ in
            Task { @MainActor [weak self] in
                guard let self, self.player.currentItem === observedItem else { return }
                self.applyAudioOnlyTracks()
            }
        }
        timeControlObserver = player.observe(\.timeControlStatus, options: [.new]) { [weak self] observedPlayer, _ in
            Task { @MainActor [weak self] in
                guard let self, self.player === observedPlayer else { return }
                self.handleTimeControlStatus(observedPlayer.timeControlStatus)
            }
        }
        failedToEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] notification in
            let error = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            Task { @MainActor [weak self] in
                self?.handleStreamFailure(error?.localizedDescription ?? "直播流已中断或签名过期")
            }
        }
        stalledObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemPlaybackStalled,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.state == .playing else { return }
                self.state = .buffering
            }
        }
        accessLogObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemNewAccessLogEntry,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.applyAudioOnlyTracks()
            }
        }

        player.replaceCurrentItem(with: item)
        player.isMuted = isMuted
        player.play()
    }

    private func handleItemStatus(_ item: AVPlayerItem) {
        switch item.status {
        case .readyToPlay:
            applyAudioOnlyTracks()
            if !didReachReady {
                didReachReady = true
                let readyCallback = onReadyHandler
                onReadyHandler = nil
                onFailedBeforeReadyHandler = nil
                readyCallback?()
            }
            if player.timeControlStatus == .playing {
                state = .playing
            } else if state == .connecting {
                state = .buffering
            }
            updateAudibility()
        case .failed:
            let message = item.error?.localizedDescription ?? "无法打开 HLS 直播流"
            handleStreamFailure(message)
        case .unknown:
            break
        @unknown default:
            break
        }
    }

    private func handleStreamFailure(_ message: String) {
        let nextIndex = currentCandidateIndex + 1
        if !didReachReady, candidateURLs.indices.contains(nextIndex) {
            loadCandidate(at: nextIndex)
            return
        }
        updateAudibility(forcedAudible: false)
        if !didReachReady {
            let failureCallback = onFailedBeforeReadyHandler
            onReadyHandler = nil
            onFailedBeforeReadyHandler = nil
            state = .failed(message)
            failureCallback?(message)
        } else {
            state = .failed("直播流已断开或签名过期（\(message)）")
        }
    }

    private func handleTimeControlStatus(_ status: AVPlayer.TimeControlStatus) {
        if case .failed = state { return }
        switch status {
        case .playing:
            state = .playing
        case .paused:
            if state != .idle && state != .connecting {
                state = .paused
            }
        case .waitingToPlayAtSpecifiedRate:
            if didReachReady {
                state = .buffering
            }
        @unknown default:
            break
        }
        updateAudibility()
    }

    private func applyAudioOnlyTracks() {
        guard let item = player.currentItem else { return }
        item.preferredPeakBitRate = isAudioOnly ? 128_000 : 0
        for track in item.tracks {
            if track.assetTrack?.mediaType == .video {
                track.isEnabled = !isAudioOnly
            }
        }
    }

    private func updateAudibility(forcedAudible: Bool? = nil) {
        let audible = forcedAudible ?? (player.timeControlStatus == .playing && !isMuted)
        onAudibilityChanged?(audible)
    }

    private func stopObservers() {
        itemStatusObserver?.invalidate()
        itemStatusObserver = nil
        itemTracksObserver?.invalidate()
        itemTracksObserver = nil
        timeControlObserver?.invalidate()
        timeControlObserver = nil
        if let failedToEndObserver {
            NotificationCenter.default.removeObserver(failedToEndObserver)
            self.failedToEndObserver = nil
        }
        if let stalledObserver {
            NotificationCenter.default.removeObserver(stalledObserver)
            self.stalledObserver = nil
        }
        if let accessLogObserver {
            NotificationCenter.default.removeObserver(accessLogObserver)
            self.accessLogObserver = nil
        }
    }
}
