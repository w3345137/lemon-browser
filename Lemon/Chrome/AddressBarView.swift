import AppKit
import SwiftUI
import WebKit
import Security
import AVFoundation

struct AddressBarView: View {
    @ObservedObject var state: BrowserWindowState
    var addressFocused: FocusState<Bool>.Binding

    var body: some View {
        if let tab = state.selectedTab {
            AddressBarContent(state: state, tab: tab, addressFocused: addressFocused)
        }
    }
}

private struct AddressBarContent: View {
    @ObservedObject var tab: BrowserTab
    @Environment(\.openSettings) private var openSettings
    @ObservedObject var state: BrowserWindowState
    @ObservedObject private var bookmarks: BookmarkStore
    @ObservedObject private var credentialStore: CredentialStore
    @ObservedObject private var downloads: DownloadStore
    var addressFocused: FocusState<Bool>.Binding
    @State private var showingHistory = false
    @State private var showingSiteInfo = false
    @State private var lastReloadClick = Date.distantPast

    init(state: BrowserWindowState, tab: BrowserTab, addressFocused: FocusState<Bool>.Binding) {
        self.state = state
        self.tab = tab
        self.addressFocused = addressFocused
        _bookmarks = ObservedObject(wrappedValue: state.bookmarks)
        _credentialStore = ObservedObject(wrappedValue: state.credentials)
        _downloads = ObservedObject(wrappedValue: state.downloads)
    }

