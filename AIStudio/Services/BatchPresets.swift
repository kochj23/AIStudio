//
//  BatchPresets.swift
//  AIStudio
//
//  Batch generation building blocks:
//   • BatchGrid — prompt × seed × model grids expanded into queue items.
//   • WorkflowSanitizer — imported ComfyUI workflows are untrusted: API format only, size-capped, no code-execution
//     or arbitrary-file node types, no absolute / traversing paths in inputs, and every node type must exist on the
//     server before a run. Placeholders {{prompt}}, {{negative}} and {{seed}} are filled per run.
//   • WorkflowPresetStore — saved workflows as one-click presets (JSON in Application Support, like prompt history).
//
//  Copyright © 2026 Jordan Koch. All rights reserved.
//

import Foundation

// MARK: - Grid

struct BatchGrid: Equatable {
    var prompts: [String]
    var seeds: [Int]
    /// Checkpoint names; empty = the backend's current model.
    var models: [String]

    static let maxItems = 500

    struct Cell: Equatable {
        let prompt: String
        let seed: Int
        let model: String?
    }

    var count: Int { max(prompts.count, 0) * max(seeds.count, 1) * max(models.count, 1) }

    /// Every combination, prompt-major (all seeds and models of prompt 1 first), so a partial run is still useful.
    func cells() -> [Cell] {
        let seedList = seeds.isEmpty ? [-1] : seeds
        let modelList: [String?] = models.isEmpty ? [nil] : models
        return prompts.flatMap { p in seedList.flatMap { s in modelList.map { Cell(prompt: p, seed: s, model: $0) } } }
    }

    /// One prompt per non-empty line.
    static func parsePrompts(_ text: String) -> [String] {
        text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// "1, 2, 42", "100-103" ranges, or "random 4" (four random seeds). Invalid tokens are reported.
    static func parseSeeds(_ text: String, random: () -> Int = { Int.random(in: 0...Int(Int32.max)) }) throws -> [Int] {
        var out: [Int] = []
        for token in text.split(whereSeparator: { $0 == "," || $0 == ";" }).map({ $0.trimmingCharacters(in: .whitespaces) }) where !token.isEmpty {
            let lower = token.lowercased()
            if lower.hasPrefix("random") {
                let n = Int(lower.dropFirst(6).trimmingCharacters(in: .whitespaces)) ?? 1
                guard (1...100).contains(n) else { throw BatchError.badSeeds(token) }
                out += (0..<n).map { _ in random() }
            } else if let dash = token.dropFirst().firstIndex(of: "-"),
                      let a = Int(token[..<dash]), let b = Int(token[token.index(after: dash)...]), a <= b, b - a < 100 {
                out += Array(a...b)
            } else if let v = Int(token), v >= -1 {
                out.append(v)
            } else {
                throw BatchError.badSeeds(token)
            }
        }
        return out
    }
}

enum BatchError: LocalizedError, Equatable {
    case badSeeds(String)
    case tooMany(Int)
    case invalidWorkflow(String)
    case unsafeWorkflow(String)
    case unknownNodes([String])

    var errorDescription: String? {
        switch self {
        case .badSeeds(let t): return "Can't read seeds “\(t)”. Use numbers, ranges like 100-103, or “random 4”."
        case .tooMany(let n): return "That grid has \(n) images; the limit is \(BatchGrid.maxItems)."
        case .invalidWorkflow(let why): return "Not a ComfyUI API-format workflow: \(why). In ComfyUI use Workflow → Export (API)."
        case .unsafeWorkflow(let why): return "Workflow refused for safety: \(why)"
        case .unknownNodes(let n): return "ComfyUI doesn't have these node types: \(n.joined(separator: ", "))."
        }
    }
}

// MARK: - Workflow sanitising

enum WorkflowSanitizer {
    static let maxBytes = 2_000_000
    static let maxNodes = 400
    /// Node types that run code or touch arbitrary files on the ComfyUI host. Matched case-insensitively as substrings.
    static let blockedNodePatterns = ["exec", "eval", "python", "script", "shell", "command", "subprocess", "terminal",
                                      "savetext", "writefile", "savefile", "loadtext", "readfile", "http", "download", "url"]

