//
//  StoryChain.swift
//  AIStudio
//
//  Prompt → script → images + narration (+ music) → video. A narrated slideshow built from the pieces AIStudio
//  already has: the AI backend writes the script (or the user does when AI is off), the active image backend draws
//  each scene, narration comes from MLX TTS (Kokoro) or the built-in macOS voice, MusicGen optionally adds a quiet
//  bed, and AVFoundation assembles the MP4.
//
//  Copyright © 2026 Jordan Koch. All rights reserved.
//

import AVFoundation
import AppKit

struct StoryScene: Equatable {
    var narration: String
    var imagePrompt: String
}

enum StoryScript {
    static let maxScenes = 20

    /// One scene per line: "narration | image prompt". A line without "|" uses its text for both.
    /// Numbering and bullets the model adds ("1.", "-", "Scene 2:") are stripped.
    static func parse(_ text: String) -> [StoryScene] {
        let scenes = text.components(separatedBy: .newlines).compactMap { raw -> StoryScene? in
            var line = raw.trimmingCharacters(in: .whitespaces)
            line = line.replacingOccurrences(of: #"^(scene\s*\d+\s*[:.)-]|\d+\s*[.):-]|[-*•])\s*"#, with: "",
                                             options: [.regularExpression, .caseInsensitive])
            guard !line.isEmpty, !line.hasPrefix("```") else { return nil }
            let parts = line.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            let narration = parts[0]
            guard !narration.isEmpty else { return nil }
            let image = parts.count > 1 && !parts[1].isEmpty ? parts[1] : narration
            return StoryScene(narration: String(narration.prefix(600)), imagePrompt: String(image.prefix(400)))
        }
        return Array(scenes.prefix(maxScenes))
    }

    /// Without AI: every sentence of the user's text becomes a scene.
    static func fromSentences(_ text: String) -> [StoryScene] {
        var out: [StoryScene] = []
        text.enumerateSubstrings(in: text.startIndex..., options: .bySentences) { s, _, _, _ in
            let t = (s ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { out.append(StoryScene(narration: t, imagePrompt: t)) }
        }
        return Array(out.prefix(maxScenes))
    }

    static let system = """
    You write short narrated slideshows. Reply with exactly one scene per line and nothing else, in the form:
    narration sentence | image prompt
    The narration is one or two spoken sentences. The image prompt describes a single still picture for Stable \
    Diffusion (subject, setting, lighting, style). No numbering, no headings, no quotes.
    """

    static func prompt(topic: String, scenes: Int) -> String {
        "Write \(min(max(scenes, 2), maxScenes)) scenes about: \(topic)"
    }
}

// MARK: - Narration

enum Narrator {
    /// Speaks `text` with the built-in macOS voice into an audio file (CAF). Works offline with no Python.
    static func systemVoice(_ text: String, to url: URL, voice: AVSpeechSynthesisVoice? = AVSpeechSynthesisVoice(language: "en-US")) async throws -> URL {
        let synthesizer = AVSpeechSynthesizer()
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        final class Sink: @unchecked Sendable {
            var file: AVAudioFile?
            var error: Error?
            var finished = false
        }
        let sink = Sink()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            synthesizer.write(utterance) { buffer in
                guard !sink.finished else { return }
                guard let pcm = buffer as? AVAudioPCMBuffer, pcm.frameLength > 0 else {
                    sink.finished = true
                    if let error = sink.error { continuation.resume(throwing: error) }
                    else if sink.file == nil { continuation.resume(throwing: AudioError.noAudioReturned) }
                    else { continuation.resume() }
                    return
                }
                do {
                    if sink.file == nil {
                        sink.file = try AVAudioFile(forWriting: url, settings: pcm.format.settings,
                                                    commonFormat: pcm.format.commonFormat, interleaved: pcm.format.isInterleaved)
                    }
                    try sink.file?.write(from: pcm)
                } catch {
                    sink.error = error
                }
            }
        }
        _ = synthesizer   // keep it alive until the last buffer
        sink.file = nil   // closes the file
        return url
    }
}

// MARK: - Assembly

struct Slide {
    let image: URL
    let narration: URL
}

enum SlideshowAssembler {
    /// Pause after each line of narration.
    static let gap: Double = 0.6

    /// Builds an MP4: each image is shown for its narration plus a short gap; narration plays in sequence and an
    /// optional music bed loops underneath at `musicVolume`.
    static func assemble(_ slides: [Slide], music: URL?, musicVolume: Float = 0.2,
                         size: CGSize = CGSize(width: 1024, height: 576), to output: URL) async throws -> URL {
        guard !slides.isEmpty else { throw BackendError.noImagesReturned }
        var durations: [Double] = []
        for slide in slides {
            let d = try await AVURLAsset(url: slide.narration).load(.duration).seconds
            durations.append(max(1.0, d) + gap)
        }
        // 1) Silent video: one frame at each slide's start and a final frame at the end (H.264 holds frames).
        let videoOnly = output.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString)-video.mp4")
        defer { try? FileManager.default.removeItem(at: videoOnly) }
        try await writeStills(slides.map(\.image), durations: durations, size: size, to: videoOnly)

