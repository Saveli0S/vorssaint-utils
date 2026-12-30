// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import AppKit
import Foundation
import WebKit

final class NoHTTPRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum DevServerChecks {
    enum Health: Equatable {
        case checking, ready, untrustedCertificate, failed(String)

        var title: String {
            switch self {
            case .checking: return "Checking HTTP"
            case .ready: return "Ready"
            case .untrustedCertificate: return "TLS untrusted"
            case .failed: return "HTTP unavailable"
            }
        }
    }

    static func probe(_ url: URL, session: URLSession = .shared) async -> Health {
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 2.5)
        do {
            let (bytes, response) = try await session.bytes(for: request, delegate: NoHTTPRedirects())
            guard let http = response as? HTTPURLResponse else { return .failed("No HTTP response") }
            guard (200..<400).contains(http.statusCode) else { return .failed("HTTP \(http.statusCode)") }
            // Receive the headers and verify the connection without buffering the entire page.
            var stream = bytes.makeAsyncIterator()
            _ = try await stream.next()
            return .ready
        } catch let error as URLError where [.serverCertificateUntrusted, .serverCertificateHasUnknownRoot].contains(error.code) {
            return .untrustedCertificate
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    static func logTail(_ path: String) async -> String {
        await Task.detached {
            guard let file = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else { return "" }
            defer { try? file.close() }
            guard let length = try? file.seekToEnd() else { return "" }
            try? file.seek(toOffset: length > 8192 ? length - 8192 : 0)
            guard let data = try? file.read(upToCount: 8192) else { return "" }
            return String(decoding: data, as: UTF8.self).split(separator: "\n").suffix(8).joined(separator: "\n")
        }.value
    }
}

@MainActor final class ComparisonCapture: NSObject, WKNavigationDelegate {
    static let viewport = CGSize(width: 1280, height: 800)
    private let web: WKWebView
    private var continuation: CheckedContinuation<NSImage, Error>?
    private var timeout: Task<Void, Never>?
    private var source: URL?

    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        web = WKWebView(frame: CGRect(origin: .zero, size: Self.viewport), configuration: configuration)
        super.init()
        web.navigationDelegate = self
    }

    func capture(_ url: URL) async throws -> NSImage {
        source = url
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                if Task.isCancelled {
                    finish(.failure(CancellationError()))
                    return
                }
                web.load(URLRequest(url: url, timeoutInterval: 20))
                timeout = Task {
                    try? await Task.sleep(for: .seconds(20))
                    if !Task.isCancelled {
                        finish(.failure(RadioError("The comparison page did not finish loading.")))
                    }
                }
            }
        } onCancel: {
            Task { @MainActor in self.finish(.failure(CancellationError())) }
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard navigationAction.targetFrame?.isMainFrame == true else { return .allow }
        let target = navigationAction.request.url
        guard target?.host == source?.host, target?.port == source?.port, target?.scheme == source?.scheme else {
            finish(.failure(RadioError("The page redirected outside the local server. Try a route that opens directly.")))
            return .cancel
        }
        return .allow
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        if navigationResponse.isForMainFrame, let response = navigationResponse.response as? HTTPURLResponse,
           !(200..<300).contains(response.statusCode) {
            finish(.failure(RadioError("The comparison route returned HTTP \(response.statusCode).")))
            return .cancel
        }
        return .allow
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task {
            // Give the page a render pass after navigation before reading pixels.
            try? await Task.sleep(for: .milliseconds(450))
            guard continuation != nil else { return }
            let configuration = WKSnapshotConfiguration()
            configuration.rect = web.bounds
            configuration.snapshotWidth = NSNumber(value: Self.viewport.width)
            do {
                let image = try await web.takeSnapshot(configuration: configuration)
                finish(.success(image))
            } catch { finish(.failure(error)) }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finish(.failure(error))
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finish(.failure(error))
    }

    private func finish(_ result: Result<NSImage, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        timeout?.cancel()
        timeout = nil
        web.stopLoading()
        continuation.resume(with: result)
    }

    static func pair(before: NSImage, after: NSImage, base: String, branch: String) -> NSImage {
        let gap: CGFloat = 4
        let heading: CGFloat = 46
        let size = CGSize(width: viewport.width * 2 + gap, height: viewport.height + heading)
        return NSImage(size: size, flipped: false) { rect in
            NSColor(calibratedWhite: 0.09, alpha: 1).setFill()
            rect.fill()
            before.draw(in: CGRect(origin: .zero, size: viewport))
            after.draw(in: CGRect(origin: CGPoint(x: viewport.width + gap, y: 0), size: viewport))
            let style: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 18, weight: .semibold),
                                                       .foregroundColor: NSColor.white]
            ("Before · " + base).draw(at: CGPoint(x: 16, y: viewport.height + 13), withAttributes: style)
            ("After · " + branch).draw(at: CGPoint(x: viewport.width + gap + 16, y: viewport.height + 13), withAttributes: style)
            return true
        }
    }
}
