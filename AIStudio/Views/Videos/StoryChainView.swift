//
//  StoryChainView.swift
//  AIStudio
//
//  Narrated slideshow: topic → script → one image and one narration per scene (+ music) → MP4.
//
//  Copyright © 2026 Jordan Koch. All rights reserved.
//

import SwiftUI

struct StoryChainView: View {
    @EnvironmentObject var backendManager: BackendManager
    @StateObject private var vm = StoryChainViewModel()

    var body: some View {
        HSplitView {
            Form {
                Section("1 · Topic") {
                    TextField("What is it about?", text: $vm.topic, axis: .vertical).lineLimit(2...5)
                    Stepper("Scenes: \(vm.sceneCount)", value: $vm.sceneCount, in: 2...StoryScript.maxScenes)
                    Button("Write Script") { Task { await vm.writeScript() } }
                        .disabled(vm.topic.trimmingCharacters(in: .whitespaces).isEmpty || vm.isRunning)
                }
                Section("2 · Script (one scene per line: narration | image prompt)") {
                    TextEditor(text: $vm.script)
                        .font(.system(.body, design: .monospaced))
                        .frame(minHeight: 160)
                    Text("\(vm.scenes.count) scene(s)").font(.caption).foregroundColor(.secondary)
                }
                Section("3 · Sound") {
                    Toggle("MLX voice (Kokoro) instead of the macOS voice", isOn: $vm.useMLXVoice)
                    Toggle("Music bed (MusicGen)", isOn: $vm.addMusic)
                    if vm.addMusic { TextField("Music prompt", text: $vm.musicPrompt) }
                }
                Section {
                    if vm.isRunning {
                        ProgressView(value: vm.progress)
                        Button("Cancel") { vm.cancel() }
                    } else {
                        Button("Build Video") { vm.build() }
                            .buttonStyle(.borderedProminent)
                            .disabled(!vm.canBuild)
                    }
                    if !vm.status.isEmpty { Text(vm.status).font(.caption).foregroundColor(.secondary) }
                    if let e = vm.errorMessage { Text(e).font(.caption).foregroundColor(.red).textSelection(.enabled) }
                    Text("Images come from the active image backend; MLX voice and music need the Python audio daemon.")
                        .font(.caption2).foregroundColor(.secondary)
                }
            }
            .formStyle(.grouped)
            .frame(minWidth: 340, idealWidth: 400, maxWidth: 480)

            VideoPreviewView(videoURL: vm.outputURL, isGenerating: vm.isRunning)
                .frame(minWidth: 400)
        }
        .onAppear { vm.configure(with: backendManager) }
    }
}