    var body: some View {
        HStack(spacing: 7) {
            navigationButton("chevron.left", disabled: !(state.selectedTab?.canGoBack ?? false), help: "后退") {
                state.selectedTab?.goBack()
            }
            navigationButton("chevron.right", disabled: !(state.selectedTab?.canGoForward ?? false), help: "前进") {
                state.selectedTab?.goForward()
            }
            reloadButton

            pill
                .frame(maxWidth: .infinity)

            Group {
                utilityButton("gearshape", help: "设置") {
                    SettingsNavigation.shared.windowState = state
                    openSettings()
                }
            }

            utilityButton("clock.arrow.circlepath", help: "历史记录") {
                showingHistory.toggle()
            }
            .popover(isPresented: $showingHistory, arrowEdge: .top) {
                HistoryPanel(state: state)
            }

            Button { state.toggleDownloadsPopover() } label: {
                DownloadToolbarIcon(
                    isActive: downloads.hasActiveDownloads,
                    progress: downloads.activeProgress
                )
            }
            .buttonStyle(ToolbarIconButtonStyle())
            .help(downloads.hasActiveDownloads ? "下载中" : "下载")
            .popover(
                isPresented: Binding(
                    get: { state.downloadsPopoverMode != nil },
                    set: { presented in
                        if !presented {
                            state.dismissDownloadsPopover()
                        }
                    }
                ),
                arrowEdge: .top
            ) {
                switch state.downloadsPopoverMode {
                case let .completedToast(item):
                    DownloadCompletedToastView(
                        item: item,
                        onOpen: {
                            state.dismissDownloadsPopover()
                            downloads.open(item)
                        },
                        onReveal: {
                            state.dismissDownloadsPopover()
                            downloads.reveal(item)
                        },
                        onShowAll: {
                            state.showDownloadsPopoverPanel()
                        },
                        onDismiss: {
                            state.dismissDownloadsPopover()
                        }
                    )
                case .panel, nil:
                    DownloadsPanel(state: state)
                }
            }

            Menu {
                Button("新建标签页") { state.openNewTab() }
                    .keyboardShortcut("t", modifiers: .command)
                Button("重新打开关闭的标签页") { state.reopenClosedTab() }
                    .keyboardShortcut("e", modifiers: .command)
                    .disabled(state.closedTabs.isEmpty)
                Divider()
                Button("历史记录") { state.showHistory() }
                Button("下载") { state.showDownloads() }
                Group {
                    Button("书签管理器") {
                        SettingsNavigation.shared.windowState = state
                        SettingsNavigation.shared.selection = .bookmarks
                        openSettings()
                    }
                }
                Button(state.isBookmarkBarVisible ? "隐藏书签栏" : "显示书签栏") {
                    state.isBookmarkBarVisible.toggle()
                }
                Divider()
                Button("查找…") { state.toggleFindBar() }
                Button("开发者工具（Safari 开发菜单）") {
                    NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications/Safari.app"))
                }
                    .disabled(tab.webView == nil)
                Group {
                    Button("设置…") { SettingsNavigation.shared.windowState = state; openSettings() }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 15, weight: .semibold))
            }
            .menuStyle(.button)
            .buttonStyle(ToolbarIconButtonStyle())
            .fixedSize()
            .help("设置及更多")
        }
        .padding(.horizontal, 12)
        .onChange(of: tab.id) { _, _ in lastReloadClick = .distantPast }
    }

    private func navigationButton(
        _ systemName: String,
        disabled: Bool,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Color.primary.opacity(disabled ? 0.24 : 0.78))
                .frame(width: 30, height: 30)
                .background(Circle().fill(Color.primary.opacity(0.001)))
                .contentShape(Circle())
        }
        .buttonStyle(ToolbarIconButtonStyle())
        .disabled(disabled)
        .help(help)
    }

    private var reloadButton: some View {
        let loading = tab.isLoading
        return Button {
            // Avoid turning the second click of a reload double-click into Stop.
            guard Date().timeIntervalSince(lastReloadClick) >= NSEvent.doubleClickInterval else { return }
            lastReloadClick = Date()
            if loading { tab.stopLoading() } else { tab.reload() }
        } label: {
                Image(systemName: loading ? "xmark" : "arrow.clockwise")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(0.78))
                    .frame(width: 30, height: 30)
                    .contentShape(Circle())
        }
        .buttonStyle(ToolbarIconButtonStyle())
        .help(loading ? "停止载入" : "重新载入")
        .accessibilityLabel(loading ? "停止载入" : "重新载入")
    }

    private func utilityButton(
        _ systemName: String,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(Color.primary.opacity(0.80))
                .frame(width: 30, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(ToolbarIconButtonStyle())
        .help(help)
    }

    private var pill: some View {
        HStack(spacing: 9) {
            leadingIcon

            if state.isAddressEditing {
                TextField("搜索或输入网址", text: $state.addressText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13.5))
                    .focused(addressFocused)
                    .onSubmit {
                        state.submitAddress(state.addressText)
                        addressFocused.wrappedValue = false
                    }
            } else {
                Button(action: state.handleAddressBarClick) {
                    idleLabel
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            if tab.hasLoadedPage, !state.isAddressEditing {
                if tab.isNativeLivePlayerActive {
                    Button {
                        tab.exitNativeLivePlayer(reacquireAndReturn: false)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "leaf.fill")
                                .font(.system(size: 10.5, weight: .semibold))
                            Text("省电中")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .foregroundStyle(Color.green)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.green.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("当前为原生低功耗播放（网页进程已释放），点击返回原网页")
                } else if tab.canEnterNativeLivePlayer {
                    Button {
                        tab.enterNativeLivePlayer(audioOnly: false)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "leaf.fill")
                                .font(.system(size: 10.5, weight: .semibold))
                            Text("省电播放")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .foregroundStyle(Color.green)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.green.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("切换原生 AVPlayer 硬件解码播放并释放网页进程，显著降低耗电")
                }

                let siteCredentials = tab.credentialScopes.flatMap { credentialStore.credentials(forScope: $0) }
                if !siteCredentials.isEmpty {
                    Menu {
                        ForEach(siteCredentials) { credential in
                            Button(credential.displayUsername) { state.fillCredential(credential) }
                        }
                    } label: {
                        Image(systemName: "key.fill")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .menuStyle(.button)
                    .buttonStyle(ToolbarIconButtonStyle(size: 24, cornerRadius: 6))
                    .fixedSize()
                    .help("填充已保存的账号密码")
                }

                Button(action: state.requestBookmarkSave) {
                    Image(systemName: bookmarks.isFavorite(tab.url) ? "star.fill" : "star")
                        .font(.system(size: 14, weight: .regular))
                        .foregroundStyle(bookmarks.isFavorite(tab.url) ? Color.yellow : Color.secondary)
                }
                .buttonStyle(ToolbarIconButtonStyle(size: 24, cornerRadius: 6))
                .help(bookmarks.isFavorite(tab.url) ? "编辑书签" : "将当前网页加入收藏")
                .popover(isPresented: $state.isBookmarkSavePopoverPresented, arrowEdge: .top) {
                    BookmarkSavePopover(state: state, bookmarks: bookmarks)
                }
            }
        }
        .padding(.horizontal, 13)
        .frame(height: 32)
        .background(pillBackground)
        .clipShape(Capsule())
        .overlay(
            Capsule().strokeBorder(
                state.isAddressEditing ? Color.accentColor.opacity(0.62) : Color.primary.opacity(0.12),
                lineWidth: state.isAddressEditing ? 1.5 : 0.7
            )
        )
        .shadow(color: .black.opacity(0.045), radius: 2, y: 1)
        .contextMenu {
            if let url = state.selectedTab?.url {
                Button("拷贝链接") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url.absoluteString, forType: .string)
                }
                Divider()
                Button("清除此网站的数据…") { state.clearCurrentWebsiteData() }
            }
            Button("在新标签页粘贴并打开") {
                if let text = NSPasteboard.general.string(forType: .string),
                   let destination = URLInput.destination(from: text) {
                    state.openInNewTab(destination)
                }
            }
        }
    }

    private var pillBackground: some View {
        Capsule().fill(Color(nsColor: .textBackgroundColor).opacity(0.94))
    }

    @ViewBuilder
    private var leadingIcon: some View {
        if state.selectedTab?.isStartPage == true || state.isAddressEditing {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
        } else {
            Button {
                showingSiteInfo.toggle()
            } label: {
                let scheme = state.selectedTab?.url?.scheme?.lowercased()
                Image(systemName: SiteSecurityBadge.symbol(for: scheme))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(SiteSecurityBadge.color(for: scheme))
                    .frame(width: 18, height: 18)
                    .contentShape(Circle())
            }
            .buttonStyle(ToolbarIconButtonStyle(size: 24, cornerRadius: 6))
            .help("网站信息和权限")
            .popover(isPresented: $showingSiteInfo, arrowEdge: .top) {
                SiteInformationPanel(state: state, tab: tab)
            }
        }
    }

    private var idleLabel: some View {
        Group {
            if let url = state.selectedTab?.url {
                Text(url.absoluteString)
                    .foregroundStyle(.primary)
            } else {
                Text("搜索或输入网址")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.system(size: 13.5))
        .lineLimit(1)
        .truncationMode(.tail)
    }
}

private struct BookmarkSavePopover: View {
    @ObservedObject var state: BrowserWindowState
    @ObservedObject var bookmarks: BookmarkStore
    @State private var title = ""
    @State private var destination: BookmarkDestination = .bar

    private var currentURL: URL? { state.selectedTab?.url }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(bookmarks.isFavorite(currentURL) ? "编辑书签" : "添加书签")
                .font(.system(size: 15, weight: .semibold))

            VStack(alignment: .leading, spacing: 5) {
                Text("名称")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                TextField("书签名称", text: $title)
                    .textFieldStyle(.roundedBorder)
            }

            HStack(spacing: 10) {
                Text("位置")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                Picker("", selection: $destination) {
                    Text("收藏（起始页）").tag(BookmarkDestination.favorites)
                    Text("书签栏").tag(BookmarkDestination.bar)
                    if !bookmarks.allFolders.isEmpty {
                        Divider()
                        ForEach(bookmarks.allFolders) { folder in
                            Text(folderLabel(folder)).tag(BookmarkDestination.folder(folder.id))
                        }
                    }
                }
                .labelsHidden()
                .frame(maxWidth: .infinity)
            }

            HStack(spacing: 8) {
                if bookmarks.isFavorite(currentURL) {
                    Button("移除书签", role: .destructive) {
                        guard let currentURL else { return }
                        bookmarks.removeSavedBookmark(for: currentURL)
                        state.isBookmarkSavePopoverPresented = false
                    }
                }
                Spacer()
                Button("取消") {
                    state.isBookmarkSavePopoverPresented = false
                }
                .keyboardShortcut(.cancelAction)
                Button("完成") {
                    guard let currentURL else { return }
                    bookmarks.saveBookmark(title: title, url: currentURL, to: destination)
                    state.isBookmarkSavePopoverPresented = false
                }
                .keyboardShortcut(.defaultAction)
                .disabled(currentURL == nil)
            }
        }
        .padding(16)
        .frame(width: 340)
        .onAppear(perform: loadCurrentBookmark)
    }

    private func loadCurrentBookmark() {
        guard let currentURL else { return }
        title = bookmarks.savedTitle(for: currentURL)
            ?? state.selectedTab?.title
            ?? URLInput.simplifiedHost(from: currentURL)
        destination = bookmarks.bookmarkDestination(for: currentURL) ?? .bar
    }

    private func folderLabel(_ folder: BookmarkItem) -> String {
        (bookmarks.path(for: folder.id) + [folder.title]).joined(separator: " / ")
    }
}

