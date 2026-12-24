import AgentCore
import AppKit

/// Made-up data covering every state of the transcript, for looking at the design.
enum SampleSession {
    static let directory = "/Users/demo/Projects/Weather"

    private static let oldSource = """
    struct ForecastStore {
        private var cache: [String: Forecast] = [:]

        mutating func forecast(for city: String) async throws -> Forecast {
            let forecast = try await client.fetch(city)
            cache[city] = forecast
            return forecast
        }
    }
    """

    private static let newSource = """
    struct ForecastStore {
        private var cache: [String: Forecast] = [:]

        mutating func forecast(for city: String) async throws -> Forecast {
            if let cached = cache[city], !cached.isExpired {
                return cached
            }
            let forecast = try await client.fetch(city) // 过期后才重新请求，避免在列表滚动时反复访问网络接口
            cache[city] = forecast
            return forecast
        }
    }
    """

    static var edit: FileChange {
        .comparing(
            path: "\(directory)/Sources/Weather/Networking/Persistence/ForecastStore.swift",
            old: oldSource, new: newSource
        )
    }

    static var created: FileChange {
        .comparing(
            path: "\(directory)/Tests/WeatherTests/ForecastStoreTests.swift",
            old: nil, new: "import Testing\n@testable import Weather\n\n@Test func expiredEntriesAreFetchedAgain() async throws {}\n"
        )
    }

    static let answer = """
    缓存问题已经修好：`ForecastStore` 现在会先检查条目是否过期，改动在 [ForecastStore.swift](Sources/Weather/Networking/Persistence/ForecastStore.swift:5)。

    ## 改了什么

    1. 命中缓存且未过期时直接返回
       - 过期时间沿用 `Forecast.isExpired`
       - 嵌套列表用来检查缩进
    2. 新增了一个测试，见 `Tests/WeatherTests/ForecastStoreTests.swift:4`

    - [x] 修复重复请求
    - [x] 添加测试
    - [ ] 把过期时间做成可配置

    | 场景 | 修改前 | 修改后 | 请求次数 |
    | --- | :---: | --- | ---: |
    | 首次打开 | 请求网络 | 请求网络 | 1 |
    | 十分钟内再次打开 | 请求网络 | 读取缓存 | 0 |

    > 注意：缓存只在内存中，应用重启后会清空。

    ```swift
    if let cached = cache[city], !cached.isExpired {
        return cached  // 这一行很长很长很长很长很长很长很长很长很长很长很长很长很长很长很长很长很长很长很长很长很长
    }
    ```

    更多背景可以看 https://developer.apple.com/documentation/foundation/nscache 。
    """

    private static func agents(
        _ id: String, _ agents: [Subagent], title: String = "派出子 Agent", output: String? = nil
    ) -> TranscriptItem {
        Make.item(id, .tool(ToolCall(
            kind: .agent, name: "Task", title: title, output: output, status: .completed, subagents: agents
        )))
    }

