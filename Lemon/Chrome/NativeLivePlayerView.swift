import AVKit
import SwiftUI

/// 原生低功耗直播播放界面：
/// - 视频模式使用 macOS 原生 AVPlayerView（VideoToolbox 硬件解码 + 原生画中画 + 全屏）；
/// - 纯音频模式直接停用视频轨解码并隐藏视频渲染层，仅保留极轻量听会卡片；
/// - 顶部条提供一键切换纯音频、无刷新重连流、重新获取流地址（自动填密码）和返回原网页。
struct NativeLivePlayerView: View {
    @ObservedObject var tab: BrowserTab
    @ObservedObject var controller: NativeLivePlayerController

    init(tab: BrowserTab, controller: NativeLivePlayerController) {
        self.tab = tab
        self.controller = controller
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Divider().opacity(controller.isAudioOnly ? 0.25 : 0.14)
            stage
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(controller.isAudioOnly ? Color(nsColor: .windowBackgroundColor) : Color.black)
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: controller.isAudioOnly ? "headphones" : "leaf.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.green)
                Text(controller.liveTitle.isEmpty ? tab.title : controller.liveTitle)
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text("·")
                    .foregroundStyle(.secondary)
                Text(controller.statusSummary)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Button {
                controller.toggleAudioOnly()
            } label: {
                Label(
                    controller.isAudioOnly ? "恢复画面" : "纯音频",
                    systemImage: controller.isAudioOnly ? "tv" : "headphones"
                )
                .font(.system(size: 11.5, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help(controller.isAudioOnly ? "恢复视频画面硬解" : "停用视频解码，仅保留音频以达到最低功耗")

            Button {
                tab.toggleAudioMute()
            } label: {
                Image(systemName: tab.isAudioMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.system(size: 11.5))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help(tab.isAudioMuted ? "取消静音" : "静音")

            Button {
                controller.reconnect()
            } label: {
                Label("重连流", systemImage: "arrow.clockwise")
                    .font(.system(size: 11.5))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("仅重连当前直播流，不刷新网页，无需重输密码")

            Button {
                tab.exitNativeLivePlayer(reacquireAndReturn: true)
            } label: {
                Label("刷新流地址", systemImage: "arrow.triangle.2.circlepath")
                    .font(.system(size: 11.5))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("流签名过期或换流时重新拉取新地址（已记住的密码会自动回填）")

            Button {
                tab.exitNativeLivePlayer(reacquireAndReturn: false)
            } label: {
                Label("返回网页", systemImage: "globe")
                    .font(.system(size: 11.5))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("回到腾讯会议原网页查看聊天与互动")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    @ViewBuilder
    private var stage: some View {
        if case let .failed(message) = controller.state {
            VStack(spacing: 14) {
                Image(systemName: "wifi.exclamationmark")
                    .font(.system(size: 36, weight: .light))
                    .foregroundStyle(.secondary)
                Text("原生直播流已中断")
                    .font(.system(size: 16, weight: .semibold))
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 460)
                HStack(spacing: 10) {
                    Button("重连视频流") {
                        controller.reconnect()
                    }
                    .buttonStyle(.bordered)
                    Button("重新获取流地址") {
                        tab.exitNativeLivePlayer(reacquireAndReturn: true)
                    }
                    .buttonStyle(.borderedProminent)
                    Button("返回原网页") {
                        tab.exitNativeLivePlayer(reacquireAndReturn: false)
                    }
                    .buttonStyle(.bordered)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor))
        } else if controller.isAudioOnly {
            VStack(spacing: 16) {
                ZStack {
                    Circle()
                        .fill(Color.green.opacity(0.12))
                        .frame(width: 84, height: 84)
                    Image(systemName: tab.isAudioMuted ? "speaker.slash.fill" : "headphones")
                        .font(.system(size: 34, weight: .medium))
                        .foregroundStyle(tab.isAudioMuted ? Color.secondary : Color.green)
                }
                Text(controller.liveTitle.isEmpty ? tab.title : controller.liveTitle)
                    .font(.system(size: 17, weight: .semibold))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 520)
                Text(controller.statusSummary)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                HStack(spacing: 12) {
                    Button {
                        controller.togglePlayPause()
                    } label: {
                        Label(
                            controller.isPlaying ? "暂停" : "继续播放",
                            systemImage: controller.isPlaying ? "pause.fill" : "play.fill"
                        )
                    }
                    .buttonStyle(.borderedProminent)

                    Button {
                        tab.toggleAudioMute()
                    } label: {
                        Label(
                            tab.isAudioMuted ? "取消静音" : "静音",
                            systemImage: tab.isAudioMuted ? "speaker.wave.2.fill" : "speaker.slash.fill"
                        )
                    }
                    .buttonStyle(.bordered)

                    Button("恢复视频画面") {
                        controller.setAudioOnly(false)
                    }
                    .buttonStyle(.bordered)
                }
                if tab.hasSavedTencentLivePassword {
                    Text("已记住本场直播密码，重新获取流地址或刷新网页时将自动回填。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor))
        } else {
            ZStack {
                NativeAVPlayerRepresentable(player: controller.player)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if controller.state == .connecting || controller.state == .buffering {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text(controller.state == .connecting ? "正在建立原生硬解连接…" : "正在缓冲…")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(.white)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.black.opacity(0.68), in: Capsule())
                }
            }
        }
    }
}

private struct NativeAVPlayerRepresentable: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .floating
        view.allowsPictureInPicturePlayback = true
        view.showsFullScreenToggleButton = true
        view.videoGravity = .resizeAspect
        view.player = player
        return view
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        if nsView.player !== player {
            nsView.player = player
        }
    }
}
