//
//  VideoGenerationViewModel.swift
//  AIStudio
//
//  Created by Jordan Koch on 2026-02-19.
//  Copyright © 2026 Jordan Koch. All rights reserved.
//

import Foundation
import Combine
import AppKit
import AVFoundation

@MainActor
class VideoGenerationViewModel: ObservableObject {
    @Published var prompt: String = ""
    @Published var negativePrompt: String = ""
    @Published var frameCount: Int = 16
    @Published var fps: Int = 8
    @Published var steps: Int = 20
    @Published var cfgScale: Double = 7.0
    @Published var width: Int = 512
    @Published var height: Int = 512
    @Published var seed: Int = -1

    enum Mode: String, CaseIterable, Identifiable {
        case textToVideo = "Text → Video (AnimateDiff)"
        case imageToVideo = "Image → Video (LTX-Video)"
        case story = "Narrated Slideshow"
        var id: String { rawValue }
    }
    @Published var mode: Mode = .textToVideo
    /// Start frame for image-to-video (a gallery image or any PNG/JPEG the user picks).
    @Published var startImageURL: URL?
    @Published var ltxFrames: Int = 97
    @Published var imageStrength: Double = 1.0

    @Published var isGenerating: Bool = false
    @Published var progress: Double = 0.0
    @Published var statusMessage: String = ""
    @Published var errorMessage: String?

    @Published var generatedVideoURL: URL?

    private weak var backendManager: BackendManager?
    private var generationTask: Task<Void, Never>?

    var canGenerate: Bool {
        !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isGenerating
            && (mode == .textToVideo || startImageURL != nil)
    }

    func configure(with backendManager: BackendManager) {
        self.backendManager = backendManager
    }

    func generate() {
        guard canGenerate else { return }

        // Video generation uses ComfyUI with AnimateDiff workflow
        guard let backendManager,
              backendManager.backends[.comfyUI]?.status.isConnected == true else {
            errorMessage = "ComfyUI must be connected for video generation."
            return
        }

        isGenerating = true
        progress = 0.0
        errorMessage = nil
        statusMessage = "Generating video..."

        if mode == .imageToVideo {
            generationTask = Task { await runImageToVideo() }
            return
        }

        generationTask = Task {
            do {
                let comfyService = ComfyUIService(baseURL: AppSettings.shared.comfyUIURL)

                statusMessage = "Submitting AnimateDiff workflow..."

                let result = try await comfyService.generateVideo(
                    prompt: prompt,
                    negativePrompt: negativePrompt,
                    frameCount: frameCount,
                    steps: steps,
                    cfgScale: cfgScale,
                    samplerName: "euler_ancestral",
                    width: width,
                    height: height,
                    seed: seed
                )

                guard !result.images.isEmpty else {
                    throw BackendError.noImagesReturned
                }

                // Combine frames into MP4 video
                if result.images.count > 1 {
                    statusMessage = "Combining \(result.images.count) frames into video..."
                    let videoURL = try await combineFramesToVideo(result.images)
                    generatedVideoURL = videoURL
                    statusMessage = "Video generated (\(result.images.count) frames, \(result.metadata.formattedTime))"
                } else {
                    // Single frame — AnimateDiff might not have produced animation.
                    // Still combine into a short video so AVPlayer can display it.
                    statusMessage = "Combining frames into video..."
                    let videoURL = try await combineFramesToVideo(result.images)
                    generatedVideoURL = videoURL
                    statusMessage = "Done — only 1 frame returned (check AnimateDiff setup)"
                }

                logInfo("Video generated: \(result.images.count) frames", category: "VideoGen")
            } catch is CancellationError {
                statusMessage = "Cancelled"
            } catch {
                errorMessage = error.localizedDescription
                statusMessage = "Failed"
                logError("Video generation failed: \(error.localizedDescription)", category: "VideoGen")
            }

            isGenerating = false
        }
    }

