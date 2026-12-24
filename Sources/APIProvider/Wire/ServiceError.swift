import AgentCore
import Foundation

/// Why a request to a service failed, before it is worded for the user.
struct ServiceError: Error, Sendable, Equatable {
    enum Cause: Sendable, Equatable {
        case http(status: Int)
        /// Reported inside an otherwise successful stream.
        case stream
        case network(String)
        case truncated
        case unreadable
    }

    var cause: Cause
    /// The service's own words, with the API key removed.
    var serviceMessage: String?
    /// The service's error type or code.
    var code: String?
    var retryAfter: Double?

    init(cause: Cause, serviceMessage: String? = nil, code: String? = nil, retryAfter: Double? = nil) {
        self.cause = cause
        self.serviceMessage = serviceMessage
        self.code = code
        self.retryAfter = retryAfter
    }

    init(streamError error: JSON) {
        self.init(
            cause: .stream,
            serviceMessage: error["message"].string ?? error.string ?? error.text,
            code: error["type"].string ?? error["code"].string
        )
    }

    init(status: Int, body: Data, retryAfter: Double?) {
        let json = (try? JSON(parsing: body)) ?? .null
        let error = json["error"].isNull ? json[0]["error"] : json["error"]
        var message = error["message"].string ?? error.string ?? json["message"].string
            ?? json["detail"].string ?? json["msg"].string
        if message == nil {
            let text = String(decoding: body.prefix(600), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            // Gateways answer with whole HTML pages, which say nothing the status does not.
            if !text.isEmpty, !text.hasPrefix("<") { message = text }
        }
        self.init(
            cause: .http(status: status), serviceMessage: message,
            code: error["code"].string ?? error["type"].string, retryAfter: retryAfter
        )
    }

    var status: Int? {
        if case .http(let status) = cause { status } else { nil }
    }

    /// The service understood the request and refused its content.
    var rejectsRequest: Bool { status == 400 || status == 422 || cause == .stream }

    func mentions(_ terms: String...) -> Bool {
        let haystack = "\(serviceMessage ?? "") \(code ?? "")".lowercased()
        return terms.contains(where: haystack.contains)
    }

    var isContextOverflow: Bool {
        guard rejectsRequest || status == 413, !isRateLimit else { return false }
        return mentions(
            "context_length_exceeded", "context length", "context_length", "context window", "context limit",
            "maximum context", "prompt is too long", "input is too long", "too many tokens", "上下文长度"
        )
    }

    private var isRateLimit: Bool {
        status == 429 || status == 402 || (cause == .stream && mentions("rate_limit", "insufficient_quota"))
    }

    var isRetryable: Bool {
        switch cause {
        case .http(let status): status == 429 || status == 408 || status >= 500
        case .stream: mentions("overloaded", "rate_limit", "server_error", "api_error", "timeout")
        case .network, .truncated: true
        case .unreadable: false
        }
    }

    func redacting(_ key: String?) -> ServiceError {
        guard let key, !key.isEmpty, let serviceMessage else { return self }
        var redacted = self
        redacted.serviceMessage = serviceMessage.replacingOccurrences(of: key, with: "***")
        return redacted
    }

    /// One short phrase, for retry notices.
    var summary: String {
        switch cause {
        case .http(let status): "HTTP \(status)"
        case .stream: "服务端错误"
        case .network: "网络连接失败"
        case .truncated: "连接中断"
        case .unreadable: "响应无法识别"
        }
    }

    var agentError: AgentError {
        var text: String
        if isContextOverflow {
            text = "对话超出了该模型的上下文长度。请开始新会话、换用上下文更大的模型，或在设置中核对上下文长度。"
        } else if isRateLimit {
            text = "请求过于频繁或额度已用完（\(summary)）。请稍后再试，或检查该服务账户的余额。"
        } else {
            switch cause {
            case .http(401), .http(403):
                text = "API 密钥无效或没有权限（\(summary)）。请在设置中检查该服务的密钥。"
            case .http(404):
                text = "找不到接口或模型（HTTP 404）。请检查 Base URL 和模型名称。"
            case .http(let status) where status >= 500:
                text = "服务暂时不可用（\(summary)）。请稍后再试。"
            case .http(let status) where (300..<400).contains(status):
                text = "服务把请求重定向到了另一个地址（\(summary)）。请把 Base URL 改成实际地址。"
            case .http:
                text = "服务拒绝了请求（\(summary)）。"
            case .stream:
                text = "服务在回复过程中报告了错误。"
            case .network(let detail):
                text = "无法连接到服务：\(detail) 请检查网络和 Base URL。"
            case .truncated:
                text = "连接在回复完成前中断了。请重试。"
            case .unreadable:
                text = "服务返回的内容无法识别。请检查 Base URL 和接口格式。"
            }
        }
        if let serviceMessage, !serviceMessage.isEmpty {
            text += "\n服务返回：\(serviceMessage.prefix(1_000))"
        }
        return isRateLimit ? .usageLimit(text) : .requestFailed(text)
    }
}