    /// Parses and validates an imported workflow (API format: {"id": {"class_type": …, "inputs": {…}}}).
    static func validate(data: Data) throws -> [String: Any] {
        guard data.count <= maxBytes else { throw BatchError.invalidWorkflow("larger than 2 MB") }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw BatchError.invalidWorkflow("not a JSON object")
        }
        if json["nodes"] != nil && json["links"] != nil { throw BatchError.invalidWorkflow("this is the UI format") }
        guard !json.isEmpty, json.count <= maxNodes else { throw BatchError.invalidWorkflow("needs 1–\(maxNodes) nodes") }
        for (id, raw) in json {
            guard let node = raw as? [String: Any], let type = node["class_type"] as? String,
                  let inputs = node["inputs"] as? [String: Any] else {
                throw BatchError.invalidWorkflow("node \(id) has no class_type/inputs")
            }
            let lower = type.lowercased()
            if let bad = blockedNodePatterns.first(where: { lower.contains($0) }) {
                throw BatchError.unsafeWorkflow("node \(id) (\(type)) matches “\(bad)”; code-execution, network and file nodes are not allowed.")
            }
            for (name, value) in inputs {
                if let link = value as? [Any], link.count == 2, let target = link[0] as? String {
                    guard json[target] != nil else { throw BatchError.invalidWorkflow("node \(id).\(name) links to missing node \(target)") }
                } else if let text = value as? String, looksLikePath(text) {
                    throw BatchError.unsafeWorkflow("node \(id).\(name) uses a file path (\(text.prefix(60))); only names from ComfyUI's own folders are allowed.")
                }
            }
        }
        return json
    }

    /// Absolute, home-relative or traversing paths. Prompt text is free-form, so only path-shaped strings count.
    static func looksLikePath(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespaces)
        if t.contains("\n") || t.contains(" ") && !t.hasPrefix("/") { return false }
        return t.hasPrefix("/") || t.hasPrefix("~") || t.hasPrefix("file:") || t.contains("../") || t.contains("..\\")
    }

    static func nodeTypes(in workflow: [String: Any]) -> Set<String> {
        Set(workflow.values.compactMap { ($0 as? [String: Any])?["class_type"] as? String })
    }

    /// Placeholders present in the workflow.
    static func placeholders(in workflow: [String: Any]) -> Set<String> {
        var found = Set<String>()
        for node in workflow.values {
            for value in ((node as? [String: Any])?["inputs"] as? [String: Any] ?? [:]).values {
                guard let s = value as? String else { continue }
                for p in ["{{prompt}}", "{{negative}}", "{{seed}}"] where s.contains(p) { found.insert(p) }
            }
        }
        return found
    }

    /// Fills {{prompt}}, {{negative}} and {{seed}}. An input that is exactly "{{seed}}" becomes an integer.
    static func fill(_ workflow: [String: Any], prompt: String, negative: String, seed: Int) -> [String: Any] {
        var out = workflow
        for (id, raw) in workflow {
            guard var node = raw as? [String: Any], var inputs = node["inputs"] as? [String: Any] else { continue }
            for (name, value) in inputs {
                guard let s = value as? String, s.contains("{{") else { continue }
                if s.trimmingCharacters(in: .whitespaces) == "{{seed}}" { inputs[name] = seed; continue }
                inputs[name] = s.replacingOccurrences(of: "{{prompt}}", with: prompt)
                    .replacingOccurrences(of: "{{negative}}", with: negative)
                    .replacingOccurrences(of: "{{seed}}", with: String(seed))
            }
            node["inputs"] = inputs
            out[id] = node
        }
        return out
    }
}

// MARK: - Presets

struct WorkflowPreset: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    /// The validated API-format workflow, as JSON text.
    var workflowJSON: String
    var createdAt = Date()

    func workflow() throws -> [String: Any] {
        try WorkflowSanitizer.validate(data: Data(workflowJSON.utf8))
    }
}

@MainActor
final class WorkflowPresetStore: ObservableObject {
    static let shared = WorkflowPresetStore()

    @Published private(set) var presets: [WorkflowPreset] = []
    private let storageURL: URL

    init(storageURL: URL? = nil) {
        if let storageURL {
            self.storageURL = storageURL
        } else {
            let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("AIStudio")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.storageURL = dir.appendingPathComponent("workflow_presets.json")
        }
        if let data = try? Data(contentsOf: self.storageURL),
           let saved = try? JSONDecoder().decode([WorkflowPreset].self, from: data) {
            presets = saved
        }
    }

    /// Validates and saves a workflow file as a preset.
    @discardableResult
    func importWorkflow(_ data: Data, name: String) throws -> WorkflowPreset {
        let workflow = try WorkflowSanitizer.validate(data: data)
        let normalized = try JSONSerialization.data(withJSONObject: workflow, options: [.sortedKeys])
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let preset = WorkflowPreset(name: cleanName.isEmpty ? "Workflow" : String(cleanName.prefix(80)),
                                    workflowJSON: String(decoding: normalized, as: UTF8.self))
        presets.append(preset)
        try save()
        return preset
    }

    func delete(id: UUID) {
        presets.removeAll { $0.id == id }
        try? save()
    }

    private func save() throws {
        let data = try JSONEncoder().encode(presets)
        try data.write(to: storageURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: storageURL.path)
    }
}
