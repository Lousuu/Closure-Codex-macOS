import Foundation
import WebKit

final class PetAssets: NSObject, WKURLSchemeHandler {
    static let scheme = "closure-pet"
    static let host = "desktop"
    private let root: URL

    init(root: URL) { self.root = root.resolvingSymlinksInPath() }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url, url.host == Self.host,
              let path = url.path.removingPercentEncoding,
              url.scheme == Self.scheme, task.request.httpMethod == "GET" else {
            task.didFailWithError(URLError(.unsupportedURL))
            return
        }
        let file = root.appendingPathComponent(path == "/" ? "index.html" : path)
            .standardizedFileURL.resolvingSymlinksInPath()
        guard file.path.hasPrefix(root.path + "/"), let data = try? Data(contentsOf: file, options: .mappedIfSafe) else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let types = [
            "html": "text/html; charset=utf-8", "js": "text/javascript; charset=utf-8", "json": "application/json",
            "png": "image/png", "jpg": "image/jpeg", "ogg": "audio/ogg", "woff2": "font/woff2",
            "svg": "image/svg+xml", "atlas": "text/plain; charset=utf-8",
        ]
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
            "Content-Type": types[file.pathExtension] ?? "application/octet-stream",
            "Access-Control-Allow-Origin": "*",
            "X-Content-Type-Options": "nosniff",
        ])!
        task.didReceive(response)
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
}
