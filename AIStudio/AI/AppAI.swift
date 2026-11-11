//
//  AppAI.swift
//  AIStudio
//
//  The app's one AI object (NovaAIKit 1.0.0). Settings persist in UserDefaults (no secrets);
//  API keys live only in the Keychain under com.jkoch.aistudio.<backend>.
//
//  Created by Jordan Koch on 2026-11-11.
//  Copyright © 2026 Jordan Koch. All rights reserved.
//

import Foundation
import NovaAIKit

@MainActor
enum AppAI {
    static let appID = "aistudio"
    static let appName = "AIStudio"

    static let shared: NovaAI = {
        let ai = NovaAI(configuration: NovaAIConfiguration(appID: appID, appName: appName))
        AppAI.migrateLegacy(ai)
        return ai
    }()
}

// MARK: - One-time migration of the pre-NovaAIKit settings

extension AppAI {
    /// UserDefaults marker: the pre-NovaAIKit chat settings were imported.
    nonisolated static let migrationMarker = "AIStudio.NovaAIKitMigrated"
    /// The old AppSettings JSON blob (it held the LLM URLs/backend/models next to the image settings).
    nonisolated static let appSettingsKey = "AppSettingsJSON"
    /// The Ollama model the old app shipped as its default; not a user choice, so it isn't carried over.
    nonisolated static let oldDefaultOllamaModel = "mistral:latest"

    static func migrateLegacy(_ ai: NovaAI, defaults: UserDefaults = .standard) {
        // Generic legacy AI keys (none expected in AIStudio, but plaintext OpenAI keys and the removed
        // Google/Azure/AWS/IBM secrets are cleaned up if any build ever wrote them).
        ai.migrateFromLegacyAIBackendManager(defaults: defaults)

        // AIStudio's own LLM settings lived inside the AppSettingsJSON blob.
        guard !defaults.bool(forKey: migrationMarker) else { return }
        defaults.set(true, forKey: migrationMarker)
        if let data = defaults.data(forKey: appSettingsKey),
           let imported = importLegacyAppSettings(data, into: ai.settings) {
            ai.settings = imported
        }
        // The OpenRouter key is already at com.jkoch.aistudio.openrouter / apiKey — NovaAIKit's own service
        // name for this app — so it needs no copy. (MboxChatCLI also reads that item, so it is never deleted.)
    }

    /// Maps the old AppSettingsJSON LLM fields onto `base`. Returns nil when the blob holds no LLM settings.
    nonisolated static func importLegacyAppSettings(_ data: Data, into base: NovaAISettings) -> NovaAISettings? {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        var s = base
        var found = false
        let urlFields: [(String, NovaAIBackend)] = [
            ("ollamaURL", .ollama), ("tinyLLMURL", .tinyLLM), ("tinyChatURL", .tinyChat),
            ("openWebUIURL", .openWebUI), ("openRouterURL", .openRouter), ("novaGatewayURL", .novaGateway),
        ]
        for (field, backend) in urlFields {
            guard let v = obj[field] as? String, isAcceptableURL(v, for: backend) else { continue }
            s.setURL(v, for: backend)
            found = true
        }
        if let raw = obj["activeLLMBackendType"] as? String, let b = NovaAIBackend(legacyName: raw) {
            s.backend = b
            found = true
        }
        if let m = obj["selectedOllamaModel"] as? String, !m.isEmpty, m != oldDefaultOllamaModel {
            s.setModel(m, for: .ollama)
            found = true
        }
        if let m = obj["selectedOpenRouterModel"] as? String, !m.isEmpty {
            s.setModel(m, for: .openRouter)
            found = true
        }
        return found ? s : nil
    }

    /// http(s) with a host; keyed backends (OpenRouter/OpenAI) must be https.
    nonisolated static func isAcceptableURL(_ s: String, for backend: NovaAIBackend) -> Bool {
        guard let url = URL(string: s.trimmingCharacters(in: .whitespaces)),
              let scheme = url.scheme?.lowercased(), let host = url.host, !host.isEmpty else { return false }
        return backend.requiresKey ? scheme == "https" : (scheme == "http" || scheme == "https")
    }
}

// MARK: - The Chat tab's AI contract

/// Request building, reply validation and the built-in (no-AI) assistant for the Chat tab.
enum StudioChatAI {
    /// Longest reply kept in the transcript.
    static let maxReplyCharacters = 20_000

    /// System prompt + history (system turns skipped) + the new prompt unless it is already the last user turn.
    static func messages(system: String, history: [ChatMessage], prompt: String) -> [NovaAIMessage] {
        var out: [NovaAIMessage] = []
        let sys = system.trimmingCharacters(in: .whitespacesAndNewlines)
        if !sys.isEmpty { out.append(.system(sys)) }
        for m in history {
            switch m.role {
            case .system: continue
            case .user: out.append(.user(m.content))
            case .assistant: out.append(.assistant(m.content))
            }
        }
        if !(history.last?.role == .user && history.last?.content == prompt) {
            out.append(.user(prompt))
        }
        return out
    }

