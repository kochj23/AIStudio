//
//  GenerationQueue.swift
//  AIStudio
//
//  FIFO generation queue — lets users stack multiple generations and walk away.
//  Created on 2026-02-20.
//  Copyright © 2026 Jordan Koch. All rights reserved.
//

import Foundation
import Combine

/// A queued generation request
struct QueuedGeneration: Identifiable, Codable {
    var id = UUID()
    let prompt: String
    let negativePrompt: String
    let parameters: GenerationParameters
    let type: GenerationType
    var status: QueueStatus = .pending
    var result: GenerationQueueResult?
    var error: String?
    var createdAt = Date()
    var startedAt: Date?
    var completedAt: Date?
    /// For `.workflow` items: the preset's validated API-format workflow (placeholders not yet filled).
    var workflowJSON: String?
    /// Short label shown in the queue, e.g. "Grid 3/12" or the preset name.
    var label: String?

    enum CodingKeys: String, CodingKey {
        case id, prompt, negativePrompt, parameters, type, status, error, createdAt, startedAt, completedAt, workflowJSON, label
    }

    enum GenerationType: String, Codable {
        case textToImage = "txt2img"
        case imageToImage = "img2img"
        case audio = "audio"
        case video = "video"
        case workflow = "workflow"
    }

    enum QueueStatus: String, Codable {
        case pending = "Pending"
        case running = "Running"
        case completed = "Completed"
        case failed = "Failed"
        case cancelled = "Cancelled"
    }
}

/// Parameters for a queued generation
struct GenerationParameters: Codable, Equatable {
    var steps: Int = 20
    var cfgScale: Double = 7.0
    var width: Int = 512
    var height: Int = 512
    var seed: Int = -1
    var samplerName: String = "Euler a"
    var batchSize: Int = 1
    /// Checkpoint to use (ComfyUI / SwarmUI honour it; nil = the backend's current model).
    var checkpointName: String?
}

/// Result from a completed queued generation
struct GenerationQueueResult {
    let imagePaths: [String]
    let metadata: [String: Any]
}

/// FIFO generation queue with concurrent execution control
@MainActor
class GenerationQueue: ObservableObject {

    @Published var queue: [QueuedGeneration] = []
    @Published var isProcessing: Bool = false
    @Published var currentItem: QueuedGeneration?

    /// Maximum items allowed in queue
    let maxQueueSize: Int = BatchGrid.maxItems   // big enough for an overnight grid

    private weak var backendManager: BackendManager?
    private var processingTask: Task<Void, Never>?
    @Published private(set) var isPaused: Bool = false
    /// When set, the queue is paused until this time and then starts by itself (overnight runs).
    @Published private(set) var scheduledStart: Date?
    private var scheduleTask: Task<Void, Never>?
    /// Keeps the Mac from idle-sleeping while the queue runs.
    private var activity: NSObjectProtocol?

    /// Where pending work is persisted so a queue survives quitting (nil = in memory only, e.g. tests).
    private let storageURL: URL?

