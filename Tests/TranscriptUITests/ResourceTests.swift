import AppKit
import Foundation
import Testing
@testable import TranscriptUI

/// A scratch directory that disappears with the value.
final class TemporaryDirectory {
    let url: URL

    var path: String { url.path(percentEncoded: false) }

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appending(path: "transcript-\(UUID().uuidString)", directoryHint: .isDirectory)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    @discardableResult
    func file(_ name: String, _ data: Data) throws -> String {
        let file = url.appending(path: name)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file)
        return file.path(percentEncoded: false)
    }

    func png(_ name: String) throws -> String {
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        return try file(name, try #require(bitmap.representation(using: .png, properties: [:])))
    }
}

@MainActor
@Suite struct ResourceTests {
    @Test func findsTheBundleInsideAPackagedApp() throws {
        let app = try TemporaryDirectory()
        try app.file("Contents/Resources/\(ResourceLocator.bundleName)/Web/index.html", Data())
        let resources = app.url.appending(path: "Contents/Resources", directoryHint: .isDirectory)
        // The order the app uses: Contents/Resources, then the bundle's own root.
        let found = try #require(ResourceLocator.webRoot(searching: [resources, app.url]))
        #expect(found.path(percentEncoded: false).hasSuffix("Contents/Resources/\(ResourceLocator.bundleName)/Web/"))
        #expect(ResourceLocator.webRoot(searching: [app.url]) == nil)
    }

    @Test func theBuiltBundleHoldsThePageAndItsScripts() throws {
        let root = try #require(ResourceLocator.webRoot)
        let index = try String(contentsOf: root.appending(path: "index.html"), encoding: .utf8)
        let references = index.matches(of: /(?:src|href)="([^"]+)"/).map { String($0.1) }
        #expect(references.count >= 9)
        for reference in references {
            let url = try #require(URL(string: "agentdesk-transcript://app/\(reference)"))
            let resource = try #require(PageResource.resolve(url, webRoot: root), "\(reference)")
            #expect(resource.read() != nil, "\(reference)")
        }
    }

    @Test(arguments: [
        "agentdesk-transcript://app/../Package.swift", "agentdesk-transcript://app/%2e%2e/%2e%2e/secret.js",
        "agentdesk-transcript://app/vendor/README.md", "agentdesk-transcript://file/etc/hosts",
        "agentdesk-transcript://file/tmp/a.html", "agentdesk-transcript://other/index.html",
        "https://app/index.html",
    ])
    func refusesEverythingElse(url: String) throws {
        let root = try #require(ResourceLocator.webRoot)
        #expect(PageResource.resolve(try #require(URL(string: url)), webRoot: root) == nil)
    }

    @Test func imagesAreLimitedToRegularFilesOfModestSize() throws {
        let directory = try TemporaryDirectory()
        func read(_ path: String) -> Data? {
            var components = URLComponents()
            components.scheme = ResourceScheme.name
            components.host = "file"
            components.path = path
            return components.url.flatMap { PageResource.resolve($0, webRoot: nil) }?.read()
        }
        let limit = PageResource.maximumImageBytes
        #expect(read(try directory.file("ok.jpg", Data(count: limit))) != nil)
        #expect(read(try directory.file("big.jpg", Data(count: limit + 1))) == nil)
        try FileManager.default.createDirectory(
            at: directory.url.appending(path: "folder.png"), withIntermediateDirectories: false
        )
        #expect(read(directory.path + "folder.png") == nil)
        #expect(read(directory.path + "missing.png") == nil)
    }
}