    func cancelGeneration() {
        generationTask?.cancel()
        generationTask = nil
        isGenerating = false
        statusMessage = "Cancelled"
    }

    /// The LTX-Video request for the current settings (exposed for tests).
    var ltxRequest: LTXVideoRequest {
        LTXVideoRequest(prompt: prompt,
                        negativePrompt: negativePrompt.isEmpty ? LTXVideoRequest(prompt: "").negativePrompt : negativePrompt,
                        width: width, height: height, frames: ltxFrames, fps: fps, steps: steps,
                        cfg: cfgScale, seed: seed, imageStrength: imageStrength).normalized()
    }

    private func runImageToVideo() async {
        do {
            guard let url = startImageURL else { throw BackendError.invalidImageData }
            let data = try Data(contentsOf: url)
            guard ImageUtils.validateImageData(data) else { throw BackendError.invalidImageData }
            let comfy = ComfyUIService(baseURL: AppSettings.shared.comfyUIURL)
            let request = ltxRequest
            statusMessage = "Running LTX-Video (\(request.frames) frames at \(request.width)×\(request.height))..."
            let started = Date()
            let result = try await comfy.imageToVideo(request, image: data)
            guard !result.frames.isEmpty else { throw BackendError.noImagesReturned }
            statusMessage = "Combining \(result.frames.count) frames into video..."
            generatedVideoURL = try await combineFramesToVideo(result.frames)
            statusMessage = String(format: "Video generated (%d frames, seed %d, %.0fs)", result.frames.count, result.seed, Date().timeIntervalSince(started))
            logInfo("LTX image-to-video: \(result.frames.count) frames", category: "VideoGen")
        } catch is CancellationError {
            statusMessage = "Cancelled"
        } catch {
            errorMessage = error.localizedDescription
            statusMessage = "Failed"
            logError("Image-to-video failed: \(error.localizedDescription)", category: "VideoGen")
        }
        isGenerating = false
    }

    // MARK: - Private

    private func combineFramesToVideo(_ frames: [GeneratedImage]) async throws -> URL {
        let outputDir = FileOrganizer.outputDirectory(for: "videos")
        try FileManager.default.createDirectory(atPath: outputDir, withIntermediateDirectories: true)

        let filename = FileOrganizer.uniqueVideoFilename(prompt: prompt)
        let outputPath = "\(outputDir)/\(filename)"
        let outputURL = URL(fileURLWithPath: outputPath)

        // Use AVAssetWriter to combine frames into MP4
        guard let firstFrame = frames.first?.nsImage else {
            throw BackendError.noImagesReturned
        }

        let size = firstFrame.size
        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
        ]

        let writerInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: writerInput,
            sourcePixelBufferAttributes: nil
        )

        writer.add(writerInput)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)

        _ = CMTime(value: 1, timescale: CMTimeScale(fps))

        for (index, frame) in frames.enumerated() {
            guard let nsImage = frame.nsImage,
                  let pixelBuffer = nsImage.pixelBuffer() else {
                continue
            }

            while !writerInput.isReadyForMoreMediaData {
                try await Task.sleep(nanoseconds: 10_000_000) // 10ms
            }

            let presentationTime = CMTime(value: CMTimeValue(index), timescale: CMTimeScale(fps))
            adaptor.append(pixelBuffer, withPresentationTime: presentationTime)
        }

        writerInput.markAsFinished()
        await writer.finishWriting()

        return outputURL
    }
}

// MARK: - NSImage to CVPixelBuffer

extension NSImage {
    func pixelBuffer() -> CVPixelBuffer? {
        let width = Int(size.width)
        let height = Int(size.height)

        var pixelBuffer: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
        ]

        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height,
            kCVPixelFormatType_32ARGB, attrs as CFDictionary, &pixelBuffer
        )

        guard status == kCVReturnSuccess, let buffer = pixelBuffer else { return nil }

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }

        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer),
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue
        ) else { return nil }

        guard let cgImage = self.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return nil
        }

        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        return buffer
    }
}
