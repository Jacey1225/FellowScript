// NetworkService+Voice.swift -- task 20261128-chat-voice-messages. Fresh
// playback URL for one voice message, and the report of a single message.
// Upload reuses requestAttachmentUploadURL / uploadAttachment.

import Foundation

/// `.removed` is the server's uniform 404: gone, or no longer readable.
enum FSVoiceURLResult: Equatable {
    case url(URL)
    case removed
}

private struct RawVoiceURLResponse: Decodable {
    let attachment_url: String
}

extension DataServiceProtocol {
    // Defaults for test doubles that don't exercise voice messages: they fail
    // rather than fabricate a result.
    func fetchVoiceURL(userId: String, messageId: String) async throws -> FSVoiceURLResult {
        throw AppError.networkError("Voice messages are not available right now.")
    }
    func reportMessage(contentType: String, contentId: String, reportedUserId: String,
                       reason: String, detail: String) async throws {
        throw AppError.networkError("Could not send report. Please try again.")
    }
}

extension NetworkService {
    // GET /message/voice-url/{userId}/{messageId} -> {id, attachment_url, expires_in}
    func fetchVoiceURL(userId: String, messageId: String) async throws -> FSVoiceURLResult {
        var req = URLRequest(url: url("/message/voice-url/\(userId)/\(encodeURIComponent(messageId))"))
        req.timeoutInterval = Self.requestTimeout
        req.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await URLSession.shared.data(for: req)
        if (response as? HTTPURLResponse)?.statusCode == 404 { return .removed }
        try throwIfError(response, data)
        guard let body = decode(RawVoiceURLResponse.self, from: data, endpoint: "/message/voice-url"),
              let url = URL(string: body.attachment_url) else {
            throw AppError.networkError("Couldn't load that voice message.")
        }
        return .url(url)
    }

    // POST /reports/ with content_type "message" or "thread_message".
    func reportMessage(contentType: String, contentId: String, reportedUserId: String,
                       reason: String, detail: String) async throws {
        _ = try await checkedRequestRaw("/reports/", method: "POST", jsonObject: [
            "content_type": contentType,
            "content_id": contentId,
            "reported_user_id": reportedUserId,
            "reason": reason,
            "detail": detail,
        ])
    }
}
