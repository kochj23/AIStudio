//
//  SettingsView.swift
//  AIStudio
//
//  Created by Jordan Koch on 2026-02-19.
//  Copyright © 2026 Jordan Koch. All rights reserved.
//

import SwiftUI
import NovaAIKit

struct SettingsView: View {
    @EnvironmentObject var backendManager: BackendManager
    @EnvironmentObject var settings: AppSettings

    var body: some View {
        TabView {
            BackendSettingsView()
                .tabItem {
                    Label("Backends", systemImage: "server.rack")
                }

            outputSettings
                .tabItem {
                    Label("Output", systemImage: "folder")
                }

            pythonSettings
                .tabItem {
                    Label("Python", systemImage: "terminal")
                }

            defaultsSettings
                .tabItem {
                    Label("Defaults", systemImage: "slider.horizontal.3")
                }

            NovaAISettingsView(ai: AppAI.shared,
                               footer: "When AI is off or no backend answers, the Chat tab's built-in assistant answers the prompt templates (improve prompt, negative prompt, style transfer, describe image). Image, video and audio generation use their own backends (Backends tab).")
                .tabItem {
                    Label("AI", systemImage: "brain.head.profile")
                }

            chatDefaults
                .tabItem {
                    Label("Chat", systemImage: "bubble.left.and.bubble.right")
                }
        }
        .frame(width: 620, height: 560)
    }

    // MARK: - Chat Defaults

    private var chatDefaults: some View {
        Form {
            Section("Chat Defaults") {
                HStack {
                    Text("Temperature")
                    Spacer()
                    TextField("", value: $settings.chatTemperature, format: .number)
                        .frame(width: 60)
                        .textFieldStyle(.roundedBorder)
                }

                HStack {
                    Text("Max Tokens")
                    Spacer()
                    TextField("", value: $settings.chatMaxTokens, format: .number)
                        .frame(width: 80)
                        .textFieldStyle(.roundedBorder)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Default System Prompt")
                    TextEditor(text: $settings.defaultSystemPrompt)
                        .font(.system(size: 11))
                        .frame(height: 80)
                        .border(Color.secondary.opacity(0.3), width: 1)
                }
            }
        }
        .padding()
    }

    // MARK: - Output Settings

    private var outputSettings: some View {
        Form {
            Section("Output Directory") {
                HStack {
                    TextField("Path", text: $settings.outputDirectory)
                        .textFieldStyle(.roundedBorder)

                    Button("Browse...") {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = true
                        panel.canChooseFiles = false
                        panel.canCreateDirectories = true
                        if panel.runModal() == .OK, let url = panel.url {
                            settings.outputDirectory = url.path
                        }
                    }
                }

                Text("Images saved to: {output}/{date}/images/")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section("Auto-Save") {
                Toggle("Automatically save generated images", isOn: $settings.autoSaveImages)
            }
        }
        .padding()
    }

    // MARK: - Python Settings

    private var pythonSettings: some View {
        Form {
            Section("Python Executable") {
                HStack {
                    TextField("Path", text: $settings.pythonPath)
                        .textFieldStyle(.roundedBorder)

                    Button("Browse...") {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = false
                        panel.canChooseFiles = true
                        if panel.runModal() == .OK, let url = panel.url {
                            settings.pythonPath = url.path
                        }
                    }
                }

                Text("Used for MLX native inference (Phase 2)")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .padding()
    }

    // MARK: - Generation Defaults

    private var defaultsSettings: some View {
        Form {
            Section("Default Generation Parameters") {
                HStack {
                    Text("Steps")
                    Spacer()
                    TextField("Steps", value: $settings.defaultSteps, format: .number)
                        .frame(width: 80)
                        .textFieldStyle(.roundedBorder)
                }

                HStack {
                    Text("CFG Scale")
                    Spacer()
                    TextField("CFG", value: $settings.defaultCFGScale, format: .number)
                        .frame(width: 80)
                        .textFieldStyle(.roundedBorder)
                }

                HStack {
                    Text("Width")
                    Spacer()
                    TextField("Width", value: $settings.defaultWidth, format: .number)
                        .frame(width: 80)
                        .textFieldStyle(.roundedBorder)
                }

                HStack {
                    Text("Height")
                    Spacer()
                    TextField("Height", value: $settings.defaultHeight, format: .number)
                        .frame(width: 80)
                        .textFieldStyle(.roundedBorder)
                }

                HStack {
                    Text("Sampler")
                    Spacer()
                    TextField("Sampler", text: $settings.defaultSampler)
                        .frame(width: 160)
                        .textFieldStyle(.roundedBorder)
                }
            }

            Section {
                Button("Reset to Defaults") {
                    settings.resetToDefaults()
                }
            }
        }
        .padding()
    }
}
