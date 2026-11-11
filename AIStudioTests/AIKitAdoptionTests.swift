//
//  AIKitAdoptionTests.swift
//  AIStudioTests
//
//  AIStudio's contract with NovaAIKit 1.0.0, in the 7 categories: security, performance, retry, unit,
//  integration, functional, frame/UI state. No real Keychain and no real network: an in-memory key store,
//  in-memory settings and a URLProtocol stub.
//
//  Created by Jordan Koch on 2026-11-11.
//  Copyright © 2026 Jordan Koch. All rights reserved.
//

import XCTest
import SwiftUI
import NovaAIKit
@testable import AIStudio

// MARK: - Stub transport

/// Answers by path; counts requests. Unknown paths are refused (cannot connect).
final class StudioStubProtocol: URLProtocol {
    struct Reply { var status: Int; var body: String }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handler: ((URL, Int) -> Reply?)?
    nonisolated(unsafe) private static var count = 0
    nonisolated(unsafe) private static var paths: [String] = []

    static func respond(_ h: ((URL, Int) -> Reply?)?) { lock.lock(); handler = h; count = 0; paths = []; lock.unlock() }
    static var requestCount: Int { lock.lock(); defer { lock.unlock() }; return count }
    static var requestPaths: [String] { lock.lock(); defer { lock.unlock() }; return paths }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock()
        Self.count += 1
        let n = Self.count
        Self.paths.append(request.url?.path ?? "")
        let h = Self.handler
        Self.lock.unlock()
        guard let url = request.url, let reply = h?(url, n) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let resp = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1",
                                   headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// Shared factory: an AppAI-equivalent NovaAI with memory storage/keys and the stub session.
@MainActor
enum StudioAITestKit {
    static func makeAI(_ settings: NovaAISettings = NovaAISettings(),
                       keys: NovaAIMemoryKeyStore = NovaAIMemoryKeyStore()) -> NovaAI {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StudioStubProtocol.self]
        return NovaAI(configuration: NovaAIConfiguration(appID: AppAI.appID, appName: AppAI.appName),
                      storage: NovaAIMemoryStorage(settings), keyStore: keys,
                      session: URLSession(configuration: cfg), sleep: { _ in })
    }

    static let ollamaOnly = NovaAISettings(backend: .ollama)

    static func ollamaStream(_ parts: [String]) -> String {
        parts.enumerated().map { i, p in
            let q = String(data: try! JSONSerialization.data(withJSONObject: [p]), encoding: .utf8)!.dropFirst().dropLast()
            return #"{"model":"m","message":{"role":"assistant","content":\#(q)},"done":\#(i == parts.count - 1)}"#
        }.joined(separator: "\n") + "\n"
    }

    static func request(_ prompt: String) -> NovaAIRequest {
        StudioChatAI.request(system: "sys", history: [], prompt: prompt, temperature: 0.7, maxTokens: 256)
    }
}

class StudioAITestCase: XCTestCase {
    override func setUp() { super.setUp(); StudioStubProtocol.respond(nil) }
    override func tearDown() { StudioStubProtocol.respond(nil); super.tearDown() }
}

// MARK: - Security

final class AIKitSecurityTests: StudioAITestCase {
    /// Keys live at com.jkoch.aistudio.<backend> / apiKey — the same item the old OpenRouter KeychainStore used.
    func testKeychainServiceNames() {
        let c = NovaAIConfiguration(appID: "aistudio", appName: "AIStudio")
        XCTAssertEqual(c.keychainService(for: .openRouter), "com.jkoch.aistudio.openrouter")
        XCTAssertEqual(c.keychainService(for: .openAI), "com.jkoch.aistudio.openai")
        XCTAssertEqual(NovaAIConfiguration.keychainAccount, "apiKey")
    }

    /// A key is never sent over plain http: refused before any request leaves.
    @MainActor
    func testKeyNeverSentOverHTTP() async {
        var s = NovaAISettings(backend: .openRouter)
        s.setURL("http://openrouter.example.com/api/v1", for: .openRouter)
        let keys = NovaAIMemoryKeyStore()
        let ai = StudioAITestKit.makeAI(s, keys: keys)
        XCTAssertTrue(ai.setAPIKey("sk-or-test", for: .openRouter))
        do {
            _ = try await ai.complete(StudioAITestKit.request("hi"))
            XCTFail("must refuse")
        } catch {
            XCTAssertEqual(error as? NovaAIError, .insecureTransport("openrouter.example.com"))
        }
        XCTAssertEqual(StudioStubProtocol.requestCount, 0)
    }

