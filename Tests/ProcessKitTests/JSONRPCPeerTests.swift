import AgentCore
import Foundation
import ProcessKit
import Testing
import TestSupport

struct JSONRPCPeerTests {
    @Test func correlatesResponsesAndErrors() async throws {
        let transport = ScriptedTransport { message, transport in
            switch message["method"].string {
            case "ok": transport.emit(["id": message["id"], "result": ["echo": message["params"]["x"]] as JSON])
            case "bad": transport.emit(["id": message["id"], "error": ["code": -5, "message": "nope"] as JSON])
            default: break
            }
        }
        let peer = JSONRPCPeer(transport: transport)
        #expect(try await peer.call("ok", ["x": 7])["echo"].int == 7)
        await #expect(throws: RPCError(code: -5, message: "nope")) { try await peer.call("bad") }
        await #expect(throws: RPCError.timedOut) { try await peer.call("silent", timeout: .milliseconds(50)) }
    }

    @Test func submittedResponseArrivesAfterPrecedingNotifications() async {
        let transport = ScriptedTransport { message, transport in
            guard message["method"].string == "prompt" else { return }
            transport.emit(["method": "chunk", "params": ["n": 1] as JSON])
            transport.emit(["method": "chunk", "params": ["n": 2] as JSON])
            transport.emit(["id": message["id"], "result": ["done": true] as JSON])
        }
        let peer = JSONRPCPeer(transport: transport)
        await peer.submit("prompt", [:], tag: "turn-1")
        var log: [String] = []
        for await message in peer.incoming {
            switch message {
            case .notification(let method, let params): log.append("\(method)\(params["n"].int ?? -1)")
            case .response(let tag, let result): log.append("\(tag):\((try? result.get())?["done"].bool ?? false)")
            case .request: break
            }
            if log.count == 3 { break }
        }
        #expect(log == ["chunk1", "chunk2", "turn-1:true"])
    }

    @Test func peerRequestsKeepTheirIDType() async {
        let transport = ScriptedTransport()
        let peer = JSONRPCPeer(transport: transport)
        transport.emit(["id": "abc", "method": "ask", "params": [:] as JSON])
        for await message in peer.incoming {
            guard case .request(let id, _, _) = message else { continue }
            peer.reply(to: id, result: ["ok": true])
            break
        }
        #expect(transport.sent.last?["id"].string == "abc")
        #expect(transport.sent.last?["result"]["ok"].bool == true)
    }

    @Test func closingFailsOutstandingCallsAndFinishesStream() async {
        let transport = ScriptedTransport()
        let peer = JSONRPCPeer(transport: transport)
        let outcome = Task { try await peer.call("never", timeout: nil) }
        _ = await transport.waitForSent { $0["method"].string == "never" }
        transport.finish()
        await #expect(throws: RPCError.connectionClosed) { try await outcome.value }
        for await _ in peer.incoming {}
        await #expect(throws: RPCError.connectionClosed) { try await peer.call("late") }
    }
}
