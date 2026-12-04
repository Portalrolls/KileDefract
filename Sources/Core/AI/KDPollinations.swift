import Foundation
import UIKit

// Pollinations AI client: text generation (OpenAI-compatible endpoint) and
// image generation. A token from enter.pollinations.ai is optional - without
// one the free tier applies (per-IP rate limits).

struct KDChatMessage: Identifiable, Codable, Equatable {
    let id: UUID
    let role: String
    let content: String

    init(id: UUID = UUID(), role: String, content: String) {
        self.id = id
        self.role = role
        self.content = content
    }
}

struct KDPollinationsConfig: Codable, Equatable {
    var token: String = ""
    var textModel: String = "openai"
    var imageModel: String = "flux"
    var imageWidth: Int = 1024
    var imageHeight: Int = 1024
}

enum KDPollinationsError: Error, LocalizedError {
    case badURL
    case httpStatus(Int, String)
    case emptyResponse
    case imageDecodingFailed

    public var errorDescription: String? {
        switch self {
        case .badURL:
            return "Could not build the request URL."
        case .httpStatus(let code, let body):
            let trimmed = body.prefix(180)
            return "Pollinations request failed (HTTP \(code)): \(trimmed)"
        case .emptyResponse:
            return "Pollinations returned an empty response."
        case .imageDecodingFailed:
            return "The generated image could not be decoded."
        }
    }
}

final class KDPollinationsClient {

    private let config: KDPollinationsConfig
    private let session: URLSession

    init(config: KDPollinationsConfig, session: URLSession = .shared) {
        self.config = config
        self.session = session
    }

    // MARK: - Text

    /// Chat completion. Tries the OpenAI-compatible POST endpoint first and
    /// falls back to the plain GET endpoint when the POST is rejected.
    func complete(messages: [KDChatMessage]) async throws -> String {
        var request = URLRequest(url: URL(string: "https://text.pollinations.ai/openai")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 90
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuth(to: &request)
        let payload: [String: Any] = [
            "model": config.textModel,
            "messages": messages.map { ["role": $0.role, "content": $0.content] },
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        do {
            let (data, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                if let content = Self.parseOpenAI(data) { return content }
                let plain = String(decoding: data, as: UTF8.self)
                guard !plain.isEmpty else { throw KDPollinationsError.emptyResponse }
                return plain
            }
            throw Self.statusError(response, data)
        } catch let error as KDPollinationsError {
            throw error
        } catch {
            // Network failure on POST: fall through to the GET endpoint.
            return try await completeViaGET(messages: messages)
        }
    }

    private func completeViaGET(messages: [KDChatMessage]) async throws -> String {
        let prompt = messages.map { "\($0.role): \($0.content)" }.joined(separator: "\n")
        let encoded = prompt.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? prompt
        var components = URLComponents(string: "https://text.pollinations.ai")!
        components.path = "/" + encoded
        var items: [URLQueryItem] = [URLQueryItem(name: "model", value: config.textModel)]
        if !config.token.isEmpty {
            items.append(URLQueryItem(name: "token", value: config.token))
        }
        components.queryItems = items
        guard let url = components.url else { throw KDPollinationsError.badURL }

        var request = URLRequest(url: url)
        request.timeoutInterval = 90
        applyAuth(to: &request)
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw Self.statusError(response, data)
        }
        let plain = String(decoding: data, as: UTF8.self)
        guard !plain.isEmpty else { throw KDPollinationsError.emptyResponse }
        return plain
    }

    /// Lists available text models; used by Settings as a connection test.
    func listTextModels() async throws -> [String] {
        var request = URLRequest(url: URL(string: "https://text.pollinations.ai/models")!)
        request.timeoutInterval = 30
        applyAuth(to: &request)
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw Self.statusError(response, data)
        }
        guard let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return []
        }
        return array.compactMap { entry in
            (entry["name"] as? String) ?? (entry["id"] as? String)
        }
    }

    // MARK: - Images

    func generateImage(prompt: String, seed: Int?) async throws -> UIImage {
        let encoded = prompt.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? prompt
        var components = URLComponents(string: "https://image.pollinations.ai")!
        components.path = "/prompt/" + encoded
        var items: [URLQueryItem] = [
            URLQueryItem(name: "width", value: String(config.imageWidth)),
            URLQueryItem(name: "height", value: String(config.imageHeight)),
            URLQueryItem(name: "model", value: config.imageModel),
            URLQueryItem(name: "nologo", value: "true"),
        ]
        if let seed = seed {
            items.append(URLQueryItem(name: "seed", value: String(seed)))
        }
        if !config.token.isEmpty {
            items.append(URLQueryItem(name: "token", value: config.token))
        }
        components.queryItems = items
        guard let url = components.url else { throw KDPollinationsError.badURL }

        var request = URLRequest(url: url)
        request.timeoutInterval = 180
        applyAuth(to: &request)
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw Self.statusError(response, data)
        }
        guard let image = UIImage(data: data) else {
            throw KDPollinationsError.imageDecodingFailed
        }
        return image
    }

    // MARK: - Helpers

    private func applyAuth(to request: inout URLRequest) {
        guard !config.token.isEmpty else { return }
        request.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
    }

    private static func parseOpenAI(_ data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = object["choices"] as? [[String: Any]],
              let first = choices.first,
              let message = first["message"] as? [String: Any],
              let content = message["content"] as? String,
              !content.isEmpty else {
            return nil
        }
        return content
    }

    private static func statusError(_ response: URLResponse, _ data: Data) -> KDPollinationsError {
        guard let http = response as? HTTPURLResponse else {
            return KDPollinationsError.emptyResponse
        }
        return KDPollinationsError.httpStatus(http.statusCode, String(decoding: data, as: UTF8.self))
    }
}
