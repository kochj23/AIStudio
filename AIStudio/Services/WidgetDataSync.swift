//
//  WidgetDataSync.swift
//  AIStudio
//
//  Created by Jordan Koch on 2026-02-19.
//  Copyright © 2026 Jordan Koch. All rights reserved.
//

import Foundation
import WidgetKit
import NovaAIKit

/// Syncs main app state to the widget via shared Application Support directory.
final class WidgetDataSyncService: Sendable {
    static let shared = WidgetDataSyncService()

    private let dataFileName = "widget_data.json"
    private let appSupportFolder = "AIStudio"
    private let appGroupIdentifier = "group.com.jkoch.aistudio"

    private var containerURL: URL? {
        if let groupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier) {
            return groupURL
        }
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return appSupport.appendingPathComponent(appSupportFolder, isDirectory: true)
    }

    private var dataFileURL: URL? {
        containerURL?.appendingPathComponent(dataFileName)
    }

    private init() {}

    /// Update widget data from current app state
    @MainActor
    func syncFromAppState(
        backendManager: BackendManager,
        ai: NovaAI,
        lastGenerationType: String? = nil,
        totalGenerations: Int = 0
    ) {
        var data = WidgetData()
        // Image backend info
        if let activeBackend = backendManager.backends.first(where: { $0.value.status == .connected }) {
            data.imageBackendName = activeBackend.key.displayName
            data.imageBackendConnected = true
        } else {
            data.imageBackendName = nil
            data.imageBackendConnected = false
        }

        // AI (chat) backend info
        if ai.status.isReachable, let active = ai.status.activeBackend {
            data.llmBackendName = active.displayName
            data.llmBackendConnected = true
            data.ollamaModel = ai.status.activeModel
        } else {
            data.llmBackendName = ai.isEnabled ? nil : "AI off"
            data.llmBackendConnected = false
            data.ollamaModel = nil
        }

        // Count all backends (image backends + the AI backends probed by NovaAIKit)
        let imageOnline = backendManager.backends.values.filter { $0.status == .connected }.count
        let aiOnline = ai.status.reachability.values.filter { $0 }.count
        data.backendsOnline = imageOnline + aiOnline
        data.backendsTotal = backendManager.backends.count + max(ai.status.reachability.count, 1)

        data.lastGenerationType = lastGenerationType
        if lastGenerationType != nil {
            data.lastGenerationTime = Date()
        }
        data.totalGenerations = totalGenerations
        data.lastUpdated = Date()

        saveWidgetData(data)
    }

    private func saveWidgetData(_ widgetData: WidgetData) {
        guard let url = dataFileURL else { return }
        if let containerURL = containerURL {
            try? FileManager.default.createDirectory(at: containerURL, withIntermediateDirectories: true)
        }
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = .prettyPrinted
            let data = try encoder.encode(widgetData)
            try data.write(to: url, options: .atomic)
            WidgetCenter.shared.reloadAllTimelines()
        } catch {
            print("[WidgetSync] Failed to save widget data: \(error)")
        }
    }

    /// Simple Codable struct matching the widget's data model
    private struct WidgetData: Codable {
        var imageBackendName: String?
        var imageBackendConnected: Bool = false
        var llmBackendName: String?
        var llmBackendConnected: Bool = false
        var ollamaModel: String?
        var backendsOnline: Int = 0
        var backendsTotal: Int = 0
        var lastGenerationType: String?
        var lastGenerationTime: Date?
        var totalGenerations: Int = 0
        var lastUpdated: Date = Date()
    }
}
