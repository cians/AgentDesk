import Foundation
import UniformTypeIdentifiers
import WebKit

/// Finds the page's files.
enum ResourceLocator {
    static let bundleName = "AgentDesk_TranscriptUI.bundle"

    /// The `Web` directory of the first resource bundle found in `directories`.
    static func webRoot(searching directories: [URL]) -> URL? {
        directories
            .map { $0.appending(path: bundleName).appending(path: "Web", directoryHint: .isDirectory) }
            .first { FileManager.default.fileExists(atPath: $0.appending(path: "index.html").path(percentEncoded: false)) }
    }

    static var webRoot: URL? {
        // The app bundle keeps resource bundles in Contents/Resources, where SwiftPM's generated
        // `Bundle.module` does not look; `swift run` and tests rely on it.
        if let found = webRoot(searching: [Bundle.main.resourceURL, Bundle.main.bundleURL].compactMap(\.self)) {
            return found
        }
        // `Bundle.module` traps when its bundle is missing, which must not happen to the shipped app.
        guard Bundle.main.bundleURL.pathExtension != "app" else { return nil }
        return Bundle.module.url(forResource: "Web", withExtension: nil)
    }
}

/// A file the page may load: its own resources, or a local image the transcript refers to.
struct PageResource: Sendable {
    var file: URL
    var mimeType: String
    var maximumBytes: Int
    /// Response headers beyond the content type.
    var headers: [String: String] = [:]

    static let maximumImageBytes = 20 * 1024 * 1024

    private static let pageTypes = ["html": "text/html", "css": "text/css", "js": "text/javascript"]

    /// `agentdesk-transcript://app/<resource>` or `agentdesk-transcript://file/<absolute path>`.
    static func resolve(_ url: URL, webRoot: URL?) -> PageResource? {
        guard url.scheme == ResourceScheme.name else { return nil }
        let path = url.path(percentEncoded: false)
        guard path.hasPrefix("/"), !path.contains("\0") else { return nil }
        switch url.host() {
        case "app":
            guard let webRoot else { return nil }
            let root = webRoot.standardizedFileURL.path(percentEncoded: false)
            let file = webRoot.appending(path: String(path.dropFirst())).standardizedFileURL
            guard file.path(percentEncoded: false).hasPrefix(root.hasSuffix("/") ? root : root + "/"),
                  let type = pageTypes[file.pathExtension]
            else { return nil }
            return PageResource(file: file, mimeType: "\(type); charset=utf-8", maximumBytes: .max)
        case "file":
            let file = URL(filePath: path).resolvingSymlinksInPath()
            guard let type = UTType(filenameExtension: file.pathExtension), type.conforms(to: .image),
                  let mimeType = type.preferredMIMEType
            else { return nil }
            // An SVG is inert inside <img>; the policy also keeps it inert if it were ever opened.
            return PageResource(
                file: file, mimeType: mimeType, maximumBytes: maximumImageBytes,
                headers: ["Content-Security-Policy": "default-src 'none'; style-src 'unsafe-inline'; sandbox"]
            )
        default:
            return nil
        }
    }

    /// `nil` for anything but a regular file within the size limit.
    func read() -> Data? {
        guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize, size <= maximumBytes
        else { return nil }
        return try? Data(contentsOf: file)
    }
}

/// Serves `PageResource`s to the web view.
final class ResourceScheme: NSObject, WKURLSchemeHandler {
    nonisolated static let name = "agentdesk-transcript"
    static let indexURL = URL(string: "\(name)://app/index.html")!
    static let documentURL = URL(string: "\(name)://app/document.html")!

    private let webRoot: URL?
    /// Requests still wanted. WebKit forbids answering a task it has stopped.
    private var active: [ObjectIdentifier: Task<Void, Never>] = [:]

    init(webRoot: URL?) {
        self.webRoot = webRoot
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url, let resource = PageResource.resolve(url, webRoot: webRoot) else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let key = ObjectIdentifier(task)
        active[key] = Task {
            // Images can be large; read them away from the main thread.
            let data = await Task.detached { resource.read() }.value
            guard !Task.isCancelled else { return }
            active[key] = nil
            var headers = resource.headers
            headers["Content-Type"] = resource.mimeType
            headers["X-Content-Type-Options"] = "nosniff"
            headers["Cache-Control"] = "no-store"
            guard let data,
                  let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)
            else {
                task.didFailWithError(URLError(.fileDoesNotExist))
                return
            }
            task.didReceive(response)
            task.didReceive(data)
            task.didFinish()
        }
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        active.removeValue(forKey: ObjectIdentifier(task))?.cancel()
    }
}