    static var defaultStorageURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AIStudio/generation_queue.json")
    }

    init(storageURL: URL? = nil) {
        self.storageURL = storageURL
        guard let storageURL, let data = try? Data(contentsOf: storageURL),
              let saved = try? JSONDecoder().decode([QueuedGeneration].self, from: data) else { return }
        // Restore unfinished work as pending and paused: nothing starts behind the user's back after a relaunch.
        queue = saved.filter { $0.status == .pending || $0.status == .running }.map {
            var item = $0; item.status = .pending; item.startedAt = nil; return item
        }
        isPaused = !queue.isEmpty
    }

    /// Writes pending items (finished ones are already in the gallery).
    func persist() {
        guard let storageURL else { return }
        let pending = queue.filter { $0.status == .pending || $0.status == .running }
        do {
            try FileManager.default.createDirectory(at: storageURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(pending).write(to: storageURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: storageURL.path)
        } catch {
            logWarning("Could not save the queue: \(error.localizedDescription)", category: "Queue")
        }
    }

    func configure(with backendManager: BackendManager) {
        self.backendManager = backendManager
    }

    var pendingCount: Int {
        queue.filter { $0.status == .pending }.count
    }

    var completedCount: Int {
        queue.filter { $0.status == .completed }.count
    }

    var failedCount: Int {
        queue.filter { $0.status == .failed }.count
    }

    // MARK: - Queue Management

    /// Add a generation to the queue
    func enqueue(
        prompt: String,
        negativePrompt: String = "",
        parameters: GenerationParameters = GenerationParameters(),
        type: QueuedGeneration.GenerationType = .textToImage
    ) -> Bool {
        guard queue.count < maxQueueSize else {
            logWarning("Queue full (\(maxQueueSize) items)", category: "Queue")
            return false
        }

        let item = QueuedGeneration(
            prompt: prompt,
            negativePrompt: negativePrompt,
            parameters: parameters,
            type: type
        )
        queue.append(item)
        persist()
        logInfo("Queued: \(prompt.prefix(50))... (\(pendingCount) pending)", category: "Queue")

        // Auto-start processing if not already running
        if !isProcessing && !isPaused {
            startProcessing()
        }

        return true
    }

    /// Remove an item from the queue (only pending items)
    func remove(id: UUID) {
        queue.removeAll { $0.id == id && $0.status == .pending }
        persist()
    }

    // MARK: - Batches

    /// Adds every cell of a prompt × seed × model grid. All-or-nothing: refuses when the queue can't hold it.
    @discardableResult
    func enqueueGrid(_ grid: BatchGrid, negativePrompt: String, parameters: GenerationParameters) throws -> Int {
        let cells = grid.cells()
        guard cells.count <= BatchGrid.maxItems, queue.count + cells.count <= maxQueueSize else {
            throw BatchError.tooMany(queue.count + cells.count)
        }
        for (i, cell) in cells.enumerated() {
            var p = parameters
            p.seed = cell.seed
            p.checkpointName = cell.model ?? parameters.checkpointName
            var item = QueuedGeneration(prompt: cell.prompt, negativePrompt: negativePrompt, parameters: p, type: .textToImage)
            item.label = "Grid \(i + 1)/\(cells.count)"
            queue.append(item)
        }
        persist()
        if !isProcessing && !isPaused { startProcessing() }
        return cells.count
    }

    /// Queues a saved ComfyUI workflow preset; {{prompt}}, {{negative}} and {{seed}} are filled at run time.
    @discardableResult
    func enqueueWorkflow(_ preset: WorkflowPreset, prompt: String, negativePrompt: String, seeds: [Int]) throws -> Int {
        let runs = seeds.isEmpty ? [-1] : seeds
        guard queue.count + runs.count <= maxQueueSize else { throw BatchError.tooMany(queue.count + runs.count) }
        _ = try preset.workflow()   // re-validate stored JSON before it goes anywhere
        for seed in runs {
            var item = QueuedGeneration(prompt: prompt, negativePrompt: negativePrompt,
                                        parameters: GenerationParameters(seed: seed), type: .workflow)
            item.workflowJSON = preset.workflowJSON
            item.label = preset.name
            queue.append(item)
        }
        persist()
        if !isProcessing && !isPaused { startProcessing() }
        return runs.count
    }

    /// Pauses now and starts the queue at `date` (e.g. 01:00 for an overnight run). The Mac is kept awake while it runs.
    func schedule(at date: Date) {
        scheduleTask?.cancel()
        isPaused = true
        scheduledStart = date
        scheduleTask = Task { [weak self] in
            let wait = date.timeIntervalSinceNow
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
            guard !Task.isCancelled else { return }
            self?.resume()
        }
    }

    func cancelSchedule() {
        scheduleTask?.cancel()
        scheduleTask = nil
        scheduledStart = nil
    }

    /// Next occurrence of hour:minute (today if still ahead, else tomorrow).
    static func nextOccurrence(hour: Int, minute: Int, after now: Date = Date(), calendar: Calendar = .current) -> Date {
        calendar.nextDate(after: now, matching: DateComponents(hour: hour, minute: minute), matchingPolicy: .nextTime) ?? now
    }

    /// Cancel the currently running item
    func cancelCurrent() {
        if let idx = queue.firstIndex(where: { $0.id == currentItem?.id }) {
            queue[idx].status = .cancelled
            queue[idx].completedAt = Date()
        }
        currentItem = nil
    }

    /// Clear all completed and failed items
    func clearFinished() {
        queue.removeAll { $0.status == .completed || $0.status == .failed || $0.status == .cancelled }
    }

    /// Clear entire queue (cancels processing)
    func clearAll() {
        stopProcessing()
        cancelSchedule()
        queue.removeAll()
        persist()
    }

    /// Pause queue processing (current item finishes, no new items start)
    func pause() {
        isPaused = true
    }

    /// Resume queue processing
    func resume() {
        cancelSchedule()
        isPaused = false
        if !isProcessing && pendingCount > 0 {
            startProcessing()
        }
    }

    /// Move an item up in the queue
    func moveUp(id: UUID) {
        guard let idx = queue.firstIndex(where: { $0.id == id && $0.status == .pending }),
              idx > 0 else { return }
        let prevIdx = queue.index(before: idx)
        if queue[prevIdx].status == .pending {
            queue.swapAt(idx, prevIdx)
        }
    }

    /// Move an item down in the queue
    func moveDown(id: UUID) {
        guard let idx = queue.firstIndex(where: { $0.id == id && $0.status == .pending }) else { return }
        let nextIdx = queue.index(after: idx)
        guard nextIdx < queue.count, queue[nextIdx].status == .pending else { return }
        queue.swapAt(idx, nextIdx)
    }

    // MARK: - Processing

    private func startProcessing() {
        guard !isProcessing else { return }
        isProcessing = true
        activity = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .userInitiated],
                                                         reason: "AIStudio is working through its generation queue")

        processingTask = Task {
            while !isPaused {
                guard let nextIndex = queue.firstIndex(where: { $0.status == .pending }) else {
                    break
                }

                queue[nextIndex].status = .running
                queue[nextIndex].startedAt = Date()
                currentItem = queue[nextIndex]

                let item = queue[nextIndex]

                do {
                    try await processItem(item)
                    if let idx = queue.firstIndex(where: { $0.id == item.id }) {
                        queue[idx].status = .completed
                        queue[idx].completedAt = Date()
                    }
                    logInfo("Queue item completed: \(item.prompt.prefix(40))", category: "Queue")
                } catch is CancellationError {
                    if let idx = queue.firstIndex(where: { $0.id == item.id }) {
                        queue[idx].status = .cancelled
                        queue[idx].completedAt = Date()
                    }
                } catch {
                    if let idx = queue.firstIndex(where: { $0.id == item.id }) {
                        queue[idx].status = .failed
                        queue[idx].error = error.localizedDescription
                        queue[idx].completedAt = Date()
                    }
                    logWarning("Queue item failed: \(error.localizedDescription)", category: "Queue")
                }

                currentItem = nil
                persist()
            }

            isProcessing = false
            endActivity()
        }
    }

    func stopProcessing() {
        processingTask?.cancel()
        processingTask = nil
        isProcessing = false
        currentItem = nil
        endActivity()
    }

    private func endActivity() {
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
    }

    private func processItem(_ item: QueuedGeneration) async throws {
        if item.type == .workflow {
            try await processWorkflow(item)
            return
        }
        guard let backendManager else {
            throw BackendError.backendSpecific("No backend manager configured")
        }

        guard let backend = backendManager.activeBackend else {
            throw BackendError.notConnected
        }

        let request = ImageGenerationRequest(
            prompt: item.prompt,
            negativePrompt: item.negativePrompt,
            steps: item.parameters.steps,
            samplerName: item.parameters.samplerName,
            cfgScale: item.parameters.cfgScale,
            width: item.parameters.width,
            height: item.parameters.height,
            seed: item.parameters.seed,
            batchSize: item.parameters.batchSize,
            checkpointName: item.parameters.checkpointName
        )

        let result = try await backend.textToImage(request)

        // Auto-save results
        for (index, image) in result.images.enumerated() {
            let path = try FileOrganizer.saveGeneratedImage(
                image.imageData,
                prompt: result.metadata.prompt,
                seed: result.metadata.seed,
                index: result.images.count > 1 ? index : 0
            )
            var metadata = result.metadata
            metadata.model = item.parameters.checkpointName
            FileOrganizer.saveMetadata(metadata, alongside: path)
        }
    }

    private func processWorkflow(_ item: QueuedGeneration) async throws {
        guard let json = item.workflowJSON else { throw BatchError.invalidWorkflow("missing workflow") }
        let workflow = try WorkflowSanitizer.validate(data: Data(json.utf8))
        let comfy = ComfyUIService(baseURL: AppSettings.shared.comfyUIURL)
        let unknown = WorkflowSanitizer.nodeTypes(in: workflow).subtracting(try await comfy.availableNodeTypes())
        guard unknown.isEmpty else { throw BatchError.unknownNodes(unknown.sorted()) }
        let seed = item.parameters.seed < 0 ? Int.random(in: 0...Int(Int32.max)) : item.parameters.seed
        let started = Date()
        let filled = WorkflowSanitizer.fill(workflow, prompt: item.prompt, negative: item.negativePrompt, seed: seed)
        let images = try await comfy.execute(workflow: filled, timeout: 3600)
        let metadata = GenerationMetadata(prompt: item.prompt, negativePrompt: item.negativePrompt, steps: 0,
                                          samplerName: "workflow: \(item.label ?? "preset")", cfgScale: 0, width: 0, height: 0,
                                          seed: seed, backendName: "ComfyUI", generationTime: Date().timeIntervalSince(started))
        for (index, image) in images.enumerated() {
            let path = try FileOrganizer.saveGeneratedImage(image.imageData, prompt: item.prompt, seed: seed,
                                                            index: images.count > 1 ? index : 0)
            FileOrganizer.saveMetadata(metadata, alongside: path)
        }
    }
}
