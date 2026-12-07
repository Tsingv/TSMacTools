import Foundation
import os

#if canImport(FoundationModels)
import FoundationModels
#endif

public struct AIClassification: Equatable, Sendable {
    public var categoryKey: String
    public var confidence: AIConfidence

    public init(categoryKey: String, confidence: AIConfidence) {
        self.categoryKey = categoryKey
        self.confidence = confidence
    }
}

public enum AIAvailability: Equatable, Sendable {
    case available
    case unavailable(reason: String)
}

public protocol AIClassifying: Sendable {
    func availability() -> AIAvailability
    func classify(_ context: ActivityContext, titles: [String], categories: [CategoryDefinition]) async throws -> AIClassification
}

public enum AIClassifierError: LocalizedError, Sendable {
    case unavailable(String)
    case invalidResponse(String)
    case httpError(Int, String)

    public var errorDescription: String? {
        switch self {
        case .unavailable(let reason): reason
        case .invalidResponse(let detail): detail
        case .httpError(let code, let detail): "HTTP \(code): \(detail)"
        }
    }
}

public struct NoOpClassifier: AIClassifying {
    private let reason: String

    public init(reason: String = "AI classification is turned off.") {
        self.reason = reason
    }

    public func availability() -> AIAvailability {
        .unavailable(reason: reason)
    }

    public func classify(_ context: ActivityContext, titles: [String], categories: [CategoryDefinition]) async throws -> AIClassification {
        throw AIClassifierError.unavailable(reason)
    }
}

/// Thread-safe router allowing the active classifier to be swapped live from Settings.
public final class ModelRouter: AIClassifying, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<any AIClassifying>(initialState: NoOpClassifier())

    public init(_ initial: any AIClassifying) {
        lock.withLock { $0 = initial }
    }

    public func use(_ classifier: any AIClassifying) {
        lock.withLock { $0 = classifier }
    }

    public func availability() -> AIAvailability {
        lock.withLock { $0 }.availability()
    }

    public func classify(_ context: ActivityContext, titles: [String], categories: [CategoryDefinition]) async throws -> AIClassification {
        let current = lock.withLock { $0 }
        return try await current.classify(context, titles: titles, categories: categories)
    }
}

// MARK: - Shared Prompt Builder

public enum TrackingModelPrompts {
    public static func classificationPrompt(
        context: ActivityContext,
        titles: [String],
        categories: [CategoryDefinition]
    ) -> String {
        let categoryLines = categories
            .filter { $0.key != CategoryDefinition.uncategorizedKey && !$0.isDoNotTrack }
            .map { "- \($0.key): \($0.hint.isEmpty ? $0.name : $0.hint)" }
            .joined(separator: "\n")
        let titleLines = titles.prefix(5).map { "- \($0.prefix(120))" }.joined(separator: "\n")
        let subject = context.domain.map { "Website: \($0) (in \(context.appName))" } ?? "App: \(context.appName) (\(context.bundleID))"
        return """
        Classify the following macOS activity into exactly one category key from the list below.
        Respond with ONLY a JSON object: {"category": "<key>", "confidence": "high"|"medium"|"low"}

        \(subject)
        Window titles:
        \(titleLines.isEmpty ? "(none)" : titleLines)

        Categories:
        \(categoryLines)
        """
    }

    public static func parseClassification(from text: String, validKeys: Set<String>) throws -> AIClassification {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let jsonString: String
        if let start = trimmed.firstIndex(of: "{"), let end = trimmed.lastIndex(of: "}") {
            jsonString = String(trimmed[start...end])
        } else {
            jsonString = trimmed
        }
        struct Payload: Decodable {
            let category: String
            let confidence: String?
        }
        if let data = jsonString.data(using: .utf8),
           let payload = try? JSONDecoder().decode(Payload.self, from: data) {
            let key = payload.category.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if validKeys.contains(key) {
                let confidence = AIConfidence(rawValue: (payload.confidence ?? "medium").lowercased()) ?? .medium
                return AIClassification(categoryKey: key, confidence: confidence)
            }
        }
        // Fallback: look for any valid key mentioned in the response.
        let lower = trimmed.lowercased()
        for key in validKeys.sorted(by: { $0.count > $1.count }) where lower.contains(key) {
            return AIClassification(categoryKey: key, confidence: .low)
        }
        throw AIClassifierError.invalidResponse("Model did not return a recognized category key.")
    }
}