/// Chromium 式工具栏交互面：静止时保持透明，悬浮时出现克制底色，
/// 按下时进一步加深并轻微收缩，让图标按钮有明确但不喧闹的手感。
private struct ToolbarIconButtonStyle: ButtonStyle {
    var size: CGFloat = 30
    var cornerRadius: CGFloat = 7

    func makeBody(configuration: Configuration) -> some View {
        Surface(
            configuration: configuration,
            size: size,
            cornerRadius: cornerRadius
        )
    }

    private struct Surface: View {
        let configuration: Configuration
        let size: CGFloat
        let cornerRadius: CGFloat
        @Environment(\.isEnabled) private var isEnabled
        @State private var isHovering = false

        var body: some View {
            configuration.label
                .frame(width: size, height: size)
                .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .background(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(backgroundColor)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(
                            configuration.isPressed && isEnabled
                                ? Color.primary.opacity(0.08)
                                : Color.clear,
                            lineWidth: 0.7
                        )
                )
                .scaleEffect(configuration.isPressed && isEnabled ? 0.94 : 1)
                .opacity(isEnabled ? 1 : 0.55)
                .animation(.easeOut(duration: 0.09), value: configuration.isPressed)
                .animation(.easeOut(duration: 0.12), value: isHovering)
                .onHover { isHovering = $0 }
        }

