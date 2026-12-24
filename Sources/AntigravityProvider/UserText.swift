import Foundation

extension String {
    /// Stored prompts can be wrapped in markup that `agy` added for the model.
    var removingPromptWrappers: String {
        if let request = firstMatch(of: /<USER_REQUEST>([\s\S]*?)<\/USER_REQUEST>/) {
            return request.1.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let cleaned = replacing(/<(ADDITIONAL_METADATA|USER_SETTINGS_CHANGE)>[\s\S]*?<\/\1>/, with: "")
        return cleaned == self ? self : cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
