import AppKit
import Foundation
import SwiftUI
import WebKit

/// 覆盖 Content-Disposition: attachment（含可内联的 PDF/文本、隐藏 iframe、UTF-8 文件名）、
/// 策略切换 WebKitErrorDomain 102 不误报错误页、空下载标签清理与内联 PDF 慢页误报。
@main
struct TestAttachmentDownloadPolicy {
    @MainActor
    static func wait(_ label: String, timeout: TimeInterval = 10, until condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        precondition(condition(), "Timed out: \(label)")
    }

    @MainActor
    static func main() throws {
        _ = NSApplication.shared

        // 1. 纯逻辑单元测试
        precondition(BrowserTab.isAttachmentDisposition("attachment"))
        precondition(BrowserTab.isAttachmentDisposition("ATTACHMENT"))
        precondition(BrowserTab.isAttachmentDisposition("attachment;filename=26112000005659447726.pdf"))
        precondition(BrowserTab.isAttachmentDisposition("  Attachment ; filename*=UTF-8''%E5%8F%91%E7%A5%A8.pdf"))
        precondition(!BrowserTab.isAttachmentDisposition("inline; filename=\"attachment.pdf\""))
        precondition(!BrowserTab.isAttachmentDisposition("inline; filename=invoice.pdf"))
        precondition(!BrowserTab.isAttachmentDisposition(""))
        precondition(!BrowserTab.isAttachmentDisposition(nil))

        let sampleURL = URL(string: "http://fp.baiwang.com/format/d?d=fixture")!
        let attachmentPDF = HTTPURLResponse(
            url: sampleURL,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Content-Type": "application/pdf;charset=utf-8",
                "Content-Disposition": "attachment;filename=26112000005659447726.pdf"
            ]
        )!
        precondition(BrowserTab.shouldDownload(response: attachmentPDF, canShowMIMEType: true))

