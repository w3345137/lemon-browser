import Foundation
import WebKit

/// 腾讯会议直播兼容与低功耗桥接：
/// 1. 网页播放时提供 Chrome 兼容 UA 以启用页面自带恢复状态机；
/// 2. 仅在缓冲/卡顿恢复窗口（waiting/stalled）维持轻量进程活动，不再全程占用 latencyCritical；
/// 3. 被动观测页面接口（query_live_stream / 回放接口）、TCPlayer 配置与网络请求中的
///    HLS（.m3u8）/ MP4 流地址，即使网页端默认优先走 FLV 也能拿到原生可播流，供用户一键切换至原生 AVPlayer；
/// 4. 捕获用户已手动输入并通过校验的“直播密码”，按直播间 ID 记忆，刷新或重新拉流时自动回填。
enum TencentMeetingPlaybackBridge {
    static let handlerName = "lemonTencentMeetingLive"

    static func isLivePage(_ url: URL?) -> Bool {
        guard let url,
              url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "meeting.tencent.com"
        else { return false }

        let path = url.path.lowercased()
        return path == "/live" || path.hasPrefix("/live/")
    }

    /// 提取腾讯会议直播间的唯一标识，用于按场次隔离已记住的会议密码。
    /// 支持 `/live/<id>`、`/live/<id>/...` 以及 `/live?meeting=<id>` / `meeting_id=<id>`。
    static func liveRoomKey(for url: URL?) -> String? {
        guard isLivePage(url), let url else { return nil }
        let components = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
        if components.count >= 2, components[0].lowercased() == "live" {
            let roomID = components[1].trimmingCharacters(in: .whitespacesAndNewlines)
            if !roomID.isEmpty {
                return "meeting.tencent.com/live/\(roomID.lowercased())"
            }
        }
        if let queryItems = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems {
            for name in ["meeting", "meeting_id", "meetingId", "id"] {
                if let value = queryItems.first(where: { $0.name == name })?.value?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                   !value.isEmpty {
                    return "meeting.tencent.com/live/\(value.lowercased())"
                }
            }
        }
        return nil
    }