    static func items(image: String) -> [TranscriptItem] {
        let now = Date()
        let longPrompt = "天气应用在列表里滚动时会反复请求网络，帮我查一下原因并修好。\n\n补充信息：\n" +
            (1...14).map { "\($0). 复现步骤第 \($0) 步" }.joined(separator: "\n")
        return [
            Make.item("u1", .user(UserMessage(text: longPrompt, attachments: [
                Attachment(kind: .image, name: "截图.png", path: image),
                Attachment(kind: .file, name: "network-log.txt", path: "\(directory)/network-log.txt"),
            ])), at: now.addingTimeInterval(-900)),
            Make.reasoning("r1", "**先定位缓存**\n\n看起来缓存写入了但从来没读取。"),
            Make.tool("t1", .search, "forecast(for", output: "Sources/Weather/ForecastStore.swift:4"),
            Make.tool("t2", .read, "\(directory)/Sources/Weather/Networking/Persistence/ForecastStore.swift"),
            Make.assistant("a0", "找到了：缓存只写不读。先改实现，再补一个测试。"),
            Make.item("p1", .plan(Plan(steps: [
                .init(title: "定位重复请求", status: .completed),
                .init(title: "读取缓存并处理过期", status: .completed),
                .init(title: "补充测试", status: .completed),
            ]))),
            Make.tool("t3", .edit, edit.path, changes: [edit]),
            Make.tool("t4", .edit, created.path, changes: [created]),
            Make.tool("t5", .command, "swift test --filter ForecastStoreTests",
                      output: "Building for debugging...\n✔ Test expiredEntriesAreFetchedAgain() passed\n", duration: 42_000),
            agents("s1", [
                Subagent(id: "docs", title: "在后台核对缓存过期策略的官方文档", role: "Explore", status: .running),
            ]),
            Make.item("n1", .notice(Notice(level: .info, text: "上下文已自动压缩"))),
            Make.assistant("a1", answer),
            Make.turnEnd("e1", ms: 84_000),

            Make.user("u2", "顺便把过期时间改成五分钟"),
            Make.tool("t6", .command, "xcodebuild -scheme Weather -destination 'platform=macOS,arch=arm64' build | tail -20",
                      status: .cancelled, duration: 12_000),
            Make.turnEnd("e2", .interrupted, ms: 12_000),

            Make.user("u3", "再试一次"),
            Make.item("n2", .notice(Notice(level: .error, text: "请求失败：账号的本周额度已用完，下周一 09:00 重置。"))),
            Make.turnEnd("e3", .failed),

            Make.user("u4", "现在继续"),
            Make.assistant("a2", "好的，我先确认现有的过期逻辑。"),
            Make.tool("t7", .web, "Swift Date timeIntervalSinceNow"),
            Make.tool("t8", .mcp, "docs.lookup", duration: 1_400),
            agents("t9", [
                Subagent(id: "calls", title: "检查所有调用 isExpired 的地方，并确认没有遗漏的边界情况", role: "Explore", status: .running),
                Subagent(id: "tests", title: "补充过期测试", role: "general-purpose", status: .completed),
                Subagent(id: "lint", title: "运行代码检查", status: .failed),
                Subagent(id: "old", title: "旧方案调研", role: "Plan", status: .cancelled),
            ], output: "4 agents started"),
            agents("w1", [Subagent(id: "tests", title: "补充过期测试", status: .completed)], title: "等待子 Agent"),
            Make.assistant("a3", "接下来修改并验证。"),
            Make.tool("t10", .command, "swift build", status: .failed, output: "error: missing argument\n"),
            Make.tool("t11", .command, "rm -rf .build", status: .declined),
            Make.tool("t12", .edit, edit.path, status: .awaitingApproval, changes: [edit]),
            Make.item("n3", .notice(Notice(level: .warning, text: "工作区有未提交的改动，建议先提交。"))),
            Make.tool("t13", .command, "swift test", status: .running, output: "Compiling Weather\n"),
            Make.reasoning("r2", "测试还在运行。\n\n等结果出来后**检查失败的用例**", streaming: true),
        ]
    }

    static func attachmentImage(in directory: URL) throws -> String {
        let image = NSImage(size: NSSize(width: 480, height: 320), flipped: false) { bounds in
            NSGradient(starting: .systemTeal, ending: .systemIndigo)?.draw(in: bounds, angle: 60)
            NSColor.white.withAlphaComponent(0.9).setFill()
            NSBezierPath(ovalIn: NSRect(x: 60, y: 170, width: 90, height: 90)).fill()
            NSBezierPath(roundedRect: NSRect(x: 40, y: 50, width: 400, height: 60), xRadius: 12, yRadius: 12).fill()
            return true
        }
        let file = directory.appending(path: "preview.png")
        let bitmap = NSBitmapImageRep(data: image.tiffRepresentation!)!
        try bitmap.representation(using: .png, properties: [:])!.write(to: file)
        return file.path(percentEncoded: false)
    }
}