        private var backgroundColor: Color {
            guard isEnabled else { return .clear }
            if configuration.isPressed { return Color.primary.opacity(0.13) }
            if isHovering { return Color.primary.opacity(0.075) }
            return .clear
        }
    }
}

private struct DownloadToolbarIcon: View {
    let isActive: Bool
    let progress: Double?

    var body: some View {
        ZStack {
            if isActive, let progress {
                Circle()
                    .stroke(Color.primary.opacity(0.14), lineWidth: 1.7)
                Circle()
                    .trim(from: 0, to: progress)
                    .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 1.7, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Image(systemName: "arrow.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Color.primary.opacity(0.78))
            } else if isActive {
                ProgressView()
                    .controlSize(.small)
            } else {
                Image(systemName: "arrow.down.to.line")
                    .font(.system(size: 15, weight: .regular))
                    .foregroundStyle(Color.primary.opacity(0.80))
            }
        }
        .frame(width: 18, height: 18)
        .frame(width: 30, height: 30)
        .contentShape(Rectangle())
        .accessibilityLabel(isActive ? "下载中" : "下载")
        .accessibilityValue(progress.map { "\(Int($0 * 100))%" } ?? "")
    }
}

/// 地址栏与网站信息面板共用的连接标识。本地 file:// 页面是 App 自己打开的
/// 功能（⌘O / Finder），不该按“不安全连接”显示警告三角。
private enum SiteSecurityBadge {
    static func symbol(for scheme: String?) -> String {
        switch scheme {
        case "https": "slider.horizontal.3"
        case "file": "folder"
        default: "exclamationmark.triangle.fill"
        }
    }

