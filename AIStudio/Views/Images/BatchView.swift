//
//  BatchView.swift
//  AIStudio
//
//  Batch generation: prompt × seed × model grids, saved ComfyUI workflows as one-click presets, and scheduling
//  the queue for an overnight run.
//
//  Copyright © 2026 Jordan Koch. All rights reserved.
//

import SwiftUI
import UniformTypeIdentifiers

struct BatchView: View {
    @ObservedObject var viewModel: ImageGenerationViewModel
    @ObservedObject var queue: GenerationQueue
    @ObservedObject var presets = WorkflowPresetStore.shared
    var onQueued: () -> Void

    @State private var promptsText = ""
    @State private var seedsText = "random 4"
    @State private var selectedModels: Set<String> = []
    @State private var startAt = GenerationQueue.nextOccurrence(hour: 1, minute: 0)
    @State private var runOvernight = false
    @State private var message: String?
    @State private var error: String?

    private var grid: BatchGrid? {
        guard let seeds = try? BatchGrid.parseSeeds(seedsText) else { return nil }
        return BatchGrid(prompts: BatchGrid.parsePrompts(promptsText), seeds: seeds, models: selectedModels.sorted())
    }

    var body: some View {
        Form {
            Section("Grid: prompt × seed × model") {
                TextEditor(text: $promptsText)
                    .font(.body)
                    .frame(minHeight: 80)
                    .overlay(alignment: .topLeading) {
                        if promptsText.isEmpty {
                            Text("One prompt per line").foregroundColor(.secondary).padding(6).allowsHitTesting(false)
                        }
                    }
                TextField("Seeds", text: $seedsText, prompt: Text("1, 2, 42 · 100-103 · random 4"))
                if !viewModel.availableModels.isEmpty {
                    DisclosureGroup("Models (\(selectedModels.isEmpty ? "current" : "\(selectedModels.count)"))") {
                        ForEach(viewModel.availableModels) { model in
                            Toggle(model.title, isOn: Binding(
                                get: { selectedModels.contains(model.modelName) },
                                set: { on in if on { selectedModels.insert(model.modelName) } else { selectedModels.remove(model.modelName) } }))
                        }
                    }
                }
                HStack {
                    Text(gridSummary).font(.caption).foregroundColor(.secondary)
                    Spacer()
                    Button("Queue Grid") { queueGrid() }
                        .disabled((grid?.count ?? 0) == 0)
                }
            }

            Section("ComfyUI workflow presets") {
                Text("Import a workflow exported with Workflow → Export (API). Use {{prompt}}, {{negative}} and {{seed}} where AIStudio should fill in values. Code-execution, network and file nodes are refused.")
                    .font(.caption).foregroundColor(.secondary)
                ForEach(presets.presets) { preset in
                    HStack {
                        Text(preset.name)
                        Spacer()
                        Button("Run") { run(preset) }
                            .help("Uses the prompt and negative prompt from the Image tab, once per seed above")
                        Button(role: .destructive) { presets.delete(id: preset.id) } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless)
                    }
                }
                Button("Import Workflow…") { importWorkflow() }
            }

            Section("Schedule") {
                Toggle("Hold the queue and start at", isOn: $runOvernight)
                DatePicker("Start", selection: $startAt, displayedComponents: [.date, .hourAndMinute])
                    .disabled(!runOvernight)
                    .labelsHidden()
                if let start = queue.scheduledStart {
                    HStack {
                        Text("Queue starts \(start.formatted(date: .abbreviated, time: .shortened)); the Mac stays awake while it runs.")
                            .font(.caption)
                        Spacer()
                        Button("Start Now") { queue.resume() }
                    }
                }
            }

            if let message { Text(message).foregroundColor(.green) }
            if let error { Text(error).foregroundColor(.red).textSelection(.enabled) }
        }
        .formStyle(.grouped)
        .onAppear {
            if promptsText.isEmpty { promptsText = viewModel.prompt }
        }
    }

    private var gridSummary: String {
        guard let grid else { return "Can't read the seeds." }
        return "\(grid.prompts.count) prompt(s) × \(max(grid.seeds.count, 1)) seed(s) × \(max(grid.models.count, 1)) model(s) = \(grid.count) images"
    }

    private var baseParameters: GenerationParameters {
        GenerationParameters(steps: viewModel.steps, cfgScale: viewModel.cfgScale, width: viewModel.width,
                             height: viewModel.height, seed: -1, samplerName: viewModel.samplerName, batchSize: 1,
                             checkpointName: viewModel.selectedCheckpoint.isEmpty ? nil : viewModel.selectedCheckpoint)
    }

    private func applySchedule() {
        if runOvernight { queue.schedule(at: startAt) }
    }

    private func queueGrid() {
        do {
            let seeds = try BatchGrid.parseSeeds(seedsText)
            let grid = BatchGrid(prompts: BatchGrid.parsePrompts(promptsText).map(SecurityUtils.sanitizePrompt),
                                 seeds: seeds, models: selectedModels.sorted())
            if runOvernight { queue.pause() }
            let n = try queue.enqueueGrid(grid, negativePrompt: SecurityUtils.sanitizePrompt(viewModel.negativePrompt),
                                          parameters: baseParameters)
            applySchedule()
            error = nil
            message = "Queued \(n) images."
            onQueued()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func run(_ preset: WorkflowPreset) {
        do {
            let seeds = try BatchGrid.parseSeeds(seedsText)
            if runOvernight { queue.pause() }
            let n = try queue.enqueueWorkflow(preset, prompt: SecurityUtils.sanitizePrompt(viewModel.prompt),
                                              negativePrompt: SecurityUtils.sanitizePrompt(viewModel.negativePrompt), seeds: seeds)
            applySchedule()
            error = nil
            message = "Queued \(n) run(s) of \(preset.name)."
            onQueued()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func importWorkflow() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            guard (attrs[.size] as? Int ?? 0) <= WorkflowSanitizer.maxBytes else {
                throw BatchError.invalidWorkflow("larger than 2 MB")
            }
            let preset = try presets.importWorkflow(try Data(contentsOf: url), name: url.deletingPathExtension().lastPathComponent)
            error = nil
            message = "Saved preset \(preset.name)."
        } catch {
            self.error = error.localizedDescription
        }
    }
}
