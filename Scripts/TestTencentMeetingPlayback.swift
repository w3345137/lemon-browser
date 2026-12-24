import AppKit
import Foundation
import WebKit

@MainActor
final class TencentLiveTestHandler: NSObject, WKScriptMessageHandler {
    var messages: [[String: Any]] = []

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if let body = message.body as? [String: Any] {
            messages.append(body)
        }
    }

    func hasMessage(type: String) -> Bool {
        messages.contains { ($0["type"] as? String) == type }
    }
}

@main
enum TestTencentMeetingPlayback {
    @MainActor
    static func main() async throws {
        // 1. 路径与房间 Key 解析
        precondition(
            TencentMeetingPlaybackBridge.isLivePage(
                URL(string: "https://meeting.tencent.com/live/13947538141511876465")
            )
        )
        precondition(
            TencentMeetingPlaybackBridge.isLivePage(
                URL(string: "https://meeting.tencent.com/live?meeting=123456")
            )
        )
        precondition(
            !TencentMeetingPlaybackBridge.isLivePage(
                URL(string: "https://meeting.tencent.com/dm/example")
            )
        )
        precondition(
            !TencentMeetingPlaybackBridge.isLivePage(
                URL(string: "https://example.com/live/123456")
            )
        )

        precondition(
            TencentMeetingPlaybackBridge.liveRoomKey(
                for: URL(string: "https://meeting.tencent.com/live/13947538141511876465?room_id=99")
            ) == "meeting.tencent.com/live/13947538141511876465"
        )
        precondition(
            TencentMeetingPlaybackBridge.liveRoomKey(
                for: URL(string: "https://meeting.tencent.com/live?meeting=987654")
            ) == "meeting.tencent.com/live/987654"
        )
        precondition(
            TencentMeetingPlaybackBridge.liveRoomKey(
                for: URL(string: "https://meeting.tencent.com/live")
            ) == nil
        )
        precondition(
            TencentMeetingPlaybackBridge.liveRoomKey(
                for: URL(string: "https://example.com/live/123456")
            ) == nil
        )

        // 2. HLS 流地址校验
        precondition(
            TencentMeetingPlaybackBridge.validatedHLSStreamURL(
                "https://liveplay.myqcloud.com/live/stream.m3u8?txSecret=abc&txTime=123"
            ) != nil
        )
        precondition(
            TencentMeetingPlaybackBridge.validatedHLSStreamURL(
                "http://liveplay.myqcloud.com/live/stream.m3u8"
            ) == nil
        )
        precondition(
            TencentMeetingPlaybackBridge.validatedHLSStreamURL(
                "blob:https://meeting.tencent.com/1234-5678"
            ) == nil
        )
        precondition(
            TencentMeetingPlaybackBridge.validatedHLSStreamURL(
                "https://liveplay.myqcloud.com/live/replay.mp4"
            ) != nil
        )
        precondition(
            TencentMeetingPlaybackBridge.validatedHLSStreamURL(
                "https://liveplay.myqcloud.com/live/stream.flv"
            ) == nil
        )

        // 3. UA 与低功耗进程活动策略（仅 waiting/stalled 维持恢复活动，playing 不再强占锁）
        let userAgent = TencentMeetingPlaybackBridge.chromeCompatibleUserAgent
        precondition(userAgent.contains("Chrome/"))
        precondition(userAgent.contains("Safari/537.36"))
        precondition(!userAgent.contains("Version/"))

        let source = TencentMeetingPlaybackBridge.userScript.source
        precondition(source.contains("meeting.tencent.com"))
        precondition(source.contains("hlsjs-mse"))
        precondition(source.contains("native-hls"))
        precondition(source.contains("waiting"))
        precondition(source.contains("stalled"))
        precondition(source.contains("pagehide"))
        precondition(source.contains("__lemonFillTencentLivePassword"))
        precondition(source.contains("streamURL"))

        for activePhase in ["waiting", "stalled"] {
            precondition(TencentMeetingPlaybackBridge.keepsProcessActive(phase: activePhase))
        }
        for inactivePhase in ["play", "playing", "ready", "pause", "ended", "error", "pagehide", "unknown"] {
            precondition(!TencentMeetingPlaybackBridge.keepsProcessActive(phase: inactivePhase))
        }

        // 4. 直播间密码存储（内存隔离模式）
        let store = TencentLivePasswordStore(inMemory: true)
        let roomA = "meeting.tencent.com/live/111111"
        let roomB = "meeting.tencent.com/live/222222"
        precondition(!store.hasSavedPassword(forRoomKey: roomA))
        store.save(password: "456789", forRoomKey: roomA)
        precondition(store.password(forRoomKey: roomA) == "456789")
        precondition(store.password(forRoomKey: roomB) == nil)
        store.save(password: "1234", forRoomKey: roomA)
        precondition(store.password(forRoomKey: roomA) == "1234")
        store.remove(forRoomKey: roomA)
        precondition(!store.hasSavedPassword(forRoomKey: roomA))

        // 5. 原生低功耗播放器状态与纯音频切换
        let playerController = NativeLivePlayerController()
        precondition(playerController.state == .idle)
        precondition(!playerController.isAudioOnly)
        playerController.setAudioOnly(true)
        precondition(playerController.isAudioOnly)
        precondition(!playerController.player.preventsDisplaySleepDuringVideoPlayback)
        playerController.setMuted(true)
        precondition(playerController.isMuted)
        precondition(playerController.player.isMuted)
        playerController.stop()
        precondition(playerController.state == .idle)

        // 6. 真实 WKWebView 测试：模拟腾讯会议直播密码弹窗自动回填、拒绝清空与 .m3u8 观测
        _ = NSApplication.shared
        let handler = TencentLiveTestHandler()
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.addUserScript(TencentMeetingPlaybackBridge.userScript)
        config.userContentController.add(
            handler,
            contentWorld: .page,
            name: TencentMeetingPlaybackBridge.handlerName
        )
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 480), configuration: config)
        let window = NSWindow(
            contentRect: webView.frame,
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = webView
        window.orderFront(nil)
        defer { window.orderOut(nil) }

        let html = """
        <!doctype html>
        <html><body>
          <div id="modal" style="display:flex;">
            <div>
              <div>直播密码</div>
              <div>
                <input id="pwd" type="password" placeholder="请输入4-6位数字密码" maxlength="6" />
                <p id="notice"></p>
              </div>
              <button id="ok" type="button" disabled>确定</button>
            </div>
          </div>
          <script>
            const pwd = document.getElementById('pwd');
            const ok = document.getElementById('ok');
            const modal = document.getElementById('modal');
            const notice = document.getElementById('notice');
            pwd.addEventListener('input', () => {
              ok.disabled = pwd.value.length < 4;
            });
            ok.addEventListener('click', () => {
              if (pwd.value === '246810') {
                modal.style.display = 'none';
                const xhr = new XMLHttpRequest();
                try {
                  xhr.open('GET', 'https://liveplay.myqcloud.com/live/test_live.m3u8?txTime=999999');
                } catch (_) {}
              } else {
                notice.textContent = '密码错误';
              }
            });
          </script>
        </body></html>
        """
        webView.loadHTMLString(
            html,
            baseURL: URL(string: "https://meeting.tencent.com/live/13947538141511876465")
        )

        for _ in 0..<40 {
            if handler.hasMessage(type: "passwordPromptVisible") { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        precondition(handler.hasMessage(type: "passwordPromptVisible"), "Should detect live password modal")

        // 自动回填正确密码 -> 自动点击确定 -> 弹窗消失 -> 观测到 .m3u8 流地址并确认密码
        let filled = try await webView.callAsyncJavaScript(
            "return window.__lemonFillTencentLivePassword(pw);",
            arguments: ["pw": "246810"],
            in: nil,
            contentWorld: .page
        )
        precondition(filled as? Bool == true, "Auto-fill should succeed on empty visible modal")

        for _ in 0..<40 {
            if handler.hasMessage(type: "streamURL") && handler.hasMessage(type: "passwordConfirmed") {
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        precondition(handler.hasMessage(type: "passwordAutoFilled"), "Should report auto-fill completion")
        precondition(handler.hasMessage(type: "streamURL"), "Should capture .m3u8 stream URL via XHR")
        precondition(handler.hasMessage(type: "passwordConfirmed"), "Should confirm password after modal hides")

        // 单次页面加载不允许重复自动回填（防循环）
        let secondFill = try await webView.callAsyncJavaScript(
            "return window.__lemonFillTencentLivePassword(pw);",
            arguments: ["pw": "246810"],
            in: nil,
            contentWorld: .page
        )
        precondition(secondFill as? Bool == false, "Must not auto-fill more than once per page load")

        // 错误密码测试：收到“密码错误”必须上报 passwordRejected 并停止后续回填
        handler.messages.removeAll()
        webView.loadHTMLString(
            html,
            baseURL: URL(string: "https://meeting.tencent.com/live/13947538141511876465")
        )
        for _ in 0..<40 {
            if handler.hasMessage(type: "passwordPromptVisible") { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        _ = try await webView.callAsyncJavaScript(
            "return window.__lemonFillTencentLivePassword(pw);",
            arguments: ["pw": "999999"],
            in: nil,
            contentWorld: .page
        )
        for _ in 0..<40 {
            if handler.hasMessage(type: "passwordRejected") { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        precondition(handler.hasMessage(type: "passwordRejected"), "Wrong password must trigger passwordRejected")

        // TCPlayer 配置观测测试：即使页面默认优先传 FLV，仍能从 sources 里提取 .m3u8（含 http->https 升级）
        handler.messages.removeAll()
        let tcResult = try await webView.callAsyncJavaScript(
            """
            window.TCPlayer = function(el, opts) { return { opts }; };
            window.TCPlayer.browser = { IS_CHROME: true };
            window.TCPlayer('v', {
              sources: [
                { src: 'http://liveplay.myqcloud.com/live/room1.flv?txTime=111', type: 'video/flv' },
                { src: 'http://liveplay.myqcloud.com/live/room1.m3u8?txTime=111', type: 'application/x-mpegURL' }
              ]
            });
            return window.TCPlayer.browser && window.TCPlayer.browser.IS_CHROME === true;
            """,
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
        precondition(tcResult as? Bool == true, "Wrapped TCPlayer must preserve static properties")
        for _ in 0..<20 {
            if handler.hasMessage(type: "streamURL") { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let capturedURLs = handler.messages
            .filter { ($0["type"] as? String) == "streamURL" }
            .compactMap { $0["url"] as? String }
        precondition(
            capturedURLs.contains("https://liveplay.myqcloud.com/live/room1.m3u8?txTime=111"),
            "Should extract https-upgraded m3u8 from TCPlayer sources even when FLV is first"
        )

        // FLV-only 降级测试：若后端仅返回 FLV，自动派生同名 .m3u8 作为备选流
        handler.messages.removeAll()
        _ = try await webView.callAsyncJavaScript(
            """
            window.TCPlayer('v2', {
              sources: [{ src: 'https://liveplay.myqcloud.com/live/onlyflv.flv?txSecret=xyz&txTime=222', type: 'video/flv' }]
            });
            return true;
            """,
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
        for _ in 0..<20 {
            if handler.hasMessage(type: "streamURL") { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let derivedURLs = handler.messages
            .filter { ($0["type"] as? String) == "streamURL" }
            .compactMap { $0["url"] as? String }
        precondition(
            derivedURLs.contains("https://liveplay.myqcloud.com/live/onlyflv.m3u8?txSecret=xyz&txTime=222"),
            "Should derive fallback m3u8 candidate when only FLV is supplied"
        )

        print("tencent-meeting-playback-tests=passed")
    }
}
