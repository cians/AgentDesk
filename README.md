# AgentDesk

把 Claude Code、Codex、Antigravity 和第三方大模型 API 放进同一个 macOS 窗口：
在一个菜单里选择任意家族的模型，在一个侧栏里浏览所有会话。

![会话与子 Agent 侧栏](docs/images/conversation.png)
![新建会话与模型选择器](docs/images/new-session.png)

## 功能

- **一个模型选择器**：Claude、GPT、Gemini 和自定义接口的模型并列，可以调节推理强度。
  会话开始后固定在所属客户端内，只能切换该客户端自己的模型；换家族请新建会话。
- **一个侧栏**：读取各客户端已有的会话（包括在终端、桌面应用里创建的），按项目目录分组，
  没有目录的会话单独一组。支持搜索、置顶、重命名、归档。
- **完整的会话体验**：流式输出、思考过程、工具调用、代码差异、审批、计划确认、提问、中断、
  排队发送、图片与文件附件、斜杠命令。
- **随时换地方继续**：同一个会话可以在 AgentDesk、终端和各客户端自己的应用之间来回切换。切到会话、
  回到应用和发送消息时，AgentDesk 会读入别处新增的内容。见下方「在别处继续会话」。
- **文件预览**：点击会话里的文件，在右侧栏查看 Markdown、代码、HTML、PDF、图片和 Office 文档。
- **图片预览**：回答里提到或生成的本地图片在下方显示缩略图，点击放大，←、→ 切换；输入框里的附件点击即可预览。
- **子 Agent**：AI 派出的子 Agent 会列在会话里，点击后在右侧栏查看它的完整过程，运行中也能看。
- **上下文与用量**：输入框旁的圆环显示上下文占用，点击查看分类明细和各项限额的剩余量、重置时间。
- **第三方 API**：支持 OpenAI Chat Completions、OpenAI Responses、Anthropic Messages 三种接口，
  内置读写文件和运行命令的 Agent 循环。API Key 只保存在 macOS 钥匙串。

## 安装

需要 macOS 26 和 Xcode 26.2 以上。各客户端需要自行安装并登录；没有安装的会在设置里显示为不可用。

```sh
Scripts/build-app.sh --release --install   # 构建并安装到 /Applications
Scripts/build-app.sh --run                 # 只在 dist/ 里构建并打开（调试版）
```

| 客户端 | 命令 |
| --- | --- |
| Claude Code | `claude` |
| Codex | `codex` |
| Antigravity CLI | `agy` |

应用会从登录 shell 的 `PATH` 里查找这些命令，也可以在“设置 → 客户端”里指定路径。

## 数据在哪里

会话始终保存在各客户端自己的目录里，AgentDesk 只读取它们，所以在这里开始的会话可以回到原来的
客户端继续，反过来也一样。标题、置顶、归档等只存在 `~/Library/Application Support/AgentDesk/`，
不会改动客户端的记录。AgentDesk 不读取也不保存任何客户端的登录凭据。

## 在别处继续会话

- **Codex** 不允许两个程序同时打开一个会话。离开 AgentDesk 时，空闲的会话会立即让出；反过来，
  如果会话还在 Codex 里打开着，这里发送时会提示你先在那边关闭它。
- **Antigravity** 不会重新读取已经打开过的会话。在 AgentDesk 里继续之后，如果 Antigravity 早先打开过
  同一个会话，请先重启它再继续，否则它看不到新内容，还可能用旧内容覆盖。
- **Claude Code**：在终端里重新 `claude --resume` 即可看到新内容。

## 快捷键

| 按键 | 作用 |
| --- | --- |
| ⌘N / ⌥⌘N | 新建会话 / 新建无目录会话 |
| ⇧⌘O | 添加项目目录 |
| ⌘K | 搜索会话 |
| ⇧⌘M | 选择模型 |
| ↩ / ⇧↩ | 发送 / 换行 |
| ⌘↩ | 批准当前请求 |
| ⌘. | 停止当前任务 |
| ⌘R | 刷新会话列表 |
| ⌘+ / ⌘− / ⌘0 | 放大文字 / 缩小文字 / 默认大小 |

## 开发

先读 [AGENTS.md](AGENTS.md)（命令与规则）、[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)
（结构与约定）和 [docs/PROTOCOLS.md](docs/PROTOCOLS.md)（各客户端协议的实测记录）。

第三方组件：markdown-it 与 highlight.js，许可证见
[Sources/TranscriptUI/Web/vendor](Sources/TranscriptUI/Web/vendor/README.md)。
