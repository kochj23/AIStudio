//
//  StoryChainTests.swift
//  AIStudioTests
//
//  Script parsing, AI / no-AI script writing, the macOS narrator and the slideshow assembler.
//

import AVFoundation
import NovaAIKit
import XCTest
@testable import AIStudio

final class StoryScriptTests: XCTestCase {

    func testParseHandlesPipesNumberingAndNoise() {
        let text = """
        ```
        1. The tide goes out at dawn. | empty beach at sunrise, watercolor
        - Gulls gather on the sand. | seagulls on wet sand, soft light
        Scene 3: A child builds a castle.
        • |
        ```
        """
        let scenes = StoryScript.parse(text)
        XCTAssertEqual(scenes.count, 3)
        XCTAssertEqual(scenes[0], StoryScene(narration: "The tide goes out at dawn.", imagePrompt: "empty beach at sunrise, watercolor"))
        XCTAssertEqual(scenes[1].narration, "Gulls gather on the sand.")
        XCTAssertEqual(scenes[2], StoryScene(narration: "A child builds a castle.", imagePrompt: "A child builds a castle."))
        XCTAssertEqual(StoryScript.parse(String(repeating: "line\n", count: 50)).count, StoryScript.maxScenes)
        XCTAssertTrue(StoryScript.parse("  \n\n").isEmpty)
    }

    func testSentencesBecomeScenes() {
        let scenes = StoryScript.fromSentences("A lighthouse stands alone. Storms pass by! Morning comes?")
        XCTAssertEqual(scenes.map(\.narration), ["A lighthouse stands alone.", "Storms pass by!", "Morning comes?"])
        XCTAssertEqual(scenes[0].imagePrompt, scenes[0].narration)
    }
}

@MainActor
final class StoryChainAITests: StudioAITestCase {

    func testAIOffUsesSentencesAndSaysSo() async {
        let vm = StoryChainViewModel(ai: StudioAITestKit.makeAI(NovaAISettings(enabled: false)))
        vm.topic = "Bees wake up. They find flowers."
        await vm.writeScript()
        XCTAssertEqual(vm.scenes.count, 2)
        XCTAssertTrue(vm.status.contains("AI is off"))
        XCTAssertEqual(StudioStubProtocol.requestCount, 0)
    }

    func testAIScriptIsParsed() async {
        StudioStubProtocol.respond { url, _ in
            url.path == "/api/chat" ? .init(status: 200, body: StudioAITestKit.ollamaStream([
                "Bees wake at dawn. | honeybee on a dewy flower, macro\n", "They dance to share the way. | bees dancing in a hive",
            ])) : nil
        }
        let vm = StoryChainViewModel(ai: StudioAITestKit.makeAI(StudioAITestKit.ollamaOnly))
        vm.topic = "honeybees"
        await vm.writeScript()
        XCTAssertEqual(vm.scenes, [StoryScene(narration: "Bees wake at dawn.", imagePrompt: "honeybee on a dewy flower, macro"),
                                   StoryScene(narration: "They dance to share the way.", imagePrompt: "bees dancing in a hive")])
        XCTAssertTrue(vm.status.hasPrefix("2 scenes"))
    }

    func testAIFailureFallsBack() async {
        StudioStubProtocol.respond(nil)   // every request fails to connect
        let vm = StoryChainViewModel(ai: StudioAITestKit.makeAI(StudioAITestKit.ollamaOnly))
        vm.topic = "One. Two. Three."
        await vm.writeScript()
        XCTAssertEqual(vm.scenes.count, 3)
        XCTAssertTrue(vm.status.contains("AI unavailable"), vm.status)
    }
}

final class SlideshowAssemblerTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("story-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func png(_ name: String, gray: CGFloat) throws -> URL {
        let ctx = CGContext(data: nil, width: 320, height: 200, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(gray: gray, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 320, height: 200))
        let url = dir.appendingPathComponent(name)
        try NSBitmapImageRep(cgImage: ctx.makeImage()!).representation(using: .png, properties: [:])!.write(to: url)
        return url
    }

    private func tone(_ name: String, seconds: Double, hz: Double = 440) throws -> URL {
        let format = AVAudioFormat(standardFormatWithSampleRate: 22_050, channels: 1)!
        let frames = AVAudioFrameCount(seconds * 22_050)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        for i in 0..<Int(frames) { buffer.floatChannelData![0][i] = Float(sin(2 * .pi * hz * Double(i) / 22_050) * 0.3) }
        let url = dir.appendingPathComponent(name)
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
        return url
    }

    func testAssemblesNarratedSlideshow() async throws {
        let slides = [Slide(image: try png("a.png", gray: 0.2), narration: try tone("a.caf", seconds: 1.5)),
                      Slide(image: try png("b.png", gray: 0.8), narration: try tone("b.caf", seconds: 2.0, hz: 660))]
        let music = try tone("m.caf", seconds: 1.0, hz: 220)
        let out = dir.appendingPathComponent("story.mp4")
        _ = try await SlideshowAssembler.assemble(slides, music: music, size: CGSize(width: 640, height: 360), to: out)

        let asset = AVURLAsset(url: out)
        let duration = try await asset.load(.duration).seconds
        XCTAssertEqual(duration, 1.5 + 2.0 + 2 * SlideshowAssembler.gap, accuracy: 0.25)
        let video = try await asset.loadTracks(withMediaType: .video)
        XCTAssertEqual(video.count, 1)
        let size = try await video[0].load(.naturalSize)
        XCTAssertEqual(size, CGSize(width: 640, height: 360))
        let audio = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertFalse(audio.isEmpty)
    }

    func testEmptySlideshowIsRefused() async {
        do {
            _ = try await SlideshowAssembler.assemble([], music: nil, to: dir.appendingPathComponent("x.mp4"))
            XCTFail("expected an error")
        } catch {}
    }

    func testSystemVoiceWritesAudio() async throws {
        let url = try await Narrator.systemVoice("Hello from the slideshow test.", to: dir.appendingPathComponent("v.caf"))
        let seconds = try await AVURLAsset(url: url).load(.duration).seconds
        XCTAssertGreaterThan(seconds, 0.5)
    }
}