    /// 校验从页面观测到的原生可播地址：只接受 https 协议且路径为 `.m3u8` 或 `.mp4` 的有效 URL。
    static func validatedHLSStreamURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty
        else { return nil }
        let lowerPath = url.path.lowercased()
        guard lowerPath.hasSuffix(".m3u8")
                || lowerPath.contains(".m3u8")
                || lowerPath.hasSuffix(".mp4")
        else { return nil }
        return url
    }

    /// 使用本机 Chrome 的主版本可减少站点风控误判；未安装 Chrome 时使用稳定的
    /// Chromium UA 形态。实际媒体能力仍由 WKWebView 的 MediaSource 探测决定。
    static let chromeCompatibleUserAgent: String = {
        let chromeURL = URL(fileURLWithPath: "/Applications/Google Chrome.app", isDirectory: true)
        let installedVersion = Bundle(url: chromeURL)?
            .object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let version = installedVersion.flatMap(normalizedChromeVersion) ?? "140.0.0.0"
        return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
            + "AppleWebKit/537.36 (KHTML, like Gecko) "
            + "Chrome/\(version) Safari/537.36"
    }()

    private static func normalizedChromeVersion(_ value: String) -> String? {
        let parts = value.split(separator: ".")
        guard let major = parts.first,
              !major.isEmpty,
              major.allSatisfy(\.isNumber)
        else { return nil }
        return "\(major).0.0.0"
    }

    /// 仅在缓冲/卡顿恢复阶段（waiting / stalled）维持轻量进程活动；
    /// 正常播放期间依赖系统媒体管线即可，避免无谓拉高 CPU 与功耗。
    static func keepsProcessActive(phase: String) -> Bool {
        switch phase {
        case "waiting", "stalled":
            return true
        default:
            return false
        }
    }

    static let userScript = WKUserScript(
        source: #"""
        (() => {
          if (location.protocol !== 'https:' ||
              location.hostname.toLowerCase() !== 'meeting.tencent.com' ||
              !/^\/live(?:\/|$)/i.test(location.pathname)) return;
          if (window.__lemonTencentMeetingLiveInstalled) return;
          window.__lemonTencentMeetingLiveInstalled = true;

          const post = (payload) => {
            try {
              window.webkit.messageHandlers.lemonTencentMeetingLive.postMessage(payload);
            } catch (_) {}
          };

          // --- 1. 原生可播流地址（.m3u8 / .mp4）被动观测 ---
          const reportedStreams = new Set();
          const normalizeHttpsURL = (raw) => {
            if (!raw || typeof raw !== 'string') return '';
            let s = raw.trim();
            if (!s) return '';
            if (s.startsWith('//')) s = 'https:' + s;
            else if (/^http:\/\//i.test(s)) s = s.replace(/^http:\/\//i, 'https://');
            try {
              const resolved = new URL(s, location.href);
              if (resolved.protocol !== 'https:') return '';
              return resolved.href;
            } catch (_) {
              return '';
            }
          };

          const reportStreamCandidate = (raw, priority = 'explicit') => {
            if (!raw || typeof raw !== 'string') return false;
            if (!/\.(?:m3u8|mp4)(?:$|\?|#)/i.test(raw)) return false;
            const href = normalizeHttpsURL(raw);
            if (!href || reportedStreams.has(href)) return false;
            reportedStreams.add(href);
            post({
              type: 'streamURL',
              url: href,
              priority,
              title: document.title || ''
            });
            return true;
          };

          const extractStreamsFromList = (list) => {
            const items = Array.isArray(list) ? list : (typeof list === 'string' ? [list] : []);
            let foundExplicit = false;
            const flvFallbacks = [];
            for (const entry of items) {
              const raw = typeof entry === 'string'
                ? entry
                : (entry && typeof entry.src === 'string' ? entry.src : (entry && typeof entry.replay_url_long === 'string' ? entry.replay_url_long : ''));
              if (!raw) continue;
              if (/\.(?:m3u8|mp4)(?:$|\?|#)/i.test(raw)) {
                if (reportStreamCandidate(raw, 'explicit')) foundExplicit = true;
              } else if (/\.flv(?:$|\?|#)/i.test(raw)) {
                const derived = raw.replace(/\.flv(?=$|\?|#)/i, '.m3u8');
                if (derived !== raw) flvFallbacks.push(derived);
              }
            }
            if (!foundExplicit) {
              for (const derived of flvFallbacks) {
                reportStreamCandidate(derived, 'derived');
              }
            }
          };

          const inspectAPIResponse = (reqURL, text) => {
            if (!reqURL || !text || typeof text !== 'string') return;
            if (!/query_live_stream|query_meeting_room_live_replay_info/i.test(reqURL)) return;
            try {
              const json = JSON.parse(text);
              if (!json || typeof json !== 'object') return;
              const code = Number(json.code);
              if (/query_live_stream/i.test(reqURL)) {
                if (code === 0 || code === -80001) {
                  confirmPendingPasswordIfNeeded();
                } else if ((code === -80000 || code === -80002 || code === -20000) && pendingSubmittedPassword) {
                  pendingSubmittedPassword = '';
                  autoFillHalted = true;
                  post({ type: 'passwordRejected', reason: '密码错误' });
                }
                if (json.data && json.data.live_url) {
                  extractStreamsFromList(json.data.live_url);
                }
              }
              if (/query_meeting_room_live_replay_info/i.test(reqURL) && Array.isArray(json.live_replay_info)) {
                extractStreamsFromList(json.live_replay_info);
              }
            } catch (_) {}
          };

          // 监听 XHR（axios 使用 XHR 调用 query_live_stream，TCPlayer/HLS.js 也用 XHR）
          try {
            const origOpen = XMLHttpRequest.prototype.open;
            const origSend = XMLHttpRequest.prototype.send;
            if (typeof origOpen === 'function' && typeof origSend === 'function') {
              XMLHttpRequest.prototype.open = function(method, url) {
                try {
                  const target = typeof url === 'string'
                    ? url
                    : (url && typeof url.href === 'string' ? url.href : '');
                  this.__lemonReqURL = target;
                  if (target) reportStreamCandidate(target, 'explicit');
                } catch (_) {}
                return origOpen.apply(this, arguments);
              };
              XMLHttpRequest.prototype.send = function() {
                try {
                  const reqURL = this.__lemonReqURL || '';
                  if (/query_live_stream|query_meeting_room_live_replay_info/i.test(reqURL)) {
                    this.addEventListener('load', function() {
                      try {
                        if (this.responseType === '' || this.responseType === 'text') {
                          inspectAPIResponse(reqURL, this.responseText);
                        } else if (this.responseType === 'json' && this.response) {
                          inspectAPIResponse(reqURL, JSON.stringify(this.response));
                        }
                      } catch (_) {}
                    });
                  }
                } catch (_) {}
                return origSend.apply(this, arguments);
              };
            }
          } catch (_) {}

          // 监听 fetch
          try {
            const origFetch = window.fetch;
            if (typeof origFetch === 'function') {
              window.fetch = function(input) {
                let target = '';
                try {
                  target = typeof input === 'string'
                    ? input
                    : (input && typeof input.url === 'string' ? input.url : '');
                  if (target) reportStreamCandidate(target, 'explicit');
                } catch (_) {}
                const promise = origFetch.apply(this, arguments);
                if (target && /query_live_stream|query_meeting_room_live_replay_info/i.test(target) && promise && typeof promise.then === 'function') {
                  promise.then((res) => {
                    try {
                      if (res && typeof res.clone === 'function') {
                        res.clone().text().then((txt) => inspectAPIResponse(target, txt)).catch(() => {});
                      }
                    } catch (_) {}
                  }).catch(() => {});
                }
                return promise;
              };
            }
          } catch (_) {}

          // 监听 window.TCPlayer 构造参数（即使 TCPlayer 默认选中 FLV，options.sources 里也有完整源列表）
          try {
            let realTCPlayer = window.TCPlayer;
            const wrapTCPlayer = (fn) => {
              if (typeof fn !== 'function' || fn.__lemonWrapped) return fn;
              const wrapped = function(el, options, cb) {
                try {
                  if (options && typeof options === 'object') {
                    if (options.sources) extractStreamsFromList(options.sources);
                    if (typeof options.m3u8 === 'string') reportStreamCandidate(options.m3u8, 'explicit');
                    if (typeof options.file === 'string') reportStreamCandidate(options.file, 'explicit');
                  }
                } catch (_) {}
                return fn.apply(this, arguments);
              };
              try { Object.setPrototypeOf(wrapped, fn); } catch (_) {}
              try {
                for (const key of Object.getOwnPropertyNames(fn)) {
                  if (key === 'length' || key === 'name' || key === 'prototype') continue;
                  try {
                    const desc = Object.getOwnPropertyDescriptor(fn, key);
                    if (desc) Object.defineProperty(wrapped, key, desc);
                  } catch (_) {}
                }
                wrapped.prototype = fn.prototype;
              } catch (_) {}
              wrapped.__lemonWrapped = true;
              return wrapped;
            };
            if (typeof realTCPlayer === 'function') {
              realTCPlayer = wrapTCPlayer(realTCPlayer);
            }
            Object.defineProperty(window, 'TCPlayer', {
              configurable: true,
              enumerable: true,
              get() { return realTCPlayer; },
              set(v) { realTCPlayer = wrapTCPlayer(v); }
            });
          } catch (_) {}

          const scanPerformanceResources = () => {
            try {
              if (!window.performance || !performance.getEntriesByType) return;
              const entries = performance.getEntriesByType('resource');
              for (let i = 0; i < entries.length; i += 1) {
                const name = entries[i] && entries[i].name;
                if (typeof name === 'string') reportStreamCandidate(name, 'explicit');
              }
            } catch (_) {}
          };

          // --- 2. 媒体阶段上报（低功耗状态机） ---
          let lastPhase = '';
          let lastMode = '';
          let waitingSince = 0;
          const send = (phase, media) => {
            let mode = 'unknown';
            try {
              const source = String(media && (media.currentSrc || media.src) || '');
              reportStreamCandidate(source, 'explicit');
              if (source.startsWith('blob:') && window.MediaSource) mode = 'hlsjs-mse';
              else if (/\.m3u8(?:$|\?)/i.test(source)) mode = 'native-hls';
              else if (window.Hls && window.Hls.isSupported && window.Hls.isSupported()) mode = 'hlsjs-ready';
            } catch (_) {}
            if (phase === lastPhase && mode === lastMode) return;
            lastPhase = phase;
            lastMode = mode;
            post({
              type: 'mediaPhase',
              phase,
              mode,
              waitingMilliseconds: waitingSince ? Date.now() - waitingSince : 0
            });
          };

          const onMediaEvent = (event) => {
            const media = event.target;
            if (!(media instanceof HTMLMediaElement)) return;
            switch (event.type) {
              case 'waiting':
              case 'stalled':
                if (!waitingSince) waitingSince = Date.now();
                send(event.type, media);
                break;
              case 'playing':
                waitingSince = 0;
                scanPerformanceResources();
                confirmPendingPasswordIfNeeded();
                send('playing', media);
                break;
              case 'play':
                scanPerformanceResources();
                send('play', media);
                break;
              case 'pause':
              case 'ended':
              case 'error':
                waitingSince = 0;
                send(event.type, media);
                break;
            }
          };
          for (const type of ['play', 'playing', 'waiting', 'stalled', 'pause', 'ended', 'error']) {
            document.addEventListener(type, onMediaEvent, true);
          }
          addEventListener('pagehide', () => send('pagehide', document.querySelector('video,audio')));

          // --- 3. 直播密码弹窗捕获与单次受控自动回填 ---
          const valueDescriptor = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value');
          const valueSetter = valueDescriptor && valueDescriptor.set;
          const valueGetter = valueDescriptor && valueDescriptor.get;
          const readInputValue = (input) => {
            try { return valueGetter ? String(valueGetter.call(input) || '') : String(input.value || ''); }
            catch (_) { return String(input && input.value || ''); }
          };
          const writeInputValue = (input, value) => {
            const tracker = input && input._valueTracker;
            if (tracker && typeof tracker.setValue === 'function') {
              tracker.setValue('');
            }
            if (valueSetter) valueSetter.call(input, value);
            else input.value = value;
            input.dispatchEvent(new Event('input', { bubbles: true }));
            input.dispatchEvent(new Event('change', { bubbles: true }));
          };

          const isVisibleElement = (el) => {
            if (!el || !(el instanceof Element)) return false;
            if (el.hasAttribute('hidden')) return false;
            const style = window.getComputedStyle(el);
            if (!style || style.display === 'none' || style.visibility === 'hidden' || Number(style.opacity) === 0) {
              return false;
            }
            const rect = el.getBoundingClientRect();
            return rect.width > 0 && rect.height > 0;
          };

          const findPasswordModal = () => {
            const inputs = Array.from(document.querySelectorAll('input')).filter(isVisibleElement);
            for (const input of inputs) {
              const type = (input.type || '').toLowerCase();
              const placeholder = (input.placeholder || '').toLowerCase();
              const isLivePwdInput =
                (type === 'password' && (/密码|password/.test(placeholder) || input.maxLength === 6 || inputs.length === 1))
                || /直播密码|数字密码|会议密码|观看密码|4-6位/.test(placeholder);
              if (!isLivePwdInput) continue;

              // 向上找包含“确定”按钮的弹窗容器，并确认没有用户名输入框。
              let container = input.parentElement;
              let submitButton = null;
              for (let depth = 0; depth < 7 && container; depth += 1) {
                const containerInputs = Array.from(container.querySelectorAll('input')).filter(isVisibleElement);
                const hasOtherTextField = containerInputs.some((other) => other !== input);
                if (!hasOtherTextField) {
                  const candidates = Array.from(
                    container.querySelectorAll('button, [role="button"], a, div, span')
                  ).filter((el) => {
                    if (!isVisibleElement(el)) return false;
                    if (el.children.length > 2) return false;
                    const txt = (el.textContent || '').trim();
                    return /^(确定|确认|进入|提交)$/.test(txt);
                  });
                  if (candidates.length > 0) {
                    submitButton = candidates[candidates.length - 1];
                    break;
                  }
                }
                container = container.parentElement;
              }
              if (container && submitButton) {
                return { input, submitButton, container };
              }
            }
            return null;
          };

          const modalErrorText = (container) => {
            if (!container) return '';
            const text = (container.innerText || container.textContent || '').trim();
            if (/尝试过于频繁/.test(text)) return '尝试过于频繁';
            if (/密码错误|口令错误|密码不正确/.test(text)) return '密码错误';
            return '';
          };

          let pendingSubmittedPassword = '';
          let confirmTimer = null;
          let promptVisibleNotified = false;
          let autoFillAttempted = false;
          let autoFillHalted = false;

          const confirmPendingPasswordIfNeeded = () => {
            if (!pendingSubmittedPassword) return;
            const modal = findPasswordModal();
            if (modal && modalErrorText(modal.container)) return;
            const confirmed = pendingSubmittedPassword;
            pendingSubmittedPassword = '';
            if (confirmTimer) {
              clearTimeout(confirmTimer);
              confirmTimer = null;
            }
            post({ type: 'passwordConfirmed', password: confirmed });
          };

          const recordSubmission = (password, isManual) => {
            if (!password || password.length < 1) return;
            pendingSubmittedPassword = password;
            if (isManual) {
              autoFillHalted = false;
              post({ type: 'passwordSubmitted', password });
            }
            if (confirmTimer) clearTimeout(confirmTimer);
            confirmTimer = setTimeout(() => {
              confirmTimer = null;
              const modal = findPasswordModal();
              if (!modal) {
                confirmPendingPasswordIfNeeded();
              } else {
                const err = modalErrorText(modal.container);
                if (err) {
                  pendingSubmittedPassword = '';
                  autoFillHalted = true;
                  post({ type: 'passwordRejected', reason: err });
                }
              }
            }, 900);
          };

          document.addEventListener('click', (event) => {
            const modal = findPasswordModal();
            if (!modal) return;
            const target = event.target instanceof Element ? event.target : null;
            if (!target) return;
            if (target === modal.submitButton || modal.submitButton.contains(target)) {
              const value = readInputValue(modal.input).trim();
              if (value) recordSubmission(value, event.isTrusted !== false);
            }
          }, true);

          document.addEventListener('keydown', (event) => {
            if (event.key !== 'Enter' || event.isComposing || event.keyCode === 229) return;
            const modal = findPasswordModal();
            if (!modal || event.target !== modal.input) return;
            const value = readInputValue(modal.input).trim();
            if (value) recordSubmission(value, event.isTrusted !== false);
          }, true);

          const inspectModalState = () => {
            const modal = findPasswordModal();
            if (modal) {
              const err = modalErrorText(modal.container);
              if (err) {
                if (pendingSubmittedPassword || !autoFillHalted) {
                  pendingSubmittedPassword = '';
                  autoFillHalted = true;
                  post({ type: 'passwordRejected', reason: err });
                }
                return;
              }
              if (!promptVisibleNotified && !autoFillAttempted && !autoFillHalted) {
                promptVisibleNotified = true;
                post({ type: 'passwordPromptVisible' });
              }
            } else {
              promptVisibleNotified = false;
              if (pendingSubmittedPassword) {
                confirmPendingPasswordIfNeeded();
              }
            }
          };

          window.__lemonFillTencentLivePassword = (savedPassword) => {
            if (autoFillAttempted || autoFillHalted) return false;
            if (typeof savedPassword !== 'string' || !savedPassword) return false;
            const modal = findPasswordModal();
            if (!modal) return false;
            if (modalErrorText(modal.container)) {
              autoFillHalted = true;
              return false;
            }
            // 不覆盖用户已经开始输入的内容。
            if (readInputValue(modal.input).trim().length > 0) return false;
            autoFillAttempted = true;
            writeInputValue(modal.input, savedPassword);
            let attempts = 0;
            const tryClickSubmit = () => {
              const fresh = findPasswordModal();
              if (!fresh || autoFillHalted) return;
              const err = modalErrorText(fresh.container);
              if (err) {
                autoFillHalted = true;
                post({ type: 'passwordRejected', reason: err });
                return;
              }
              const btn = fresh.submitButton;
              const isDisabled = !!btn.disabled || /\bdisabled\b/i.test(String(btn.className || ''));
              if (isDisabled && attempts < 24) {
                attempts += 1;
                setTimeout(tryClickSubmit, 50);
                return;
              }
              recordSubmission(savedPassword, false);
              btn.click();
              post({ type: 'passwordAutoFilled' });
            };
            setTimeout(tryClickSubmit, 60);
            return true;
          };

          const startObserver = () => {
            if (!document.documentElement) return;
            let modalCheckTimer = null;
            const scheduleModalCheck = () => {
              if (modalCheckTimer !== null) return;
              modalCheckTimer = setTimeout(() => {
                modalCheckTimer = null;
                inspectModalState();
              }, 120);
            };
            new MutationObserver(scheduleModalCheck).observe(document.documentElement, {
              subtree: true,
              childList: true,
              attributes: true,
              attributeFilter: ['style', 'class', 'hidden', 'disabled']
            });
            scheduleModalCheck();
          };
          if (document.documentElement) startObserver();
          else document.addEventListener('DOMContentLoaded', startObserver, { once: true });

          // TCPlayer/HLS.js 异步加载后再上报一次真实技术栈与流地址，
          // 便于本地诊断确认兼容路径，不修改播放器实例。
          let probes = 0;
          const probe = setInterval(() => {
            scanPerformanceResources();
            inspectModalState();
            const media = document.querySelector('video,audio');
            if (media) send(media.paused ? 'ready' : 'playing', media);
            probes += 1;
            if (probes >= 30 || (media && String(media.currentSrc || '').startsWith('blob:') && reportedStreams.size > 0)) {
              clearInterval(probe);
            }
          }, 500);
        })();
        """#,
        injectionTime: .atDocumentStart,
        forMainFrameOnly: true,
        in: .page
    )
}
