//
//  StoryChainViewModel.swift
//  AIStudio
//
//  Drives the prompt → script → images + narration (+ music) → video chain.
//
//  Copyright © 2026 Jordan Koch. All rights reserved.
//

import AVFoundation
import NovaAIKit

@MainActor
final class StoryChainViewModel: ObservableObject {
    @Published var topic = ""
    @Published var sceneCount = 5
    /// Editable script, one scene per line: "narration | image prompt".
    @Published var script = ""
    @Published var useMLXVoice = false
    @Published var addMusic = false
    @Published var musicPrompt = "calm ambient piano"
    @Published private(set) var isRunning = false
    @Published var status = ""
    @Published var errorMessage: String?
    @Published private(set) var outputURL: URL?
    @Published private(set) var progress = 0.0

    private weak var backendManager: BackendManager?
    private let ai: NovaAI?
    private var task: Task<Void, Never>?

    init(ai: NovaAI? = nil) { self.ai = ai }

    func configure(with backendManager: BackendManager) { self.backendManager = backendManager }

    var scenes: [StoryScene] { StoryScript.parse(script) }

    // MARK: Script

    /// Asks the AI backend for a script; with AI off (or failing) every sentence of the topic becomes a scene.
    func writeScript() async {
        let text = topic.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        errorMessage = nil
        let ai = self.ai ?? AppAI.shared
        guard ai.isEnabled else {
            script = render(StoryScript.fromSentences(text))
            status = "AI is off: each sentence became a scene. Edit the lines, then Build."
            return
        }
        status = "Writing the script…"
        do {
            let reply = try await ai.complete(NovaAIRequest(prompt: StoryScript.prompt(topic: SecurityUtils.sanitizePrompt(text), scenes: sceneCount),
                                                            system: StoryScript.system, temperature: 0.7, maxTokens: 1200)).text
            let parsed = StoryScript.parse(NovaAIText.clean(reply, max: 20_000) ?? "")
            guard parsed.count >= 2 else { throw NovaAIValidationError("the reply had no scenes") }
            script = render(parsed)
            status = "\(parsed.count) scenes. Edit anything, then Build."
        } catch {
            script = render(StoryScript.fromSentences(text))
            status = "AI unavailable (\(StudioChatAI.reason(for: error))): each sentence became a scene."
        }
    }

    func render(_ scenes: [StoryScene]) -> String {
        scenes.map { $0.narration == $0.imagePrompt ? $0.narration : "\($0.narration) | \($0.imagePrompt)" }.joined(separator: "\n")
    }

    // MARK: Build

    var canBuild: Bool { !isRunning && !scenes.isEmpty }

    func build() {
        guard canBuild else { return }
        isRunning = true
        errorMessage = nil
        outputURL = nil
        progress = 0
        task = Task {
            do {
                outputURL = try await runChain(scenes)
                status = "Done: \(outputURL?.lastPathComponent ?? "")"
            } catch is CancellationError {
                status = "Cancelled"
            } catch {
                errorMessage = error.localizedDescription
                status = "Failed"
            }
            isRunning = false
        }
    }

    func cancel() { task?.cancel() }

    private func runChain(_ scenes: [StoryScene]) async throws -> URL {
        guard let backendManager, let backend = backendManager.activeBackend else { throw BackendError.notConnected }
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("aistudio-story-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let audio = MLXAudioService(daemon: backendManager.pythonDaemon)
        let steps = Double(scenes.count * 2 + (addMusic ? 1 : 0) + 1)
        var done = 0.0
        func step(_ message: String) { status = message; progress = done / steps; done += 1 }

        var slides: [Slide] = []
        var voiceNote = ""
        for (i, scene) in scenes.enumerated() {
            try Task.checkCancellation()
            step("Scene \(i + 1)/\(scenes.count): drawing…")
            let result = try await backend.textToImage(ImageGenerationRequest(
                prompt: SecurityUtils.sanitizePrompt(scene.imagePrompt), steps: AppSettings.shared.defaultSteps,
                cfgScale: AppSettings.shared.defaultCFGScale, width: 1024, height: 576))
            guard let image = result.images.first else { throw BackendError.noImagesReturned }
            let imagePath = try FileOrganizer.saveGeneratedImage(image.imageData, prompt: scene.imagePrompt, seed: result.metadata.seed)
            FileOrganizer.saveMetadata(result.metadata, alongside: imagePath)

            try Task.checkCancellation()
            step("Scene \(i + 1)/\(scenes.count): narrating…")
            let voiceURL = work.appendingPathComponent("voice-\(i).caf")
            if useMLXVoice {
                do {
                    let speech = try await audio.textToSpeech(TTSRequest(text: scene.narration))
                    let wav = work.appendingPathComponent("voice-\(i).wav")
                    try speech.audioData.write(to: wav)
                    slides.append(Slide(image: URL(fileURLWithPath: imagePath), narration: wav))
                    continue
                } catch {
                    voiceNote = " (MLX voice unavailable, used the macOS voice)"
                }
            }
            _ = try await Narrator.systemVoice(scene.narration, to: voiceURL)
            slides.append(Slide(image: URL(fileURLWithPath: imagePath), narration: voiceURL))
        }

        var musicURL: URL?
        var musicNote = ""
        if addMusic {
            try Task.checkCancellation()
            step("Composing music…")
            var total = 0.0
            for s in slides { total += try await AVURLAsset(url: s.narration).load(.duration).seconds + SlideshowAssembler.gap }
            do {
                let music = try await audio.generateMusic(MusicGenRequest(prompt: SecurityUtils.sanitizePrompt(musicPrompt),
                                                                          duration: min(30, max(5, total))))
                let url = work.appendingPathComponent("music.wav")
                try music.audioData.write(to: url)
                musicURL = url
            } catch {
                musicNote = " (music skipped: \(error.localizedDescription))"
            }
        }

        step("Assembling the video…")
        let dir = FileOrganizer.outputDirectory(for: "videos")
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let out = URL(fileURLWithPath: dir).appendingPathComponent(FileOrganizer.uniqueVideoFilename(prompt: "story " + topic))
        let url = try await SlideshowAssembler.assemble(slides, music: musicURL, to: out)
        progress = 1
        status = "Done\(voiceNote)\(musicNote)"
        return url
    }
}
