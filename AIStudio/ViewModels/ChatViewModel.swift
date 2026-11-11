//
//  ChatViewModel.swift
//  AIStudio
//
//  Created by Jordan Koch on 2026-02-19.
//  Copyright © 2026 Jordan Koch. All rights reserved.
//

import Foundation
import Combine
import NovaAIKit

@MainActor
class ChatViewModel: ObservableObject {
    // MARK: - Conversation

    @Published var conversation: ChatConversation = ChatConversation()
    @Published var inputText: String = ""
    @Published var systemPrompt: String = "You are a helpful creative assistant for an AI media studio. Help with prompt refinement, image descriptions, and creative direction."

    // MARK: - Parameters

    @Published var temperature: Float = 0.7
    @Published var maxTokens: Int = 2048

    // MARK: - State

    @Published var isGenerating: Bool = false
    @Published var streamingResponse: String = ""
    @Published var errorMessage: String?
    @Published var statusMessage: String = ""

    private var ai: NovaAI?
    private var generationTask: Task<Void, Never>?

    var canSend: Bool {
        !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isGenerating
    }

    func configure(with ai: NovaAI) {
        self.ai = ai
        let settings = AppSettings.shared
        temperature = settings.chatTemperature
        maxTokens = settings.chatMaxTokens
        if !settings.defaultSystemPrompt.isEmpty {
            systemPrompt = settings.defaultSystemPrompt
        }
    }

    // MARK: - Send Message

    func sendMessage() {
        guard canSend, let ai else { return }

        let sanitizedInput = SecurityUtils.sanitizePrompt(inputText)
        let history = conversation.messages
        let userMessage = ChatMessage(role: .user, content: sanitizedInput)
        conversation.addMessage(userMessage)
        inputText = ""
        isGenerating = true
        streamingResponse = ""
        errorMessage = nil
        statusMessage = "Generating..."

        let request = StudioChatAI.request(system: systemPrompt, history: history, prompt: sanitizedInput,
                                           temperature: temperature, maxTokens: maxTokens)
        generationTask = Task {
            await run(request, prompt: sanitizedInput, ai: ai)
            isGenerating = false
        }
    }

    /// Streams the reply; on AI off / every backend down / an invalid reply, answers with the built-in assistant.
    func run(_ request: NovaAIRequest, prompt: String, ai: NovaAI) async {
        do {
            for try await chunk in ai.stream(request) {
                streamingResponse += chunk
            }
            let reply = try StudioChatAI.validate(streamingResponse)
            let label = ai.status.activeBackend.map { NovaAISource.ai(backend: $0, model: ai.status.activeModel ?? "").label }
                ?? "AI"
            conversation.addMessage(ChatMessage(role: .assistant, content: reply, source: label))
            streamingResponse = ""
            statusMessage = "Done · \(label)"
            logInfo("Chat response received", category: "Chat")
        } catch is CancellationError {
            statusMessage = "Cancelled"
        } catch {
            guard !Task.isCancelled else { statusMessage = "Cancelled"; return }
            let why = StudioChatAI.reason(for: error)
            streamingResponse = ""
            conversation.addMessage(ChatMessage(role: .assistant,
                                                content: StudioChatAI.fallbackReply(for: prompt, reason: why),
                                                source: NovaAISource.fallback(.disabled).label))
            if (error as? NovaAIError) != .disabled {
                errorMessage = error.localizedDescription
            }
            statusMessage = "Built-in reply (\(why))"
            logError("Chat generation fell back to built-in: \(error.localizedDescription)", category: "Chat")
        }
    }

    func cancelGeneration() {
        generationTask?.cancel()
        generationTask = nil

        // Preserve any partial streaming response as an assistant message
        if !streamingResponse.isEmpty {
            let partial = ChatMessage(role: .assistant, content: streamingResponse + "\n\n[Cancelled]")
            conversation.addMessage(partial)
            streamingResponse = ""
        }

        isGenerating = false
        statusMessage = "Cancelled"
    }

    func newConversation() {
        conversation = ChatConversation()
        errorMessage = nil
        statusMessage = ""
    }

    func clearConversation() {
        conversation.messages.removeAll()
        conversation.updatedAt = Date()
        errorMessage = nil
        statusMessage = ""
    }

    // MARK: - Prompt Templates

    typealias PromptTemplate = ChatPromptTemplate

    static let promptTemplates: [PromptTemplate] = StudioChatAI.templates

    func applyTemplate(_ template: PromptTemplate) {
        inputText = template.prompt
    }
}