    static func color(for scheme: String?) -> Color {
        switch scheme {
        case "https", "file": .secondary
        default: .orange
        }
    }

    static func headlineText(for scheme: String?) -> String {
        switch scheme {
        case "https": "连接已加密"
        case "file": "本地文件"
        default: "此连接未使用 HTTPS"
        }
    }

    static func headlineSymbol(for scheme: String?) -> String {
        switch scheme {
        case "https": "lock.shield.fill"
        case "file": "folder.fill"
        default: "exclamationmark.triangle.fill"
        }
    }

    static func headlineColor(for scheme: String?) -> Color {
        switch scheme {
        case "https": .green
        case "file": .secondary
        default: .orange
        }
    }
}

private struct SiteInformationPanel: View {
    @ObservedObject var state: BrowserWindowState
    @ObservedObject var tab: BrowserTab
    @ObservedObject private var permissions: SitePermissionStore
    @ObservedObject private var sessions = SessionCookieVault.shared
    @Environment(\.openSettings) private var openSettings
    @State private var cookieCount: Int?
    @State private var permissionChanged = false
    @State private var showCertificates = false

    init(state: BrowserWindowState, tab: BrowserTab) {
        self.state = state
        self.tab = tab
        _permissions = ObservedObject(wrappedValue: state.permissions)
    }

    private var certificateNames: [String] {
        guard let trust = tab.webView?.serverTrust,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate] else { return [] }
        return chain.map { SecCertificateCopySubjectSummary($0) as String? ?? "证书" }
    }

    private var connectionSummary: String {
        if tab.url?.scheme == "https", tab.webView?.hasOnlySecureContent == false {
            return "此页面包含未加密内容"
        }
        return SiteSecurityBadge.headlineText(for: tab.url?.scheme)
    }

