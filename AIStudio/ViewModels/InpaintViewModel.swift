//
//  InpaintViewModel.swift
//  AIStudio
//
//  State for the inpaint / outpaint canvas: strokes, brush, outpaint padding and the ComfyUI run.
//
//  Copyright © 2026 Jordan Koch. All rights reserved.
//

import AppKit

@MainActor
final class InpaintViewModel: ObservableObject {
    @Published private(set) var imageURL: URL
    @Published private(set) var pixelSize: CGSize = .zero
    @Published var strokes: [InpaintStroke] = []
    @Published var brushRadius: CGFloat = 32
    @Published var erasing = false
    @Published var request = InpaintRequest(prompt: "")
    @Published var checkpoints: [String] = []
    @Published private(set) var isRunning = false
    @Published var status = ""
    @Published var errorMessage: String?
    @Published private(set) var resultURL: URL?

    private var task: Task<Void, Never>?

    init(imageURL: URL, prompt: String = "") {
        self.imageURL = imageURL
        request.prompt = prompt
        loadSize()
    }

    private func loadSize() {
        if let size = InpaintMask.pixelSize(of: imageURL) { pixelSize = CGSize(width: size.width, height: size.height) }
    }

    // MARK: Painting

    func begin(at p: CGPoint) { strokes.append(InpaintStroke(points: [p], radius: brushRadius, erase: erasing)) }
    func extend(to p: CGPoint) {
        guard !strokes.isEmpty else { return begin(at: p) }
        strokes[strokes.count - 1].points.append(p)
    }
    func undo() { if !strokes.isEmpty { strokes.removeLast() } }
    func clear() { strokes.removeAll() }

    var canGenerate: Bool {
        !isRunning && !request.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (strokes.contains { !$0.erase } || request.normalized().isOutpaint)
    }

    // MARK: Running

    func loadCheckpoints() async {
        let comfy = ComfyUIService(baseURL: AppSettings.shared.comfyUIURL)
        let all = (try? await comfy.options(node: "CheckpointLoaderSimple", input: "ckpt_name")) ?? []
        // Video checkpoints can't inpaint stills.
        checkpoints = all.filter { $0.hasSuffix(".safetensors") && !$0.lowercased().contains("ltx") && !$0.lowercased().contains("wan") }
        if !checkpoints.isEmpty, !checkpoints.contains(request.checkpoint) { request.checkpoint = checkpoints[0] }
    }

    /// The mask and image PNG that will be uploaded (exposed for tests).
    func payload() throws -> (image: Data, mask: Data) {
        let w = Int(pixelSize.width), h = Int(pixelSize.height)
        guard w > 0, h > 0,
              let source = CGImageSourceCreateWithURL(imageURL as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let imagePNG = InpaintMask.png(cg) else { throw BackendError.invalidImageData }
        guard let mask = InpaintMask.render(strokes, width: w, height: h), let maskPNG = InpaintMask.png(mask) else {
            throw BackendError.invalidImageData
        }
        if !request.normalized().isOutpaint && InpaintMask.coverage(mask) == 0 {
            throw BackendError.backendSpecific("Paint over the area to regenerate, or add outpaint padding.")
        }
        return (imagePNG, maskPNG)
    }

    func generate() {
        guard canGenerate else { return }
        isRunning = true
        errorMessage = nil
        status = request.normalized().isOutpaint ? "Outpainting…" : "Inpainting…"
        task = Task {
            do {
                let (image, mask) = try payload()
                let comfy = ComfyUIService(baseURL: AppSettings.shared.comfyUIURL)
                let started = Date()
                let r = request.normalized()
                let result = try await comfy.inpaint(r, image: image, mask: mask)
                guard let first = result.images.first else { throw BackendError.noImagesReturned }
                let path = try FileOrganizer.saveGeneratedImage(first.imageData, prompt: r.prompt, seed: result.seed)
                var metadata = GenerationMetadata(prompt: r.prompt, negativePrompt: r.negativePrompt, steps: r.steps,
                                                  samplerName: r.isOutpaint ? "outpaint" : "inpaint", cfgScale: r.cfg,
                                                  width: Int(pixelSize.width) + r.padLeft + r.padRight,
                                                  height: Int(pixelSize.height) + r.padTop + r.padBottom,
                                                  seed: result.seed, backendName: "ComfyUI",
                                                  generationTime: Date().timeIntervalSince(started))
                metadata.model = r.checkpoint
                FileOrganizer.saveMetadata(metadata, alongside: path)
                resultURL = URL(fileURLWithPath: path)
                status = String(format: "Done in %.0fs (seed %d), saved to the gallery.", metadata.generationTime, result.seed)
            } catch is CancellationError {
                status = "Cancelled"
            } catch {
                errorMessage = error.localizedDescription
                status = ""
            }
            isRunning = false
        }
    }

    func cancel() {
        task?.cancel()
        Task { try? await ComfyUIService(baseURL: AppSettings.shared.comfyUIURL).cancel() }
    }

    /// Keep editing from the result (e.g. outpaint again, then fix a detail).
    func continueFromResult() {
        guard let resultURL else { return }
        imageURL = resultURL
        self.resultURL = nil
        strokes = []
        request.padLeft = 0; request.padTop = 0; request.padRight = 0; request.padBottom = 0
        loadSize()
    }
}