        // 2) Composition: video + narration in sequence + music bed.
        let composition = AVMutableComposition()
        // Keep every source asset alive: a track only weakly references its asset, and inserting from a track whose
        // asset is gone fails with -11800/-12780.
        let videoAsset = AVURLAsset(url: videoOnly)
        let video = try await videoAsset.loadTracks(withMediaType: .video)
        guard let sourceVideo = video.first,
              let videoTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let voiceTrack = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw BackendError.backendSpecific("Could not build the video composition.")
        }
        let total = CMTime(seconds: durations.reduce(0, +), preferredTimescale: 600)
        // The writer's track ends at the last frame's timestamp; stretch it to the exact narration length.
        let sourceRange = try await sourceVideo.load(.timeRange)
        try videoTrack.insertTimeRange(sourceRange, of: sourceVideo, at: .zero)
        if sourceRange.duration != total {
            videoTrack.scaleTimeRange(CMTimeRange(start: .zero, duration: sourceRange.duration), toDuration: total)
        }

        var cursor = CMTime.zero
        var voiceAssets: [AVURLAsset] = []
        for (slide, duration) in zip(slides, durations) {
            let asset = AVURLAsset(url: slide.narration)
            voiceAssets.append(asset)
            if let audio = try await asset.loadTracks(withMediaType: .audio).first {
                let length = try await asset.load(.duration)
                try voiceTrack.insertTimeRange(CMTimeRange(start: .zero, duration: length), of: audio, at: cursor)
            }
            cursor = cursor + CMTime(seconds: duration, preferredTimescale: 600)
        }

        var audioMix: AVMutableAudioMix?
        let musicAsset = music.map { AVURLAsset(url: $0) }
        if let musicAsset, let musicSource = try await musicAsset.loadTracks(withMediaType: .audio).first,
           let musicTrack = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            let musicLength = try await musicAsset.load(.duration)
            if musicLength.seconds > 0.1 {
                var at = CMTime.zero
                while at < total {   // loop the bed to cover the whole video
                    let chunk = CMTimeMinimum(musicLength, total - at)
                    try musicTrack.insertTimeRange(CMTimeRange(start: .zero, duration: chunk), of: musicSource, at: at)
                    at = at + chunk
                }
                let params = AVMutableAudioMixInputParameters(track: musicTrack)
                params.setVolume(musicVolume, at: .zero)
                let mix = AVMutableAudioMix()
                mix.inputParameters = [params]
                audioMix = mix
            }
        }

        try? FileManager.default.removeItem(at: output)
        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else {
            throw BackendError.backendSpecific("Video export is not available.")
        }
        export.audioMix = audioMix
        if #available(macOS 15, *) {
            try await export.export(to: output, as: .mp4)
        } else {
            export.outputURL = output
            export.outputFileType = .mp4
            await export.export()
            if let error = export.error { throw error }
        }
        withExtendedLifetime((videoAsset, voiceAssets, musicAsset)) {}
        return output
    }

    /// Aspect-fills an image into a pixel buffer of `size`.
    static func pixelBuffer(for image: NSImage, size: CGSize) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferCGImageCompatibilityKey: true, kCVPixelBufferCGBitmapContextCompatibilityKey: true]
        guard CVPixelBufferCreate(kCFAllocatorDefault, Int(size.width), Int(size.height), kCVPixelFormatType_32ARGB,
                                  attrs as CFDictionary, &buffer) == kCVReturnSuccess, let buffer,
              let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: Int(size.width), height: Int(size.height),
                                  bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue) else { return nil }
        ctx.setFillColor(.black)
        ctx.fill(CGRect(origin: .zero, size: size))
        let scale = max(size.width / CGFloat(cg.width), size.height / CGFloat(cg.height))
        let w = CGFloat(cg.width) * scale, h = CGFloat(cg.height) * scale
        ctx.draw(cg, in: CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h))
        return buffer
    }

    private static func writeStills(_ images: [URL], durations: [Double], size: CGSize, to url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height),
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? BackendError.backendSpecific("Could not start the video writer.") }
        writer.startSession(atSourceTime: .zero)
        // Stills at a steady 2 fps: cheap for H.264 (repeated frames) and scrubs cleanly in any player.
        let fps = 2.0
        let total = durations.reduce(0, +)
        var starts: [Double] = []
        var acc = 0.0
        for d in durations { starts.append(acc); acc += d }
        var buffers: [CVPixelBuffer] = []
        for url in images {
            guard let image = NSImage(contentsOf: url), let buffer = pixelBuffer(for: image, size: size) else {
                throw BackendError.invalidImageData
            }
            buffers.append(buffer)
        }
        let frameCount = Int((total * fps).rounded(.up))
        for frame in 0...frameCount {
            let t = min(Double(frame) / fps, total)
            let slide = max(0, (starts.lastIndex { $0 <= t } ?? 0))
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 5_000_000) }
            adaptor.append(buffers[slide], withPresentationTime: CMTime(seconds: t, preferredTimescale: 600))
            if t >= total { break }
        }
        let t = total
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(seconds: t, preferredTimescale: 600))
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? BackendError.backendSpecific("Video writing failed.") }
    }
}