    private var host: String {
        tab.url?.host ?? "当前网站"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 11) {
                let scheme = tab.url?.scheme?.lowercased()
                Image(systemName: SiteSecurityBadge.headlineSymbol(for: scheme))
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(SiteSecurityBadge.headlineColor(for: scheme))
                VStack(alignment: .leading, spacing: 2) {
                    Text(host)
                        .font(.system(size: 14, weight: .semibold))
                    Text(connectionSummary)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(14)

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                if !certificateNames.isEmpty {
                    Button("查看证书链…") { showCertificates = true }
                        .buttonStyle(.link)
                }
                Text(cookieCount.map { "此网站可用的 Cookie：\($0) 个" } ?? "正在读取网站数据…")
                    .foregroundStyle(.secondary)
                if state.websiteDataStore.isPersistent {
                    if let error = sessions.storageError {
                        Text(error).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                        Button("重试保存登录状态") { sessions.retrySaving() }
                    } else {
                        Text(sessions.lastSavedAt.map { "登录会话已保存 · \($0.formatted(date: .omitted, time: .shortened))" } ?? "登录会话将在退出前保存")
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text(state.isDemo ? "空白资料窗口关闭后不保留登录状态" : "无痕窗口关闭后不保留登录状态").foregroundStyle(.secondary)
                }
                if tab.hasSavedTencentLivePassword {
                    HStack {
                        Text("已记住本场直播密码（刷新自动填入）")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("忘记") {
                            tab.forgetSavedTencentLivePassword()
                        }
                        .buttonStyle(.link)
                    }
                }
            }
            .font(.system(size: 11.5))
            .padding(14)
            Divider()

            Group {
                VStack(spacing: 2) {
                    ForEach(SitePermissionKind.allCases) { kind in
                    HStack(spacing: 10) {
                        Image(systemName: kind.symbol)
                            .foregroundStyle(.secondary)
                            .frame(width: 20)
                        Text(kind.title)
                            .font(.system(size: 12.5))
                        Spacer()
                        Picker("", selection: Binding(
                            get: { permissions.choice(for: host, kind: kind) },
                            set: { permissions.set($0, for: host, kind: kind); permissionChanged = true }
                        )) {
                            ForEach(SitePermissionChoice.allCases) { choice in
                                Text(choice.title).tag(choice)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 92)
                    }
                    .frame(height: 34)
                }
                    ForEach(permissions.externalApplicationSchemes(for: host), id: \.self) { scheme in
                    HStack(spacing: 10) {
                        Image(systemName: "arrow.up.forward.app")
                            .foregroundStyle(.secondary)
                            .frame(width: 20)
                        Text("\(scheme) 链接")
                            .font(.system(size: 12.5))
                        Spacer()
                        Picker("", selection: Binding(
                            get: { permissions.externalApplicationChoice(for: host, scheme: scheme) },
                            set: { permissions.setExternalApplicationChoice($0, for: host, scheme: scheme); permissionChanged = true }
                        )) {
                            ForEach(SitePermissionChoice.allCases) { choice in
                                Text(choice.title).tag(choice)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 92)
                    }
                    .frame(height: 34)
                }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
            }

            if AVCaptureDevice.authorizationStatus(for: .video) == .denied || AVCaptureDevice.authorizationStatus(for: .audio) == .denied {
                Text("摄像头或麦克风被 macOS 禁止。需在系统设置 → 隐私与安全性中允许 Lemon。")
                    .font(.system(size: 11)).foregroundStyle(.orange).padding(.horizontal, 14)
            }
            if permissionChanged {
                HStack {
                    Text("重新载入后应用权限更改").foregroundStyle(.secondary)
                    Spacer()
                    Button("重新载入") { tab.reload(); permissionChanged = false }
                }
                .font(.system(size: 11)).padding(14)
            }

            Divider()

            Group {
                HStack {
                    Button("重置权限") {
                        permissions.reset(host: host)
                        permissionChanged = true
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)

                    Spacer()

                    Button("清除网站数据…") {
                        state.clearCurrentWebsiteData()
                    }
                    .buttonStyle(.bordered)
                }
                .font(.system(size: 12))
                .padding(12)
            }
            Group {
                Button("所有网站数据与权限…") {
                    SettingsNavigation.shared.windowState = state
                    SettingsNavigation.shared.selection = .websites
                    openSettings()
                }
                .buttonStyle(.link).padding([.horizontal, .bottom], 12)
            }
        }
        .frame(width: 380)
        .task(id: tab.url) {
            cookieCount = nil
            guard let store = tab.webView?.configuration.websiteDataStore.httpCookieStore,
                  let pageHost = tab.url?.host?.lowercased() else { return }
            let cookies = await store.allCookies()
            guard tab.url?.host?.lowercased() == pageHost else { return }
            cookieCount = cookies.filter {
                let domain = $0.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
                return domain == pageHost || pageHost.hasSuffix("." + domain)
            }.count
        }
        .sheet(isPresented: $showCertificates) {
            VStack(alignment: .leading, spacing: 14) {
                Text("服务器证书链").font(.headline)
                Text(host).foregroundStyle(.secondary)
                ForEach(Array(certificateNames.enumerated()), id: \.offset) { index, name in
                    Text("\(index + 1). \(name)").textSelection(.enabled)
                }
                Text("HTTPS 加密保护传输过程，不代表网站内容可信。")
                    .font(.caption).foregroundStyle(.secondary)
                Button("完成") { showCertificates = false }
            }.padding(24).frame(minWidth: 380)
        }
    }
}
