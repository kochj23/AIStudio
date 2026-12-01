//
//  ComfyUIIntegrationTests.swift
//  AIStudioTests
//
//  Opt-in end-to-end runs against a real ComfyUI (they need models and a GPU, so they're skipped by default):
//    TEST_RUNNER_AISTUDIO_COMFY=1  [TEST_RUNNER_AISTUDIO_COMFY_URL=http://127.0.0.1:8188]
//  Inpaint and outpaint use sd_xl_base_1.0; image-to-video needs ltx-video-2b-v0.9.5 + t5xxl_fp16.
//

import AVFoundation
import XCTest
@testable import AIStudio

final class ComfyUIIntegrationTests: XCTestCase {
    private var comfy: ComfyUIService!

    override func setUpWithError() throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["AISTUDIO_COMFY"] == "1", "set TEST_RUNNER_AISTUDIO_COMFY=1 to run against a real ComfyUI")
        comfy = ComfyUIService(baseURL: env["AISTUDIO_COMFY_URL"] ?? "http://127.0.0.1:8188")
    }

    /// A 512×512 gradient PNG with a known corner colour.
    private func basePNG(width: Int = 512, height: Int = 512) -> (Data, CGImage) {
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        for y in 0..<height {
            ctx.setFillColor(red: 0.2, green: CGFloat(y) / CGFloat(height), blue: 0.6, alpha: 1)
            ctx.fill(CGRect(x: 0, y: y, width: width, height: 1))
        }
        let image = ctx.makeImage()!
        return (InpaintMask.png(image)!, image)
    }

    private func rgb(_ data: Data, x: Int, y: Int) -> (Int, Int, Int) {
        let rep = NSBitmapImageRep(data: data)!
        let c = rep.colorAt(x: x, y: y)!.usingColorSpace(.deviceRGB)!
        return (Int(c.redComponent * 255), Int(c.greenComponent * 255), Int(c.blueComponent * 255))
    }

    func testInpaintChangesOnlyTheMaskedArea() async throws {
        let (png, _) = basePNG()
        let mask = InpaintMask.png(InpaintMask.render([InpaintStroke(points: [CGPoint(x: 256, y: 256)], radius: 90)], width: 512, height: 512)!)!
        let started = Date()
        let result = try await comfy.inpaint(InpaintRequest(prompt: "a red apple", steps: 10, seed: 42), image: png, mask: mask)
        print("INPAINT-E2E \(String(format: "%.1f", Date().timeIntervalSince(started)))s")
        let out = try XCTUnwrap(result.images.first).imageData
        let rep = try XCTUnwrap(NSBitmapImageRep(data: out))
        XCTAssertEqual(rep.pixelsWide, 512)
        XCTAssertEqual(rep.pixelsHigh, 512)
        // Far from the mask the pixels are pasted back untouched.
        let a = rgb(png, x: 10, y: 10), b = rgb(out, x: 10, y: 10)
        XCTAssertLessThanOrEqual(abs(a.0 - b.0) + abs(a.1 - b.1) + abs(a.2 - b.2), 3, "\(a) vs \(b)")
        // Inside the mask something new was painted.
        let c = rgb(png, x: 256, y: 256), d = rgb(out, x: 256, y: 256)
        XCTAssertGreaterThan(abs(c.0 - d.0) + abs(c.1 - d.1) + abs(c.2 - d.2), 10, "\(c) vs \(d)")
    }

    func testOutpaintExtendsTheCanvas() async throws {
        let (png, _) = basePNG()
        let mask = InpaintMask.png(InpaintMask.render([], width: 512, height: 512)!)!
        var r = InpaintRequest(prompt: "a calm sea", steps: 10, seed: 7)
        r.padRight = 128
        let result = try await comfy.inpaint(r, image: png, mask: mask)
        let rep = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(result.images.first).imageData))
        XCTAssertEqual(rep.pixelsWide, 640)
        XCTAssertEqual(rep.pixelsHigh, 512)
    }

    func testImageToVideoWithLTX() async throws {
        let (png, _) = basePNG(width: 512, height: 320)
        let started = Date()
        let result = try await comfy.imageToVideo(LTXVideoRequest(prompt: "slow camera push in, soft light",
                                                                  width: 512, height: 320, frames: 17, steps: 12, seed: 3), image: png)
        print("LTX-E2E frames=\(result.frames.count) \(String(format: "%.1f", Date().timeIntervalSince(started)))s")
        XCTAssertEqual(result.frames.count, 17)
        let rep = try XCTUnwrap(NSBitmapImageRep(data: result.frames[0].imageData))
        XCTAssertEqual(rep.pixelsWide, 512)
        XCTAssertEqual(rep.pixelsHigh, 320)
    }

    func testWorkflowPresetRuns() async throws {
        let wf: [String: Any] = [
            "4": ["class_type": "CheckpointLoaderSimple", "inputs": ["ckpt_name": "sd_xl_base_1.0.safetensors"]],
            "5": ["class_type": "EmptyLatentImage", "inputs": ["width": 512, "height": 512, "batch_size": 1]],
            "6": ["class_type": "CLIPTextEncode", "inputs": ["text": "{{prompt}}", "clip": ["4", 1]] as [String: Any]],
            "7": ["class_type": "CLIPTextEncode", "inputs": ["text": "{{negative}}", "clip": ["4", 1]] as [String: Any]],
            "3": ["class_type": "KSampler", "inputs": ["seed": "{{seed}}", "steps": 8, "cfg": 7.0, "sampler_name": "euler",
                                                        "scheduler": "normal", "denoise": 1.0, "model": ["4", 0],
                                                        "positive": ["6", 0], "negative": ["7", 0], "latent_image": ["5", 0]] as [String: Any]],
            "8": ["class_type": "VAEDecode", "inputs": ["samples": ["3", 0], "vae": ["4", 2]] as [String: Any]],
            "9": ["class_type": "SaveImage", "inputs": ["filename_prefix": "AIStudio_preset", "images": ["8", 0]] as [String: Any]],
        ]
        let validated = try WorkflowSanitizer.validate(data: try JSONSerialization.data(withJSONObject: wf))
        let missing = WorkflowSanitizer.nodeTypes(in: validated).subtracting(try await comfy.availableNodeTypes())
        XCTAssertTrue(missing.isEmpty, "\(missing)")
        let images = try await comfy.execute(workflow: WorkflowSanitizer.fill(validated, prompt: "a lighthouse at dusk", negative: "blurry", seed: 5))
        XCTAssertEqual(images.count, 1)
    }

    func testNarratedSlideshowEndToEnd() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("story-e2e-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let scenes = StoryScript.parse("""
        The lighthouse wakes before the town. | a lighthouse at dawn, soft mist, watercolor
        Boats slip out past the harbour wall. | fishing boats leaving a stone harbour, morning light
        """)
        XCTAssertEqual(scenes.count, 2)
        let started = Date()
        var slides: [Slide] = []
        for (i, scene) in scenes.enumerated() {
            let result = try await comfy.textToImage(ImageGenerationRequest(prompt: scene.imagePrompt, steps: 10, width: 1024, height: 576, seed: i))
            let image = dir.appendingPathComponent("s\(i).png")
            try XCTUnwrap(result.images.first).imageData.write(to: image)
            let voice = try await Narrator.systemVoice(scene.narration, to: dir.appendingPathComponent("v\(i).caf"))
            slides.append(Slide(image: image, narration: voice))
        }
        let out = try await SlideshowAssembler.assemble(slides, music: nil, to: dir.appendingPathComponent("story.mp4"))
        let asset = AVURLAsset(url: out)
        let seconds = try await asset.load(.duration).seconds
        print("STORY-E2E \(String(format: "%.1f", Date().timeIntervalSince(started)))s -> \(String(format: "%.1f", seconds))s video")
        XCTAssertGreaterThan(seconds, 3)
        let video = try await asset.loadTracks(withMediaType: .video)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(video.count, 1)
        XCTAssertFalse(audio.isEmpty)
    }
}