    /// Keys stay out of the settings store.
    @MainActor
    func testKeysNotInSettings() throws {
        let ai = StudioAITestKit.makeAI()
        ai.setAPIKey("sk-or-secret-123", for: .openRouter)
        let json = String(decoding: try JSONEncoder().encode(ai.settings), as: UTF8.self)
        XCTAssertFalse(json.contains("sk-or-secret-123"))
        XCTAssertTrue(ai.hasAPIKey(for: .openRouter))
    }

    /// The migration never imports a plain-http URL for a keyed backend.
    func testMigrationRejectsInsecureKeyedURL() throws {
        let blob = try JSONSerialization.data(withJSONObject: ["openRouterURL": "http://evil.example.com/v1"])
        XCTAssertNil(AppAI.importLegacyAppSettings(blob, into: NovaAISettings()))
        XCTAssertFalse(AppAI.isAcceptableURL("javascript:alert(1)", for: .ollama))
        XCTAssertFalse(AppAI.isAcceptableURL("http://x.example.com", for: .openAI))
        XCTAssertTrue(AppAI.isAcceptableURL("http://localhost:11434", for: .ollama))
    }

    /// No old AI client code is left in the app's sources.
    func testNoLegacyAIClientInSources() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("AIStudio")
        let banned = ["LLMBackendManager", "OpenRouterProvider", "ModelRegistry", "KeychainStore", "AIBackendManager",
                      "OPENAI_API_KEY", "EthicalAIGuardian", "chat/completions"]
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" } ?? []
        XCTAssertGreaterThan(files.count, 20)
        for f in files {
            let text = try String(contentsOf: f, encoding: .utf8).replacingOccurrences(of: "migrateFromLegacyAIBackendManager", with: "")
            for b in banned { XCTAssertFalse(text.contains(b), "\(f.lastPathComponent) still references \(b)") }
        }
    }
}

// MARK: - Performance

final class AIKitPerformanceTests: StudioAITestCase {
    func testBuiltInReplyIsFast() {
        let prompt = StudioChatAI.templates[0].prompt + "a lighthouse at dusk"
        measure {
            for _ in 0..<2_000 { _ = StudioChatAI.fallbackReply(for: prompt, reason: "AI is off") }
        }
    }

    /// Every backend down → the chat answers (built-in) quickly, no hang.
    @MainActor
    func testOfflineChatDoesNotHang() async {
        let ai = StudioAITestKit.makeAI()
        let vm = ChatViewModel()
        vm.configure(with: ai)
        let started = Date()
        await vm.run(StudioAITestKit.request("hello"), prompt: "hello", ai: ai)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        XCTAssertEqual(vm.conversation.messages.last?.source, "Built-in")
    }
}

// MARK: - Retry

final class AIKitRetryTests: StudioAITestCase {
    /// A transient 503 is retried on the same server, then the reply streams in.
    @MainActor
    func testTransient503IsRetried() async throws {
        StudioStubProtocol.respond { url, n in
            guard url.path == "/api/chat" else { return nil }
            return n == 1 ? .init(status: 503, body: "{}") : .init(status: 200, body: StudioAITestKit.ollamaStream(["Hi", " there"]))
        }
        let ai = StudioAITestKit.makeAI(StudioAITestKit.ollamaOnly)
        var text = ""
        for try await d in ai.stream(StudioAITestKit.request("hello")) { text += d }
        XCTAssertEqual(text, "Hi there")
        XCTAssertEqual(StudioStubProtocol.requestCount, 2)
    }

    /// A refused connection is not hammered: bounded attempts, then the built-in reply.
    @MainActor
    func testRefusedConnectionIsBounded() async {
        let ai = StudioAITestKit.makeAI(StudioAITestKit.ollamaOnly)
        let vm = ChatViewModel()
        vm.configure(with: ai)
        await vm.run(StudioAITestKit.request("hello"), prompt: "hello", ai: ai)
        XCTAssertLessThanOrEqual(StudioStubProtocol.requestCount, 2)
        XCTAssertEqual(vm.conversation.messages.last?.source, "Built-in")
        XCTAssertNotNil(vm.errorMessage)
    }
}

// MARK: - Unit

final class AIKitUnitTests: XCTestCase {
    func testMessagesIncludeSystemHistoryAndPrompt() {
        let history = [ChatMessage(role: .system, content: "ignored"), ChatMessage(role: .user, content: "a"),
                       ChatMessage(role: .assistant, content: "b")]
        let m = StudioChatAI.messages(system: "sys", history: history, prompt: "c")
        XCTAssertEqual(m, [.system("sys"), .user("a"), .assistant("b"), .user("c")])
    }

