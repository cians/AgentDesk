import Foundation
import Synchronization

/// Context window sizes reported by live sessions, for estimating the usage of stored ones.
final class ContextWindows: Sendable {
    private let learned = Mutex<[String: Int]>([:])

    func record(_ tokens: Int, for model: String) {
        learned.withLock { $0[model] = tokens }
    }

    func size(for model: String) -> Int {
        if let known = learned.withLock({ $0[model] }) { return known }
        let isFifthGeneration = model.wholeMatch(of: /claude-[a-z]+-5(-\d{1,2})?(-\d{8})?(\[1m\])?/) != nil
        return isFifthGeneration || model.hasSuffix("[1m]") ? 1_000_000 : 200_000
    }
}
