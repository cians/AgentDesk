import AppKit
import Testing
@testable import TranscriptUI

/// Not a test of behaviour: writes screenshots of the sample session for a human to look at.
///
///     AGENTDESK_PREVIEW=/some/directory swift test --filter PreviewTests
@MainActor
@Suite(.serialized)
struct PreviewTests {
    nonisolated private static let output = ProcessInfo.processInfo.environment["AGENTDESK_PREVIEW"]

    @Test(.enabled(if: output != nil), arguments: ["light", "dark"], [760, 1100, 480, 420, 320])
    func screenshots(appearance: String, width: Int) async throws {
        let directory = URL(filePath: try #require(Self.output), directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let harness = Harness(width: CGFloat(width), height: 900)
        harness.window.appearance = NSAppearance(named: appearance == "dark" ? .darkAqua : .aqua)
        let image = try SampleSession.attachmentImage(in: directory)
        try await harness.show(
            SampleSession.items(image: image), directory: SampleSession.directory,
            runningSince: Date().addingTimeInterval(-73)
        )
        try await save(harness, "\(appearance)-\(width)-collapsed", appearance: appearance, in: directory)

        // Open one of everything.
        try await harness.click("[data-toggle='turn:u1']")
        try await harness.run(
            "document.querySelectorAll('[data-toggle^=\\'group:\\'][aria-expanded=false]').forEach(e => e.click())"
        )
        for key in ["tool:t3", "tool:t5", "tool:t10", "reason:r1", "reason:r2", "user:u1"] {
            try await harness.click("[data-toggle='\(key)']")
        }
        try await harness.click("[data-toggle^='file:u1:']")
        try await save(harness, "\(appearance)-\(width)-expanded", appearance: appearance, in: directory)
    }

    /// States that only exist in a viewport: hover actions, the jump button, streaming and the overlay.
    @Test(.enabled(if: output != nil), arguments: ["light", "dark"])
    func viewport(appearance: String) async throws {
        let directory = URL(filePath: try #require(Self.output), directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let harness = Harness(width: 760, height: 620)
        harness.window.appearance = NSAppearance(named: appearance == "dark" ? .darkAqua : .aqua)
        let image = try SampleSession.attachmentImage(in: directory)
        try await harness.show(
            SampleSession.items(image: image) + [
                Make.assistant("s", "正在整理结果：\n\n```swift\nlet cache = NSCache<NSString, Forecast>()\n```\n\n| 场景 | 次数 |", streaming: true)
            ],
            directory: SampleSession.directory, runningSince: Date()
        )
        try await capture(harness, "\(appearance)-760-streaming", appearance: appearance, in: directory)

        try await harness.run(
            "scrollTo(0, 0); document.querySelectorAll('.actions').forEach(e => { e.style.transition = 'none'; e.style.opacity = 1 })"
        )
        try await harness.wait("the jump button") { try await harness.count("#jump:not([hidden])") == 1 }
        try await capture(harness, "\(appearance)-760-scrolled-up", appearance: appearance, in: directory)

        try await harness.run("document.querySelector('[data-key=\\'item:a3\\']').scrollIntoView({block: 'center'})")
        try await capture(harness, "\(appearance)-760-hover-actions", appearance: appearance, in: directory)

        try await harness.click(".thumb")
        try await capture(harness, "\(appearance)-760-lightbox", appearance: appearance, in: directory)
    }

    /// The whole transcript, over the colour the native window would show through it.
    private func save(_ harness: Harness, _ name: String, appearance: String, in directory: URL) async throws {
        try await harness.settle()
        let height: Double = try await harness.js("return document.getElementById('transcript').offsetHeight")
        let width = harness.webView.frame.width
        harness.window.setContentSize(NSSize(width: width, height: max(height, 200)))
        harness.webView.frame = NSRect(x: 0, y: 0, width: width, height: max(height, 200))
        try await capture(harness, name, appearance: appearance, in: directory)
        harness.window.setContentSize(NSSize(width: width, height: 900))
    }

    private func capture(_ harness: Harness, _ name: String, appearance: String, in directory: URL) async throws {
        try await Task.sleep(for: .milliseconds(400))
        let snapshot = try #require(await harness.controller.snapshot())
        let background = appearance == "dark"
            ? NSColor(srgbRed: 0.11, green: 0.11, blue: 0.118, alpha: 1) : .white
        let flattened = NSImage(size: snapshot.size, flipped: false) { bounds in
            background.setFill()
            bounds.fill()
            snapshot.draw(in: bounds)
            return true
        }
        let bitmap = try #require(flattened.tiffRepresentation.flatMap(NSBitmapImageRep.init))
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: directory.appending(path: "\(name).png"))
    }
}