    func testMessagesSkipDuplicateTrailingPrompt() {
        let m = StudioChatAI.messages(system: "  ", history: [ChatMessage(role: .user, content: "c")], prompt: "c")
        XCTAssertEqual(m, [.user("c")])
    }

    func testRequestClampsParameters() {
        let r = StudioChatAI.request(system: "", history: [], prompt: "x", temperature: 9, maxTokens: 1)
        XCTAssertEqual(r.temperature, 2)
        XCTAssertEqual(r.maxTokens, 16)
        let r2 = StudioChatAI.request(system: "", history: [], prompt: "x", temperature: -1, maxTokens: 10_000_000)
        XCTAssertEqual(r2.temperature, 0)
        XCTAssertEqual(r2.maxTokens, 32_768)
    }

    /// Output validation: empty / reasoning-only replies are rejected; long ones capped.
    func testValidatorRejectsNonsense() throws {
        XCTAssertThrowsError(try StudioChatAI.validate("   \n"))
        XCTAssertThrowsError(try StudioChatAI.validate("<think>only thoughts</think>"))
        XCTAssertEqual(try StudioChatAI.validate("<think>x</think> Answer "), "Answer")
        XCTAssertEqual(try StudioChatAI.validate(String(repeating: "a", count: 50_000)).count, StudioChatAI.maxReplyCharacters)
    }

    func testFallbackImprovePrompt() {
        let r = StudioChatAI.fallbackReply(for: StudioChatAI.templates[0].prompt + "a red fox.", reason: "AI is off")
        XCTAssertTrue(r.contains("a red fox, highly detailed"))
        XCTAssertTrue(r.contains("AI is off"))
    }

    func testFallbackNegativeAndStyleAndDescribe() {
        let t = Dictionary(uniqueKeysWithValues: StudioChatAI.templates.map { ($0.name, $0.prompt) })
        XCTAssertTrue(StudioChatAI.fallbackReply(for: t["Negative Prompt"]!, reason: "x").contains("watermark"))
        XCTAssertTrue(StudioChatAI.fallbackReply(for: t["Style Transfer"]! + "a castle", reason: "x").contains("a castle, cyberpunk"))
        XCTAssertTrue(StudioChatAI.fallbackReply(for: t["Describe Image"]! + "a beach", reason: "x").contains("a beach, [subject"))
        XCTAssertTrue(StudioChatAI.fallbackReply(for: t["Improve Prompt"]!, reason: "x").contains("Add your prompt"))
    }

    func testFallbackFreeformExplains() {
        let r = StudioChatAI.fallbackReply(for: "what's the weather", reason: "AI unavailable")
        XCTAssertTrue(r.contains("Settings > AI"))
    }

    func testReasonMapping() {
        XCTAssertEqual(StudioChatAI.reason(for: NovaAIError.disabled), "AI is off")
        XCTAssertEqual(StudioChatAI.reason(for: NovaAIError.timedOut), "AI unavailable")
    }

    func testImportLegacyAppSettings() throws {
        let blob = try JSONSerialization.data(withJSONObject: [
            "ollamaURL": "http://ollama.lan:11434", "activeLLMBackendType": "openrouter",
            "selectedOllamaModel": "llama3.2:3b", "selectedOpenRouterModel": "openai/gpt-4o",
            "novaGatewayURL": "http://nova-core.digitalnoise.net:37475", "a1111URL": "http://localhost:7860",
        ])
        let s = try XCTUnwrap(AppAI.importLegacyAppSettings(blob, into: NovaAISettings()))
        XCTAssertEqual(s.backend, .openRouter)
        XCTAssertEqual(s.url(for: .ollama), "http://ollama.lan:11434")
        XCTAssertEqual(s.model(for: .ollama), "llama3.2:3b")
        XCTAssertEqual(s.model(for: .openRouter), "openai/gpt-4o")
        XCTAssertEqual(s.url(for: .novaGateway), "http://nova-core.digitalnoise.net:37475")
    }

    func testImportSkipsOldDefaultModelAndEmptyBlob() throws {
        let blob = try JSONSerialization.data(withJSONObject: ["selectedOllamaModel": "mistral:latest"])
        XCTAssertNil(AppAI.importLegacyAppSettings(blob, into: NovaAISettings()))
        XCTAssertNil(AppAI.importLegacyAppSettings(Data("garbage".utf8), into: NovaAISettings()))
    }
}

