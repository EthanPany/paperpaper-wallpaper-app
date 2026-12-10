import Foundation

/// Which backend the enrichment agent talks to. "Ollama" is the local default;
/// "OpenAI-compatible" covers any server speaking the OpenAI `/chat/completions`
/// shape — OpenAI itself, DeepSeek, OpenRouter, Together, LM Studio,
/// llama.cpp's server, vLLM, Groq, etc.
enum AIProvider: String, CaseIterable, Sendable {
    case ollama
    case openAICompatible = "openai"

    var displayName: String {
        switch self {
        case .ollama: return "Local (Ollama)"
        case .openAICompatible: return "Cloud API"
        }
    }

    /// Short label for status lines (menu bar, schedule debug).
    var shortName: String {
        switch self {
        case .ollama: return "Ollama"
        case .openAICompatible: return "Cloud API"
        }
    }

    /// The provider currently selected in Settings. Defaults to Ollama so
    /// existing installs keep their behavior.
    static var current: AIProvider {
        let raw = UserDefaults.standard.string(forKey: Keys.provider) ?? AIProvider.ollama.rawValue
        return AIProvider(rawValue: raw) ?? .ollama
    }

    /// UserDefaults / config keys shared by the service and the settings UI.
    enum Keys {
        static let provider = "ai.provider"
        static let openAIBaseURL = "openai.baseURL"
        static let openAIModel = "openai.model"
        /// Holds the "<base URL>|<model>" that rejected our `tools` field, so
        /// subsequent calls to THAT endpoint skip tool-calling and go straight
        /// to the JSON-commit path instead of failing every enrichment.
        /// Changing the endpoint or the model asks the question again.
        static let toolsUnsupported = "openai.toolsUnsupported"
    }

    static let defaultOpenAIBaseURL = "https://api.openai.com/v1"
    static let defaultOpenAIModel = "gpt-4o-mini"

    /// One-click configuration for the cloud endpoints people actually use.
    /// Every one of these speaks `/chat/completions`, so the only things that
    /// differ are the base URL and a sensible vision-capable default model.
    struct CloudPreset: Identifiable, Sendable, Hashable {
        var id: String { name }
        let name: String
        let baseURL: String
        /// Suggested vision-capable model id, when there's an obvious one.
        /// `nil` means "hit Refresh and pick from this API's own list" — better
        /// than shipping a guessed id that 404s on first use.
        let model: String?
        /// Where to get a key.
        let keysURL: String
        /// One line shown under the picker.
        let note: String
    }

    static let cloudPresets: [CloudPreset] = [
        CloudPreset(
            name: "DeepSeek",
            baseURL: "https://api.deepseek.com/v1",
            // The multimodal build of V4-Flash. DeepSeek also accepts the
            // shorter alias `deepseek-flash`, which tracks their current Flash
            // model; pin the explicit vision id so an alias change can't
            // silently swap us onto a text-only model.
            model: "deepseek-v4-flash-vision-exp",
            keysURL: "https://platform.deepseek.com/api_keys",
            note: "Vision-capable and inexpensive. Model: deepseek-v4-flash-vision-exp (alias: deepseek-flash)."
        ),
        CloudPreset(
            name: "OpenAI",
            baseURL: "https://api.openai.com/v1",
            model: "gpt-4o-mini",
            keysURL: "https://platform.openai.com/api-keys",
            note: "Any GPT-4o-class model reads images."
        ),
        CloudPreset(
            name: "OpenRouter",
            baseURL: "https://openrouter.ai/api/v1",
            model: "deepseek/deepseek-v4-flash-vision-exp",
            keysURL: "https://openrouter.ai/keys",
            note: "One key, most models. Use a vision-capable model id."
        ),
        CloudPreset(
            name: "Groq",
            baseURL: "https://api.groq.com/openai/v1",
            model: nil,
            keysURL: "https://console.groq.com/keys",
            note: "Fast. Refresh the model list and pick a vision-capable one."
        ),
        CloudPreset(
            name: "LM Studio (local)",
            baseURL: "http://localhost:1234/v1",
            model: nil,
            keysURL: "https://lmstudio.ai",
            note: "Runs on this Mac. Any placeholder API key works; refresh to list loaded models."
        ),
    ]

    /// The preset matching the currently-configured base URL, if any.
    static func matchingPreset(baseURL: String) -> CloudPreset? {
        let normalized = baseURL
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingSuffix("/")
        return cloudPresets.first { $0.baseURL.lowercased().trimmingSuffix("/") == normalized }
    }
}

private extension String {
    func trimmingSuffix(_ suffix: String) -> String {
        hasSuffix(suffix) ? String(dropLast(suffix.count)) : self
    }
}