    /// The request the Chat tab sends (temperature and token count clamped to sane ranges).
    static func request(system: String, history: [ChatMessage], prompt: String,
                        temperature: Float, maxTokens: Int) -> NovaAIRequest {
        NovaAIRequest(messages: messages(system: system, history: history, prompt: prompt),
                      temperature: Double(min(max(temperature, 0), 2)),
                      maxTokens: min(max(maxTokens, 16), 32_768))
    }

    /// Output validation: strips reasoning blocks, rejects empty replies, caps the length.
    static func validate(_ raw: String) throws -> String {
        guard let text = NovaAIText.clean(raw, max: maxReplyCharacters) else {
            throw NovaAIValidationError("empty reply")
        }
        return text
    }

    // MARK: Prompt templates

    static let templates: [ChatPromptTemplate] = [
        ChatPromptTemplate(name: "Improve Prompt", prompt: "Improve this Stable Diffusion image generation prompt. Make it more detailed and effective:\n\n", icon: "wand.and.stars"),
        ChatPromptTemplate(name: "Negative Prompt", prompt: "Generate a comprehensive negative prompt for Stable Diffusion to avoid common artifacts:\n\n", icon: "minus.circle"),
        ChatPromptTemplate(name: "Describe Image", prompt: "Describe an image in rich detail suitable for use as an AI image generation prompt:\n\n", icon: "text.below.photo"),
        ChatPromptTemplate(name: "Style Transfer", prompt: "Rewrite this image prompt in a specific artistic style (e.g., oil painting, cyberpunk, watercolor):\n\n", icon: "paintpalette"),
    ]

    // MARK: Built-in assistant

    static let qualityModifiers = "highly detailed, sharp focus, professional composition, dramatic lighting, rich color, 8k"
    static let standardNegativePrompt = "lowres, blurry, jpeg artifacts, watermark, signature, text, logo, cropped, out of frame, "
        + "worst quality, low quality, deformed, disfigured, extra limbs, extra fingers, mutated hands, bad anatomy, "
        + "poorly drawn face, duplicate, oversaturated"

    /// A deterministic reply used when AI is off or every backend failed. The prompt templates still produce a
    /// usable result; anything else gets a clear explanation.
    static func fallbackReply(for prompt: String, reason: String) -> String {
        let header = "_Built-in assistant (\(reason))._\n\n"
        func body(after template: ChatPromptTemplate) -> String {
            String(prompt.dropFirst(template.prompt.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let t = templates.first(where: { prompt.hasPrefix($0.prompt) }) {
            let subject = body(after: t)
            switch t.name {
            case "Improve Prompt":
                guard !subject.isEmpty else { return header + "Add your prompt after the template text and send again." }
                return header + "**Improved prompt:** \(subject.trimmingCharacters(in: CharacterSet(charactersIn: ".,; "))), \(qualityModifiers)"
            case "Negative Prompt":
                return header + "**Negative prompt:** \(standardNegativePrompt)"
            case "Style Transfer":
                guard !subject.isEmpty else { return header + "Add your prompt after the template text and send again." }
                let base = subject.trimmingCharacters(in: CharacterSet(charactersIn: ".,; "))
                return header + "**Oil painting:** \(base), oil painting, visible brushstrokes, impasto, warm palette\n\n"
                    + "**Cyberpunk:** \(base), cyberpunk, neon lighting, rain-slick streets, high contrast\n\n"
                    + "**Watercolor:** \(base), watercolor, soft washes, paper texture, delicate edges"
            case "Describe Image":
                let s = subject.isEmpty ? "a scene" : subject
                return header + "**Prompt skeleton:** \(s), [subject and pose], [setting], [time of day and lighting], "
                    + "[camera/lens or medium], [color palette], [mood], \(qualityModifiers)"
            default:
                break
            }
        }
        return header + "AI chat is unavailable right now. The built-in assistant can still help with the "
            + "**Improve Prompt**, **Negative Prompt**, **Style Transfer** and **Describe Image** templates. "
            + "Turn AI on or pick a backend in Settings > AI."
    }

    /// Short reason shown in the built-in reply.
    static func reason(for error: Error) -> String {
        if let e = error as? NovaAIError, e == .disabled { return "AI is off" }
        return "AI unavailable"
    }
}

/// A Chat tab prompt template (the text is inserted into the input box).
struct ChatPromptTemplate: Identifiable, Sendable {
    var id: String { name }
    let name: String
    let prompt: String
    let icon: String
}