// MARK: - Integration

final class AIKitIntegrationTests: StudioAITestCase {
    private func suite() -> UserDefaults {
        let name = "AIStudioTests.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    /// Step 3: the old AppSettingsJSON LLM fields move into NovaAIKit once; obsolete secrets are deleted.
    @MainActor
    func testLegacySettingsMigrateOnce() throws {
        let d = suite()
        d.set(try JSONSerialization.data(withJSONObject: ["activeLLMBackendType": "ollama", "ollamaURL": "http://gpu.lan:11434"]),
              forKey: AppAI.appSettingsKey)
        d.set("plaintext", forKey: "AIBackend_GoogleCloud_Key")
        let ai = StudioAITestKit.makeAI()
        AppAI.migrateLegacy(ai, defaults: d)
        XCTAssertEqual(ai.settings.backend, .ollama)
        XCTAssertEqual(ai.settings.url(for: .ollama), "http://gpu.lan:11434")
        XCTAssertNil(d.object(forKey: "AIBackend_GoogleCloud_Key"))
        XCTAssertTrue(d.bool(forKey: AppAI.migrationMarker))

        ai.settings.backend = .auto            // user changes it later…
        AppAI.migrateLegacy(ai, defaults: d)   // …a second launch must not re-import
        XCTAssertEqual(ai.settings.backend, .auto)
    }

    /// A plaintext OpenAI key in UserDefaults moves to the Keychain store and leaves defaults.
    @MainActor
    func testPlaintextOpenAIKeyMovesToKeychain() {
        let d = suite()
        d.set("sk-legacy", forKey: "AIBackend_OpenAI_Key")
        let keys = NovaAIMemoryKeyStore()
        let ai = StudioAITestKit.makeAI(keys: keys)
        AppAI.migrateLegacy(ai, defaults: d)
        XCTAssertTrue(ai.hasAPIKey(for: .openAI))
        XCTAssertNil(d.object(forKey: "AIBackend_OpenAI_Key"))
    }

    /// The streamed Ollama reply lands in the transcript with its source label.
    @MainActor
    func testChatStreamsFromOllama() async {
        StudioStubProtocol.respond { url, _ in
            url.path == "/api/chat" ? .init(status: 200, body: StudioAITestKit.ollamaStream(["A ", "fox"])) : nil
        }
        let ai = StudioAITestKit.makeAI(StudioAITestKit.ollamaOnly)
        let vm = ChatViewModel()
        vm.configure(with: ai)
        await vm.run(StudioAITestKit.request("fox?"), prompt: "fox?", ai: ai)
        XCTAssertEqual(vm.conversation.messages.last?.content, "A fox")
        XCTAssertEqual(vm.conversation.messages.last?.source?.hasPrefix("AI · Ollama"), true)
        XCTAssertEqual(ai.status.state, .online)
    }

    /// Auto fails over: Ollama down, TinyChat answers.
    @MainActor
    func testAutoFailsOver() async throws {
        StudioStubProtocol.respond { url, _ in
            guard url.port == 8000 else { return nil }
            return .init(status: 200, body: #"{"choices":[{"index":0,"message":{"role":"assistant","content":"from tiny"}}]}"#)
        }
        let ai = StudioAITestKit.makeAI()
        let r = try await ai.complete(StudioAITestKit.request("x"))
        XCTAssertEqual(r.text, "from tiny")
        XCTAssertNotEqual(r.backend, .ollama)
    }
}

// MARK: - Functional

final class AIKitFunctionalTests: StudioAITestCase {
    /// AI off → nothing is sent, the chat still answers (built-in) and shows no error banner.
    @MainActor
    func testEveryFeatureWorksWithAIOff() async {
        let ai = StudioAITestKit.makeAI(NovaAISettings(enabled: false))
        let vm = ChatViewModel()
        vm.configure(with: ai)
        let prompt = StudioChatAI.templates[0].prompt + "a city skyline"
        await vm.run(StudioAITestKit.request(prompt), prompt: prompt, ai: ai)
        XCTAssertEqual(StudioStubProtocol.requestCount, 0)
        XCTAssertEqual(vm.conversation.messages.last?.role, .assistant)
        XCTAssertEqual(vm.conversation.messages.last?.source, "Built-in")
        XCTAssertTrue(vm.conversation.messages.last?.content.contains("a city skyline, highly detailed") ?? false)
        XCTAssertNil(vm.errorMessage)
    }

    /// Every backend down → built-in reply plus a visible reason.
    @MainActor
    func testEveryFeatureFallsBackWhenOffline() async {
        let ai = StudioAITestKit.makeAI()
        let vm = ChatViewModel()
        vm.configure(with: ai)
        await vm.run(StudioAITestKit.request("hello"), prompt: "hello", ai: ai)
        XCTAssertEqual(vm.conversation.messages.last?.source, "Built-in")
        XCTAssertNotNil(vm.errorMessage)
        XCTAssertTrue(vm.statusMessage.hasPrefix("Built-in"))
    }

    /// A reply that is only reasoning is rejected and replaced by the built-in answer.
    @MainActor
    func testEmptyReplyFallsBack() async {
        StudioStubProtocol.respond { url, _ in
            url.path == "/api/chat" ? .init(status: 200, body: StudioAITestKit.ollamaStream(["   "])) : nil
        }
        let ai = StudioAITestKit.makeAI(StudioAITestKit.ollamaOnly)
        let vm = ChatViewModel()
        vm.configure(with: ai)
        await vm.run(StudioAITestKit.request("x"), prompt: "x", ai: ai)
        XCTAssertEqual(vm.conversation.messages.last?.source, "Built-in")
    }

    /// The full send path (input → user turn → assistant turn), AI off.
    @MainActor
    func testSendMessageEndToEnd() async throws {
        let ai = StudioAITestKit.makeAI(NovaAISettings(enabled: false))
        let vm = ChatViewModel()
        vm.configure(with: ai)
        vm.inputText = "hi"
        XCTAssertTrue(vm.canSend)
        vm.sendMessage()
        XCTAssertFalse(vm.canSend)
        for _ in 0..<200 where vm.isGenerating { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(vm.isGenerating)
        XCTAssertEqual(vm.conversation.messages.map(\.role), [.user, .assistant])
    }
}

// MARK: - Frame / UI state

final class AIKitFrameTests: StudioAITestCase {
    @MainActor
    func testStatusReflectsToggle() {
        let ai = StudioAITestKit.makeAI()
        ai.isEnabled = false
        XCTAssertEqual(ai.status.state, .off)
        ai.isEnabled = true
        XCTAssertEqual(ai.status.state, .unknown)
    }

    func testIndicatorColorsDiffer() {
        XCTAssertNotEqual(NovaAIStatusIndicator.color(.online), NovaAIStatusIndicator.color(.offline))
        XCTAssertNotEqual(NovaAIStatusIndicator.color(.online), NovaAIStatusIndicator.color(.off))
    }

    @MainActor
    func testRefreshStatusOfflineThenOnline() async {
        let ai = StudioAITestKit.makeAI(StudioAITestKit.ollamaOnly)
        await ai.refreshStatus()
        XCTAssertEqual(ai.status.state, .offline)
        ai.health.reset()
        StudioStubProtocol.respond { url, _ in url.path == "/api/tags" ? .init(status: 200, body: #"{"models":[{"name":"qwen3:8b"}]}"#) : nil }
        await ai.refreshStatus()
        XCTAssertEqual(ai.status.state, .online)
        XCTAssertEqual(ai.status.activeBackend, .ollama)
    }

    /// The settings view, status indicator and a sourced chat message lay out at a real size.
    @MainActor
    func testViewsLayOut() {
        let ai = StudioAITestKit.makeAI()
        let views: [AnyView] = [
            AnyView(NovaAISettingsView(ai: ai, footer: "footer")),
            AnyView(NovaAIStatusIndicator(ai: ai, checksOnAppear: false)),
            AnyView(ChatMessageView(message: ChatMessage(role: .assistant, content: "x", source: "Built-in"))),
        ]
        for v in views {
            let host = NSHostingView(rootView: v.frame(width: 600, height: 500))
            host.frame = NSRect(x: 0, y: 0, width: 600, height: 500)
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(host.fittingSize.width, 0)
        }
    }

    func testChatMessageSourceIsCodable() throws {
        let m = ChatMessage(role: .assistant, content: "x", source: "Built-in")
        let back = try JSONDecoder().decode(ChatMessage.self, from: JSONEncoder().encode(m))
        XCTAssertEqual(back.source, "Built-in")
        // Messages saved before the migration (no "source") still decode.
        let old = #"{"id":"\#(UUID().uuidString)","role":"user","content":"hi","timestamp":0}"#
        XCTAssertNil(try JSONDecoder().decode(ChatMessage.self, from: Data(old.utf8)).source)
    }
}