        let inlinePDF = HTTPURLResponse(
            url: sampleURL,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Content-Type": "application/pdf",
                "Content-Disposition": "inline; filename=\"attachment.pdf\""
            ]
        )!
        precondition(!BrowserTab.shouldDownload(response: inlinePDF, canShowMIMEType: true))
        precondition(BrowserTab.shouldDownload(response: inlinePDF, canShowMIMEType: false))

        let interrupted = NSError(domain: "WebKitErrorDomain", code: 102)
        let blocked = NSError(domain: "WebKitErrorDomain", code: 104)
        precondition(BrowserTab.isPolicyInterruptedError(interrupted))
        precondition(!BrowserTab.isPolicyInterruptedError(blocked))

        precondition(!BrowserTab.supportsSlowPageInspection(mimeType: "application/pdf"))
        precondition(!BrowserTab.supportsSlowPageInspection(mimeType: "image/png"))
        precondition(!BrowserTab.supportsSlowPageInspection(mimeType: "text/plain"))
        precondition(BrowserTab.supportsSlowPageInspection(mimeType: "text/html"))
        precondition(BrowserTab.supportsSlowPageInspection(mimeType: "application/xhtml+xml"))
        precondition(BrowserTab.supportsSlowPageInspection(mimeType: nil))

        // 2. 启动本地测试服务，模拟百望发票附件 PDF、UTF-8 隐藏 iframe 附件、内联 PDF
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = ["-u", "-c", """
        from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
        PDF = b'%PDF-1.4\\n1 0 obj<<>>endobj\\ntrailer<<>>\\n%%EOF\\n'
        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args): pass
            def do_GET(self):
                if self.path.startswith('/invoice-attachment'):
                    self.send_response(200)
                    self.send_header('Content-Type', 'application/pdf;charset=utf-8')
                    self.send_header('Content-Disposition', 'attachment;filename=26112000005659447726.pdf')
                    self.send_header('Content-Length', str(len(PDF)))
                    self.end_headers()
                    self.wfile.write(PDF)
                elif self.path.startswith('/iframe-attachment'):
                    self.send_response(200)
                    self.send_header('Content-Type', 'application/pdf')
                    self.send_header('Content-Disposition', "attachment; filename*=UTF-8''%E5%8F%91%E7%A5%A8.pdf")
                    self.send_header('Content-Length', str(len(PDF)))
                    self.end_headers()
                    self.wfile.write(PDF)
                elif self.path.startswith('/iframe-host'):
                    body = b'<html><title>Invoice Host</title><body><p>Ready</p><iframe src="/iframe-attachment"></iframe></body></html>'
                    self.send_response(200)
                    self.send_header('Content-Type', 'text/html;charset=utf-8')
                    self.send_header('Content-Length', str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                elif self.path.startswith('/inline-pdf'):
                    self.send_response(200)
                    self.send_header('Content-Type', 'application/pdf')
                    self.send_header('Content-Disposition', 'inline; filename="attachment.pdf"')
                    self.send_header('Content-Length', str(len(PDF)))
                    self.end_headers()
                    self.wfile.write(PDF)
                else:
                    body = b'<html><title>Origin Page</title><body><p>Origin content</p></body></html>'
                    self.send_response(200)
                    self.send_header('Content-Type', 'text/html;charset=utf-8')
                    self.send_header('Content-Length', str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
        server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        print(server.server_port, flush=True)
        server.serve_forever()
        """]
        let pipe = Pipe()
        server.standardOutput = pipe
        try server.run()
        defer { server.terminate() }
        let port = String(data: pipe.fileHandleForReading.availableData, encoding: .utf8)!
            .trimmingCharacters(in: .whitespacesAndNewlines)
        func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(port)\(path)")! }

        let downloadDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lemon-attachment-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: downloadDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: downloadDir) }

        BrowserTab.slowPageDelay = 0.25
        BrowserWindowState.completedDownloadToastDuration = 0.4

        // 场景 A：地址栏/外链新标签打开带 Content-Disposition: attachment 的 PDF
        let state = BrowserWindowState(isDemo: true, downloadsFolder: downloadDir)
        defer { state.handleWindowWillClose() }
        let originTab = state.tabs[0]
        originTab.load(url("/origin"))
        wait("origin page commits") { originTab.hasCommittedDocument && !originTab.isLoading }

        state.openInNewTab(url("/invoice-attachment"))
        wait("attachment PDF downloads and transient tab closes") {
            state.downloads.items.first?.state == .completed && state.tabs.count == 1
        }
        let downloadedInvoice = state.downloads.items.first!
        precondition(downloadedInvoice.filename == "26112000005659447726.pdf", downloadedInvoice.filename)
        guard case let .completedToast(toastItem) = state.downloadsPopoverMode else {
            preconditionFailure("Expected completed download toast popover after download finishes")
        }
        precondition(toastItem.id == downloadedInvoice.id && toastItem.filename == "26112000005659447726.pdf")
        // 渲染真实完成提示小弹窗视图，验证无布局异常
        let toastHost = NSHostingView(rootView: DownloadCompletedToastView(
            item: toastItem,
            onOpen: {},
            onReveal: {},
            onShowAll: {},
            onDismiss: {}
        ))
        toastHost.frame = NSRect(x: 0, y: 0, width: 320, height: 140)
        toastHost.layoutSubtreeIfNeeded()
        // 等待自动消失
        wait("completed download toast auto-dismisses") { state.downloadsPopoverMode == nil }

        precondition(state.closedTabs.isEmpty, "Transient download tab must not pollute closed tabs")
        precondition(state.selectedTabID == originTab.id, "Selection should return to previous tab")
        precondition(originTab.navigationError == nil)
        let invoiceBytes = try Data(contentsOf: downloadedInvoice.fileURL)
        precondition(String(data: invoiceBytes, encoding: .utf8)?.hasPrefix("%PDF-1.4") == true)

        // 场景 B：隐藏 iframe 触发带 UTF-8 filename* 的附件下载，宿主页面保持完整无报错且提示正确文件名
        originTab.load(url("/iframe-host"))
        wait("iframe attachment completes") {
            state.downloads.items.contains { $0.filename == "发票.pdf" && $0.state == .completed }
        }
        wait("iframe host finishes") { !originTab.isLoading && originTab.url?.path == "/iframe-host" }
        guard case let .completedToast(iframeToast) = state.downloadsPopoverMode else {
            preconditionFailure("Expected completed download toast for iframe attachment")
        }
        precondition(iframeToast.filename == "发票.pdf", iframeToast.filename)
        // 从完成小弹窗点工具栏下载按钮应切到完整下载面板并取消自动关闭
        state.toggleDownloadsPopover()
        precondition(state.downloadsPopoverMode == .panel)
        RunLoop.current.run(until: Date().addingTimeInterval(0.55))
        precondition(state.downloadsPopoverMode == .panel, "Full downloads panel must not auto-dismiss")
        precondition(originTab.navigationError == nil)
        precondition(state.tabs.count == 1)

        // 场景 C：已打开完整下载面板时同标签点击附件下载，不覆盖面板、不弹出“网页加载失败”
        let beforeCount = state.downloads.items.count
        originTab.webView?.load(URLRequest(url: url("/invoice-attachment?sameTab=1")))
        wait("same-tab attachment download completes") {
            state.downloads.items.count == beforeCount + 1 && state.downloads.items.first?.state == .completed
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))
        precondition(state.downloadsPopoverMode == .panel, "Open downloads panel must stay open when another download completes")
        state.dismissDownloadsPopover()
        precondition(state.downloadsPopoverMode == nil)
        precondition(originTab.navigationError == nil, "Policy-interrupted download must not show error overlay")
        precondition(originTab.slowPageNotice == nil, "Download must not trigger slow-page warning")
        precondition(originTab.url?.path == "/iframe-host", "Same-tab download must preserve committed page")

        // 场景 D：内联 PDF（Content-Disposition: inline; filename="attachment.pdf"）直接展示，不误下载也不误报慢页
        let countBeforeInline = state.downloads.items.count
        originTab.load(url("/inline-pdf"))
        wait("inline PDF finishes") { !originTab.isLoading && originTab.url?.path == "/inline-pdf" }
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        precondition(state.downloads.items.count == countBeforeInline, "Inline PDF must not trigger download")
        precondition(originTab.navigationError == nil)
        precondition(originTab.slowPageNotice == nil, "Inline PDF must not trigger false slow-page notice")

        // 场景 E：唯一空标签页直接打开附件链接（冷启动外部链接场景）→ 下载完成弹出小提示并退回起始页
        let singleState = BrowserWindowState(isDemo: true, downloadsFolder: downloadDir)
        defer { singleState.handleWindowWillClose() }
        singleState.tabs[0].load(url("/invoice-attachment?single=1"))
        wait("sole tab attachment download completes and resets") {
            singleState.downloads.items.first?.state == .completed && singleState.tabs[0].isStartPage
        }
        precondition(singleState.tabs.count == 1)
        precondition(singleState.tabs[0].url == nil)
        precondition(singleState.tabs[0].navigationError == nil)
        if case let .completedToast(singleToast) = singleState.downloadsPopoverMode {
            precondition(singleToast.filename.hasPrefix("26112000005659447726"))
        } else {
            preconditionFailure("Expected completed download toast on sole tab download")
        }

        print("attachment-download-policy-tests=passed")
    }
}
