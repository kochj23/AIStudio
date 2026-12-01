//
//  ImageToVideoTests.swift
//  AIStudioTests
//
//  LTX-Video image-to-video: request normalisation, the API-format workflow graph, the pre-flight check and
//  ComfyUI execution-error reporting.
//

import XCTest
@testable import AIStudio

final class ImageToVideoTests: XCTestCase {

    func testNormalizationSnapsToWhatLTXAccepts() {
        var r = LTXVideoRequest(prompt: "a lighthouse in a storm")
        r.width = 770; r.height = 100; r.frames = 100; r.steps = 0; r.cfg = 99; r.imageStrength = 2; r.fps = 0
        let n = r.normalized()
        XCTAssertEqual(n.width, 768)
        XCTAssertEqual(n.height, 256)
        XCTAssertEqual(n.frames, 97)          // 8·12 + 1
        XCTAssertEqual((n.frames - 1) % 8, 0)
        XCTAssertEqual(n.steps, 1)
        XCTAssertEqual(n.cfg, 20)
        XCTAssertEqual(n.imageStrength, 1)
        XCTAssertEqual(n.fps, 1)
        XCTAssertEqual(LTXVideoRequest(prompt: "x", frames: 3).normalized().frames, 9)
        XCTAssertEqual(LTXVideoRequest(prompt: "x", frames: 999).normalized().frames, 257)
    }

    func testWorkflowGraphIsWiredCorrectly() throws {
        let r = LTXVideoRequest(prompt: "waves roll in", width: 512, height: 320, frames: 49, fps: 24, steps: 20, cfg: 3)
        let wf = LTXVideoWorkflow.build(r, imageName: "ltxv_start_1.png", seed: 42)

        func node(_ id: String) throws -> (type: String, inputs: [String: Any]) {
            let n = try XCTUnwrap(wf[id] as? [String: Any], "node \(id)")
            return (try XCTUnwrap(n["class_type"] as? String), try XCTUnwrap(n["inputs"] as? [String: Any]))
        }
        func link(_ v: Any?) -> [String]? { (v as? [Any]).map { $0.map { "\($0)" } } }

        // Every link points at a node that exists.
        for (id, raw) in wf {
            let inputs = (raw as? [String: Any])?["inputs"] as? [String: Any] ?? [:]
            for (_, value) in inputs {
                if let l = link(value), l.count == 2 { XCTAssertNotNil(wf[l[0]], "\(id) links to missing node \(l[0])") }
            }
        }
        XCTAssertEqual(try node("2").inputs["type"] as? String, "ltxv")
        XCTAssertEqual(try node("5").inputs["image"] as? String, "ltxv_start_1.png")
        let i2v = try node("6")
        XCTAssertEqual(i2v.type, "LTXVImgToVideo")
        XCTAssertEqual(i2v.inputs["length"] as? Int, 49)
        XCTAssertEqual(i2v.inputs["width"] as? Int, 512)
        XCTAssertEqual(link(i2v.inputs["image"]), ["5", "0"])
        XCTAssertEqual(try node("7").inputs["frame_rate"] as? Double, 24)
        XCTAssertEqual(try node("10").inputs["noise_seed"] as? Int, 42)
        XCTAssertEqual(link(try node("12").inputs["latent_image"]), ["6", "2"])
        XCTAssertEqual(try node("14").type, "SaveImage")
        // The graph serialises (what /prompt receives).
        XCTAssertNoThrow(try JSONSerialization.data(withJSONObject: ["prompt": wf]))
    }

    func testPreflightNamesWhatIsMissing() {
        let r = LTXVideoRequest(prompt: "x")
        let all = Set(LTXVideoWorkflow.requiredNodes)
        XCTAssertEqual(LTXVideoWorkflow.missing(nodes: all, checkpoints: [r.checkpoint], textEncoders: [r.textEncoder], request: r), [])

        let missing = LTXVideoWorkflow.missing(nodes: all.subtracting(["LTXVImgToVideo"]), checkpoints: ["sd_xl_base_1.0.safetensors"],
                                               textEncoders: [], request: r)
        XCTAssertEqual(missing.count, 3)
        XCTAssertTrue(missing[0].contains("LTXVImgToVideo"))
        XCTAssertTrue(missing[1].contains(r.checkpoint))
        XCTAssertTrue(missing[2].contains("t5xxl"))
    }

    func testExecutionErrorIsReported() {
        let history: [String: Any] = ["status": ["status_str": "error", "completed": false, "messages": [
            ["execution_start", ["prompt_id": "p"]],
            ["execution_error", ["node_type": "CLIPLoader", "exception_message": "Value not in list: clip_name\n"]],
        ]]]
        XCTAssertEqual(ComfyUIService.executionError(in: history), "ComfyUI failed in CLIPLoader: Value not in list: clip_name")
        XCTAssertNil(ComfyUIService.executionError(in: ["status": ["status_str": "success"]]))
        XCTAssertNil(ComfyUIService.executionError(in: [:]))
    }

    @MainActor
    func testViewModelNeedsAStartImageForImageToVideo() {
        let vm = VideoGenerationViewModel()
        vm.prompt = "camera slowly pans"
        XCTAssertTrue(vm.canGenerate)
        vm.mode = .imageToVideo
        XCTAssertFalse(vm.canGenerate)
        vm.startImageURL = URL(fileURLWithPath: "/tmp/start.png")
        XCTAssertTrue(vm.canGenerate)
        vm.ltxFrames = 50
        vm.negativePrompt = ""
        XCTAssertEqual(vm.ltxRequest.frames, 49)
        XCTAssertFalse(vm.ltxRequest.negativePrompt.isEmpty)
    }
}
