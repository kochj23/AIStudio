//
//  InpaintCanvasView.swift
//  AIStudio
//
//  Paint a mask over a gallery image and regenerate just that region, or extend the canvas (outpaint).
//
//  Copyright © 2026 Jordan Koch. All rights reserved.
//

import SwiftUI

struct InpaintCanvasView: View {
    @StateObject private var vm: InpaintViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var dragging = false

    init(imageURL: URL, prompt: String = "") {
        _vm = StateObject(wrappedValue: InpaintViewModel(imageURL: imageURL, prompt: prompt))
    }

    var body: some View {
        HSplitView {
            canvas.frame(minWidth: 480, minHeight: 420)
            controls.frame(minWidth: 280, idealWidth: 300, maxWidth: 340)
        }
        .task { await vm.loadCheckpoints() }
    }

    private var canvas: some View {
        GeometryReader { geo in
            let rect = InpaintGeometry.fittedRect(image: vm.pixelSize, in: geo.size)
            let scale = rect.width / max(vm.pixelSize.width, 1)
            ZStack(alignment: .topLeading) {
                Color.black.opacity(0.85)
                if let image = NSImage(contentsOf: vm.resultURL ?? vm.imageURL) {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
                        .frame(width: geo.size.width, height: geo.size.height)
                }
                if vm.resultURL == nil {
                    Canvas { ctx, _ in
                        for stroke in vm.strokes {
                            var path = Path()
                            let pts = stroke.points.map { CGPoint(x: rect.minX + $0.x * scale, y: rect.minY + $0.y * scale) }
                            path.addLines(pts.count == 1 ? [pts[0], pts[0]] : pts)
                            ctx.stroke(path, with: .color(stroke.erase ? .black.opacity(0.6) : .red.opacity(0.45)),
                                       style: StrokeStyle(lineWidth: stroke.radius * 2 * scale, lineCap: .round, lineJoin: .round))
                        }
                        // Outpaint preview: dashed outline of the extended canvas.
                        let r = vm.request.normalized()
                        if r.isOutpaint {
                            let outer = CGRect(x: rect.minX - CGFloat(r.padLeft) * scale, y: rect.minY - CGFloat(r.padTop) * scale,
                                               width: rect.width + CGFloat(r.padLeft + r.padRight) * scale,
                                               height: rect.height + CGFloat(r.padTop + r.padBottom) * scale)
                            ctx.stroke(Path(outer), with: .color(.yellow), style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                        }
                    }
                    .gesture(DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard let p = InpaintGeometry.imagePoint(value.location, image: vm.pixelSize, view: geo.size) else { return }
                            if dragging { vm.extend(to: p) } else { vm.begin(at: p); dragging = true }
                        }
                        .onEnded { _ in dragging = false })
                }
            }
        }
    }

    private var controls: some View {
        Form {
            Section("Mask") {
                Picker("Tool", selection: $vm.erasing) {
                    Text("Brush").tag(false)
                    Text("Eraser").tag(true)
                }.pickerStyle(.segmented)
                Slider(value: $vm.brushRadius, in: 4...200) { Text("Size") }
                HStack {
                    Button("Undo") { vm.undo() }.disabled(vm.strokes.isEmpty)
                    Button("Clear") { vm.clear() }.disabled(vm.strokes.isEmpty)
                }
            }
            Section("Outpaint (pixels)") {
                Stepper("Left \(vm.request.padLeft)", value: $vm.request.padLeft, in: 0...1024, step: 64)
                Stepper("Right \(vm.request.padRight)", value: $vm.request.padRight, in: 0...1024, step: 64)
                Stepper("Top \(vm.request.padTop)", value: $vm.request.padTop, in: 0...1024, step: 64)
                Stepper("Bottom \(vm.request.padBottom)", value: $vm.request.padBottom, in: 0...1024, step: 64)
            }
            Section("Prompt") {
                TextField("What should appear", text: $vm.request.prompt, axis: .vertical).lineLimit(2...4)
                TextField("Negative", text: $vm.request.negativePrompt)
                if !vm.checkpoints.isEmpty {
                    Picker("Model", selection: $vm.request.checkpoint) {
                        ForEach(vm.checkpoints, id: \.self) { Text($0).tag($0) }
                    }
                }
                Slider(value: $vm.request.denoise, in: 0.05...1) { Text("Strength \(vm.request.denoise, specifier: "%.2f")") }
                Stepper("Steps \(vm.request.steps)", value: $vm.request.steps, in: 1...100)
                TextField("Seed (-1 = random)", value: $vm.request.seed, format: .number)
            }
            Section {
                if vm.isRunning {
                    HStack { ProgressView().controlSize(.small); Button("Cancel") { vm.cancel() } }
                } else if vm.resultURL != nil {
                    Button("Keep Editing the Result") { vm.continueFromResult() }
                } else {
                    Button("Regenerate") { vm.generate() }
                        .buttonStyle(.borderedProminent)
                        .disabled(!vm.canGenerate)
                }
                if !vm.status.isEmpty { Text(vm.status).font(.caption).foregroundColor(.secondary) }
                if let e = vm.errorMessage { Text(e).font(.caption).foregroundColor(.red).textSelection(.enabled) }
                Text("Needs ComfyUI. Only the painted area (and new outpaint border) changes; everything else is pasted back untouched.")
                    .font(.caption2).foregroundColor(.secondary)
                Button("Close") { dismiss() }
            }
        }
        .formStyle(.grouped)
    }
}
