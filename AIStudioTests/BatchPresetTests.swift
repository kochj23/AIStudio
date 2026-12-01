//
//  BatchPresetTests.swift
//  AIStudioTests
//
//  Grids, seed parsing, workflow sanitising/filling, preset storage, queue persistence and scheduling.
//

import XCTest
@testable import AIStudio

final class BatchGridTests: XCTestCase {

    func testGridExpandsPromptMajor() {
        let grid = BatchGrid(prompts: ["a fox", "a heron"], seeds: [1, 2], models: ["m1.safetensors", "m2.safetensors"])
        XCTAssertEqual(grid.count, 8)
        let cells = grid.cells()
        XCTAssertEqual(cells.count, 8)
        XCTAssertEqual(cells.first, .init(prompt: "a fox", seed: 1, model: "m1.safetensors"))
        XCTAssertEqual(cells[3], .init(prompt: "a fox", seed: 2, model: "m2.safetensors"))
        XCTAssertEqual(cells[4].prompt, "a heron")
        // No seeds / models = random seed, current model.
        XCTAssertEqual(BatchGrid(prompts: ["x"], seeds: [], models: []).cells(), [.init(prompt: "x", seed: -1, model: nil)])
    }

    func testParsing() throws {
        XCTAssertEqual(BatchGrid.parsePrompts("one\n\n  two  \n"), ["one", "two"])
        XCTAssertEqual(try BatchGrid.parseSeeds("1, 2;42"), [1, 2, 42])
        XCTAssertEqual(try BatchGrid.parseSeeds("100-103"), [100, 101, 102, 103])
        XCTAssertEqual(try BatchGrid.parseSeeds("random 3", random: { 7 }), [7, 7, 7])
        XCTAssertEqual(try BatchGrid.parseSeeds(""), [])
        XCTAssertThrowsError(try BatchGrid.parseSeeds("abc"))
        XCTAssertThrowsError(try BatchGrid.parseSeeds("random 1000"))
        XCTAssertThrowsError(try BatchGrid.parseSeeds("1-100000"))
    }
}

final class WorkflowSanitizerTests: XCTestCase {

    static var workflow: [String: Any] { [
        "4": ["class_type": "CheckpointLoaderSimple", "inputs": ["ckpt_name": "sd_xl_base_1.0.safetensors"]],
        "6": ["class_type": "CLIPTextEncode", "inputs": ["text": "{{prompt}}, golden hour", "clip": ["4", 1]] as [String: Any]],
        "7": ["class_type": "CLIPTextEncode", "inputs": ["text": "{{negative}}", "clip": ["4", 1]] as [String: Any]],
        "3": ["class_type": "KSampler", "inputs": ["seed": "{{seed}}", "steps": 20, "model": ["4", 0],
                                                    "positive": ["6", 0], "negative": ["7", 0]] as [String: Any]],
        "9": ["class_type": "SaveImage", "inputs": ["filename_prefix": "AIStudio", "images": ["3", 0]] as [String: Any]],
    ] }

    private func data(_ obj: Any) -> Data { try! JSONSerialization.data(withJSONObject: obj) }

    func testValidWorkflowPassesAndPlaceholdersFill() throws {
        let wf = try WorkflowSanitizer.validate(data: data(Self.workflow))
        XCTAssertEqual(WorkflowSanitizer.placeholders(in: wf), ["{{prompt}}", "{{negative}}", "{{seed}}"])
        XCTAssertEqual(WorkflowSanitizer.nodeTypes(in: wf), ["CheckpointLoaderSimple", "CLIPTextEncode", "KSampler", "SaveImage"])
        let filled = WorkflowSanitizer.fill(wf, prompt: "a lighthouse", negative: "blurry", seed: 1234)
        let inputs = { (id: String) in (filled[id] as? [String: Any])?["inputs"] as? [String: Any] ?? [:] }
        XCTAssertEqual(inputs("6")["text"] as? String, "a lighthouse, golden hour")
        XCTAssertEqual(inputs("7")["text"] as? String, "blurry")
        XCTAssertEqual(inputs("3")["seed"] as? Int, 1234)          // whole-value seed becomes an Int
        XCTAssertEqual(inputs("3")["steps"] as? Int, 20)
    }

    func testRejectsUIFormatGarbageAndBrokenLinks() {
        XCTAssertThrowsError(try WorkflowSanitizer.validate(data: data(["nodes": [], "links": []])))
        XCTAssertThrowsError(try WorkflowSanitizer.validate(data: Data("not json".utf8)))
        XCTAssertThrowsError(try WorkflowSanitizer.validate(data: data(["1": ["inputs": [:]]])))
        XCTAssertThrowsError(try WorkflowSanitizer.validate(data: data(["1": ["class_type": "VAEDecode", "inputs": ["samples": ["99", 0]]]])))
        XCTAssertThrowsError(try WorkflowSanitizer.validate(data: Data(count: WorkflowSanitizer.maxBytes + 1)))
    }

