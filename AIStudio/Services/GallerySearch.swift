//
//  GallerySearch.swift
//  AIStudio
//
//  Gallery search beyond file names:
//   • "Find Similar": image embeddings from Vision's feature print (VNGenerateImageFeaturePrintRequest, on-device,
//     no model download), cached per file in Application Support and compared by Vision's distance.
//   • Filters on the generation settings stored next to each image (seed, model, sampler, steps, size).
//
//  Copyright © 2026 Jordan Koch. All rights reserved.
//

import Foundation
import Vision

// MARK: - Settings filters

struct GalleryFilter: Equatable {
    var seed = ""
    var model = ""
    var sampler = ""
    var minSteps: Int?
    var size = ""

    var isActive: Bool { !seed.isEmpty || !model.isEmpty || !sampler.isEmpty || minSteps != nil || !size.isEmpty }

    // Metadata keys differ by writer (AIStudio's camelCase vs. A1111-style snake_case).
    static let seedKeys = ["seed"]
    static let modelKeys = ["model", "checkpoint", "sd_model_name"]
    static let samplerKeys = ["samplerName", "sampler", "sampler_name"]
    static let stepsKeys = ["steps"]

    static func value(_ metadata: [String: String], _ keys: [String]) -> String? {
        keys.lazy.compactMap { metadata[$0] }.first { !$0.isEmpty }
    }

    static func size(_ metadata: [String: String]) -> String? {
        guard let w = metadata["width"], let h = metadata["height"], w != "0", h != "0" else { return nil }
        return "\(w)x\(h)"
    }

    func matches(_ metadata: [String: String]) -> Bool {
        let seedQuery = seed.trimmingCharacters(in: .whitespaces)
        if !seedQuery.isEmpty, Self.value(metadata, Self.seedKeys) != seedQuery { return false }
        if !model.isEmpty, Self.value(metadata, Self.modelKeys) != model { return false }
        if !sampler.isEmpty, Self.value(metadata, Self.samplerKeys) != sampler { return false }
        if let minSteps {
            guard let steps = Self.value(metadata, Self.stepsKeys).flatMap(Int.init), steps >= minSteps else { return false }
        }
        if !size.isEmpty, Self.size(metadata) != size { return false }
        return true
    }

    /// Distinct values present in the gallery, for the pickers.
    static func distinct(_ items: [MediaItem], _ extract: ([String: String]) -> String?) -> [String] {
        Array(Set(items.compactMap { extract($0.metadata) })).sorted()
    }
}

// MARK: - Similar images

actor ImageSimilarityIndex {
    static let shared = ImageSimilarityIndex(storageURL: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("AIStudio/gallery_features.json"))

    private struct Entry: Codable {
        var size: Int
        var modified: Double
        var print: Data
    }

    private let storageURL: URL?
    private var entries: [String: Entry] = [:]
    private var loaded = false
    private var dirty = false

    init(storageURL: URL?) { self.storageURL = storageURL }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        guard let storageURL, let data = try? Data(contentsOf: storageURL),
              let saved = try? JSONDecoder().decode([String: Entry].self, from: data) else { return }
        entries = saved
    }

    /// Feature print for an image, computed once per file version (size + modification date).
    func featurePrint(for path: String) throws -> VNFeaturePrintObservation {
        loadIfNeeded()
        let attrs = try FileManager.default.attributesOfItem(atPath: path)
        let size = (attrs[.size] as? Int) ?? 0
        let modified = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        if let e = entries[path], e.size == size, e.modified == modified,
           let cached = try? NSKeyedUnarchiver.unarchivedObject(ofClass: VNFeaturePrintObservation.self, from: e.print) {
            return cached
        }
        let request = VNGenerateImageFeaturePrintRequest()
        try VNImageRequestHandler(url: URL(fileURLWithPath: path)).perform([request])
        guard let observation = request.results?.first else { throw BackendError.invalidImageData }
        entries[path] = Entry(size: size, modified: modified,
                              print: try NSKeyedArchiver.archivedData(withRootObject: observation, requiringSecureCoding: true))
        dirty = true
        return observation
    }

    /// The `limit` images most similar to `path` (smallest distance first), excluding itself. Unreadable files are skipped.
    func similar(to path: String, among candidates: [String], limit: Int = 50) throws -> [(path: String, distance: Float)] {
        let target = try featurePrint(for: path)
        var scored: [(path: String, distance: Float)] = []
        for candidate in candidates where candidate != path {
            guard let print = try? featurePrint(for: candidate) else { continue }
            var distance: Float = 0
            guard (try? target.computeDistance(&distance, to: print)) != nil else { continue }
            scored.append((candidate, distance))
        }
        save()
        return Array(scored.sorted { $0.distance < $1.distance }.prefix(limit))
    }

    /// Drops cached prints for files that no longer exist.
    func prune(keeping paths: Set<String>) {
        loadIfNeeded()
        let before = entries.count
        entries = entries.filter { paths.contains($0.key) }
        if entries.count != before { dirty = true; save() }
    }

    var cachedCount: Int { loadIfNeeded(); return entries.count }

    private func save() {
        guard dirty, let storageURL else { return }
        do {
            try FileManager.default.createDirectory(at: storageURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(entries).write(to: storageURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: storageURL.path)
            dirty = false
        } catch {
            logWarning("Could not save the similarity cache: \(error.localizedDescription)", category: "Gallery")
        }
    }
}
