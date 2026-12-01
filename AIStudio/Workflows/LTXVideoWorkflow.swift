//
//  LTXVideoWorkflow.swift
//  AIStudio
//
//  Image-to-video with Lightricks LTX-Video through ComfyUI's built-in LTXV nodes (no custom nodes needed):
//  checkpoint + T5 text encoder → LTXVImgToVideo (the start image conditions the first frame) → LTXVConditioning
//  (frame rate) → SamplerCustomAdvanced with LTXVScheduler → VAEDecode → SaveImage (one PNG per frame). AIStudio
//  turns the frames into an MP4 with AVFoundation, like the AnimateDiff path.
//
//  Copyright © 2026 Jordan Koch. All rights reserved.
//

import Foundation

struct LTXVideoRequest: Equatable {
    var prompt: String
    var negativePrompt = "worst quality, inconsistent motion, blurry, jittery, distorted"
    var width = 768
    var height = 512
    /// Frames; LTX-Video wants 8·n + 1.
    var frames = 97
    var fps = 24
    var steps = 30
    var cfg = 3.0
    var seed = -1
    /// How strongly the start image is kept in the first frame (0–1).
    var imageStrength = 1.0
    var checkpoint = "ltx-video-2b-v0.9.5.safetensors"
    var textEncoder = "t5xxl_fp16.safetensors"

    /// Snaps to what the model accepts: sides multiple of 32 (256–1280), frames 8·n + 1 (9–257), sane steps/cfg.
    func normalized() -> LTXVideoRequest {
        var r = self
        func side(_ v: Int) -> Int { min(1280, max(256, (v / 32) * 32)) }
        r.width = side(width)
        r.height = side(height)
        r.frames = min(257, max(9, ((frames - 1) / 8) * 8 + 1))
        r.fps = min(60, max(1, fps))
        r.steps = min(100, max(1, steps))
        r.cfg = min(20, max(1, cfg))
        r.imageStrength = min(1, max(0, imageStrength))
        return r
    }
}

enum LTXVideoWorkflow {
    /// ComfyUI node types the workflow needs (ComfyUI ≥ 0.3 ships them).
    static let requiredNodes = ["LTXVImgToVideo", "LTXVConditioning", "LTXVScheduler", "SamplerCustomAdvanced",
                                "CFGGuider", "RandomNoise", "KSamplerSelect", "CLIPLoader", "LoadImage"]

    /// API-format workflow for an uploaded start image (`imageName` as returned by /upload/image).
    static func build(_ request: LTXVideoRequest, imageName: String, seed: Int) -> [String: Any] {
        let r = request.normalized()
        return [
            "1": ["class_type": "CheckpointLoaderSimple", "inputs": ["ckpt_name": r.checkpoint]],
            "2": ["class_type": "CLIPLoader", "inputs": ["clip_name": r.textEncoder, "type": "ltxv"]],
            "3": ["class_type": "CLIPTextEncode", "inputs": ["text": r.prompt, "clip": ["2", 0]] as [String: Any]],
            "4": ["class_type": "CLIPTextEncode", "inputs": ["text": r.negativePrompt, "clip": ["2", 0]] as [String: Any]],
            "5": ["class_type": "LoadImage", "inputs": ["image": imageName]],
            "6": ["class_type": "LTXVImgToVideo", "inputs": [
                "positive": ["3", 0], "negative": ["4", 0], "vae": ["1", 2], "image": ["5", 0],
                "width": r.width, "height": r.height, "length": r.frames, "batch_size": 1, "strength": r.imageStrength,
            ] as [String: Any]],
            "7": ["class_type": "LTXVConditioning", "inputs": ["positive": ["6", 0], "negative": ["6", 1], "frame_rate": Double(r.fps)] as [String: Any]],
            "8": ["class_type": "LTXVScheduler", "inputs": [
                "steps": r.steps, "max_shift": 2.05, "base_shift": 0.95, "stretch": true, "terminal": 0.1, "latent": ["6", 2],
            ] as [String: Any]],
            "9": ["class_type": "KSamplerSelect", "inputs": ["sampler_name": "euler"]],
            "10": ["class_type": "RandomNoise", "inputs": ["noise_seed": seed]],
            "11": ["class_type": "CFGGuider", "inputs": ["model": ["1", 0], "positive": ["7", 0], "negative": ["7", 1], "cfg": r.cfg] as [String: Any]],
            "12": ["class_type": "SamplerCustomAdvanced", "inputs": [
                "noise": ["10", 0], "guider": ["11", 0], "sampler": ["9", 0], "sigmas": ["8", 0], "latent_image": ["6", 2],
            ] as [String: Any]],
            "13": ["class_type": "VAEDecode", "inputs": ["samples": ["12", 0], "vae": ["1", 2]] as [String: Any]],
            "14": ["class_type": "SaveImage", "inputs": ["images": ["13", 0], "filename_prefix": "AIStudio_ltxv"] as [String: Any]],
        ]
    }

    /// What's missing on the server for this request, in words a user can act on (empty = ready).
    static func missing(nodes available: Set<String>, checkpoints: [String], textEncoders: [String], request: LTXVideoRequest) -> [String] {
        var out: [String] = []
        let absentNodes = requiredNodes.filter { !available.contains($0) }
        if !absentNodes.isEmpty { out.append("ComfyUI is missing the LTXV nodes (\(absentNodes.joined(separator: ", "))): update ComfyUI.") }
        if !checkpoints.contains(request.checkpoint) {
            out.append("Checkpoint \(request.checkpoint) not found: put an LTX-Video checkpoint (e.g. Lightricks/LTX-Video ltx-video-2b-v0.9.5.safetensors) in ComfyUI/models/checkpoints.")
        }
        if !textEncoders.contains(request.textEncoder) {
            out.append("Text encoder \(request.textEncoder) not found: put t5xxl_fp16.safetensors in ComfyUI/models/text_encoders (or clip).")
        }
        return out
    }
}