    func testRejectsCodeExecutionAndFilePaths() {
        for type in ["PythonExec", "RunShellCommand", "Eval Node", "LoadImageFromUrl", "SaveTextFile"] {
            XCTAssertThrowsError(try WorkflowSanitizer.validate(data: data(["1": ["class_type": type, "inputs": [:]]])), type) { error in
                guard case BatchError.unsafeWorkflow = error else { return XCTFail("\(type): \(error)") }
            }
        }
        for path in ["/etc/passwd", "~/secrets.png", "../../outside.png", "file:///tmp/x.png"] {
            XCTAssertThrowsError(try WorkflowSanitizer.validate(data: data(["1": ["class_type": "LoadImage", "inputs": ["image": path]]])), path)
        }
        // Prompt text with words and slashes is not a path.
        XCTAssertNoThrow(try WorkflowSanitizer.validate(data: data(["1": ["class_type": "CLIPTextEncode", "inputs": ["text": "a cat and/or a dog"]]])))
        XCTAssertNoThrow(try WorkflowSanitizer.validate(data: data(["1": ["class_type": "LoadImage", "inputs": ["image": "example.png"]]])))
    }
}

@MainActor
final class BatchQueueTests: XCTestCase {
    private var dir: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("batch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    func testPresetStoreImportsValidatesAndPersists() throws {
        let url = dir.appendingPathComponent("presets.json")
        let store = WorkflowPresetStore(storageURL: url)
        let wf = try JSONSerialization.data(withJSONObject: WorkflowSanitizerTests.workflow)
        let preset = try store.importWorkflow(wf, name: "  SDXL golden hour ")
        XCTAssertEqual(preset.name, "SDXL golden hour")
        XCTAssertThrowsError(try store.importWorkflow(Data(#"{"1":{"class_type":"PythonExec","inputs":{}}}"#.utf8), name: "bad"))
        XCTAssertEqual(store.presets.count, 1)
        let perms = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        XCTAssertEqual(perms, 0o600)

        let reloaded = WorkflowPresetStore(storageURL: url)
        XCTAssertEqual(reloaded.presets, store.presets)
        XCTAssertNoThrow(try reloaded.presets[0].workflow())
        reloaded.delete(id: preset.id)
        XCTAssertTrue(WorkflowPresetStore(storageURL: url).presets.isEmpty)
    }

    func testGridAndWorkflowItemsPersistAndRestorePaused() throws {
        let url = dir.appendingPathComponent("queue.json")
        let queue = GenerationQueue(storageURL: url)
        queue.pause()   // don't start processing (no backend in tests)
        let n = try queue.enqueueGrid(BatchGrid(prompts: ["a", "b"], seeds: [1, 2, 3], models: ["m.safetensors"]),
                                      negativePrompt: "blurry", parameters: GenerationParameters(steps: 12))
        XCTAssertEqual(n, 6)
        XCTAssertEqual(queue.queue[0].label, "Grid 1/6")
        XCTAssertEqual(queue.queue[5].parameters.seed, 3)
        XCTAssertEqual(queue.queue[5].parameters.checkpointName, "m.safetensors")
        XCTAssertEqual(queue.queue[5].parameters.steps, 12)

        let preset = WorkflowPreset(name: "Preset", workflowJSON: String(decoding: try JSONSerialization.data(withJSONObject: WorkflowSanitizerTests.workflow), as: UTF8.self))
        XCTAssertEqual(try queue.enqueueWorkflow(preset, prompt: "p", negativePrompt: "", seeds: [9]), 1)
        XCTAssertEqual(queue.queue.last?.type, .workflow)

        let restored = GenerationQueue(storageURL: url)
        XCTAssertEqual(restored.queue.count, 7)
        XCTAssertTrue(restored.isPaused, "restored work must not start by itself")
        XCTAssertEqual(restored.queue.last?.workflowJSON, preset.workflowJSON)
        XCTAssertEqual(restored.queue.first?.negativePrompt, "blurry")

        restored.clearAll()
        XCTAssertTrue(GenerationQueue(storageURL: url).queue.isEmpty)
    }

    func testGridLimitIsAllOrNothing() {
        let queue = GenerationQueue()
        queue.pause()
        let big = BatchGrid(prompts: (0..<10).map { "p\($0)" }, seeds: Array(0..<10), models: (0..<6).map { "m\($0)" })
        XCTAssertThrowsError(try queue.enqueueGrid(big, negativePrompt: "", parameters: GenerationParameters()))
        XCTAssertTrue(queue.queue.isEmpty)
    }

    func testScheduleHoldsQueueThenStarts() async throws {
        let queue = GenerationQueue()
        queue.schedule(at: Date().addingTimeInterval(0.2))
        XCTAssertTrue(queue.isPaused)
        XCTAssertNotNil(queue.scheduledStart)
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertFalse(queue.isPaused)
        XCTAssertNil(queue.scheduledStart)

        queue.schedule(at: Date().addingTimeInterval(60))
        queue.cancelSchedule()
        XCTAssertNil(queue.scheduledStart)
    }

    func testNextOccurrence() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let now = ISO8601DateFormatter().date(from: "2026-12-01T22:30:00Z")!
        let next = GenerationQueue.nextOccurrence(hour: 1, minute: 0, after: now, calendar: cal)
        XCTAssertEqual(ISO8601DateFormatter().string(from: next), "2026-12-02T01:00:00Z")
        let later = GenerationQueue.nextOccurrence(hour: 23, minute: 0, after: now, calendar: cal)
        XCTAssertEqual(ISO8601DateFormatter().string(from: later), "2026-12-01T23:00:00Z")
    }
}