// MARK: - OpenAI-Compatible Classifier

public struct RemoteModelConfig: Equatable, Sendable {
    public static let defaultBaseURL = "https://api.openai.com/v1"

    public var baseURL: String
    public var model: String
    public var apiKey: String

    public init(baseURL: String, model: String, apiKey: String) {
        self.baseURL = baseURL
        self.model = model
        self.apiKey = apiKey
    }

    public var endpoint: URL? {
        var trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { trimmed = Self.defaultBaseURL }
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        if !trimmed.hasSuffix("/chat/completions") {
            trimmed += "/chat/completions"
        }
        return URL(string: trimmed)
    }
}

public struct OpenAICompatibleClassifier: AIClassifying {
    public let config: RemoteModelConfig

    public init(config: RemoteModelConfig) {
        self.config = config
    }

    public func availability() -> AIAvailability {
        guard config.endpoint != nil else {
            return .unavailable(reason: "Enter a valid OpenAI-compatible Base URL.")
        }
        guard !config.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .unavailable(reason: "Enter a model name.")
        }
        return .available
    }

    public func classify(_ context: ActivityContext, titles: [String], categories: [CategoryDefinition]) async throws -> AIClassification {
        guard let url = config.endpoint else {
            throw AIClassifierError.unavailable("Invalid endpoint URL.")
        }
        let prompt = TrackingModelPrompts.classificationPrompt(context: context, titles: titles, categories: categories)

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !config.apiKey.isEmpty {
            request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        }

        let body: [String: Any] = [
            "model": config.model,
            "temperature": 0,
            "max_tokens": 120,
            "messages": [
                ["role": "system", "content": "You classify macOS apps and websites into time-tracking categories. Reply with JSON only."],
                ["role": "user", "content": prompt],
            ],
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AIClassifierError.invalidResponse("Non-HTTP response.")
        }
        guard (200..<300).contains(http.statusCode) else {
            let text = String(decoding: data, as: UTF8.self).prefix(200)
            throw AIClassifierError.httpError(http.statusCode, String(text))
        }

        struct ChatResponse: Decodable {
            struct Choice: Decodable {
                struct Message: Decodable { let content: String? }
                let message: Message
            }
            let choices: [Choice]
        }
        let decoded = try JSONDecoder().decode(ChatResponse.self, from: data)
        guard let content = decoded.choices.first?.message.content else {
            throw AIClassifierError.invalidResponse("Empty model response.")
        }
        let validKeys = Set(categories.map(\.key))
        return try TrackingModelPrompts.parseClassification(from: content, validKeys: validKeys)
    }
}

// MARK: - Apple Intelligence On-Device Classifier (macOS 26+)

public struct AppleIntelligenceClassifier: AIClassifying {
    public init() {}

    public func availability() -> AIAvailability {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            switch SystemLanguageModel.default.availability {
            case .available:
                return .available
            case .unavailable(let reason):
                return .unavailable(reason: "Apple Intelligence unavailable: \(reason)")
            }
        }
        #endif
        return .unavailable(reason: "Apple Intelligence requires macOS 26 or later.")
    }

    public func classify(_ context: ActivityContext, titles: [String], categories: [CategoryDefinition]) async throws -> AIClassification {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            let session = LanguageModelSession(instructions: "You classify macOS apps and websites into time-tracking categories. Reply with JSON only.")
            let prompt = TrackingModelPrompts.classificationPrompt(context: context, titles: titles, categories: categories)
            let response = try await session.respond(to: prompt)
            let validKeys = Set(categories.map(\.key))
            return try TrackingModelPrompts.parseClassification(from: response.content, validKeys: validKeys)
        }
        #endif
        throw AIClassifierError.unavailable("Apple Intelligence requires macOS 26 or later.")
    }
}
