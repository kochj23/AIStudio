//
//  GallerySearchTests.swift
//  AIStudioTests
//
//  Settings filters, Vision feature-print similarity (with its cache) and the gallery view model's similar mode.
//

import XCTest
@testable import AIStudio

final class GalleryFilterTests: XCTestCase {

    let aistudio = ["seed": "1234", "model": "sd_xl_base_1.0.safetensors", "samplerName": "Euler a", "steps": "30",
                    "width": "1024", "height": "576"]
    let a1111 = ["seed": "99", "sampler": "DPM++ 2M", "steps": "20", "width": "512", "height": "512"]

    func testMatchesEachField() {
        XCTAssertTrue(GalleryFilter().matches(aistudio))
        XCTAssertFalse(GalleryFilter().isActive)
        XCTAssertTrue(GalleryFilter(seed: " 1234 ").matches(aistudio))
        XCTAssertFalse(GalleryFilter(seed: "123").matches(aistudio))          // exact, not prefix
        XCTAssertTrue(GalleryFilter(model: "sd_xl_base_1.0.safetensors").matches(aistudio))
        XCTAssertFalse(GalleryFilter(model: "sd_xl_base_1.0.safetensors").matches(a1111))
        XCTAssertTrue(GalleryFilter(sampler: "DPM++ 2M").matches(a1111))     // snake_case writer
        XCTAssertTrue(GalleryFilter(sampler: "Euler a").matches(aistudio))   // camelCase writer
        XCTAssertTrue(GalleryFilter(minSteps: 25).matches(aistudio))
        XCTAssertFalse(GalleryFilter(minSteps: 25).matches(a1111))
        XCTAssertFalse(GalleryFilter(minSteps: 1).matches([:]))              // unknown steps don't match a steps filter
        XCTAssertTrue(GalleryFilter(size: "1024x576").matches(aistudio))
        XCTAssertNil(GalleryFilter.size(["width": "0", "height": "0"]))
        XCTAssertTrue(GalleryFilter(seed: "1234", minSteps: 30, size: "1024x576").isActive)
    }

    func testDistinctValues() {
        let items = [MediaItem(type: .image, filePath: "/a.png", metadata: aistudio),
                     MediaItem(type: .image, filePath: "/b.png", metadata: a1111),
                     MediaItem(type: .image, filePath: "/c.png", metadata: aistudio)]
        XCTAssertEqual(GalleryFilter.distinct(items) { GalleryFilter.value($0, GalleryFilter.samplerKeys) }, ["DPM++ 2M", "Euler a"])
        XCTAssertEqual(GalleryFilter.distinct(items, GalleryFilter.size), ["1024x576", "512x512"])
    }
}

final class ImageSimilarityTests: XCTestCase {
    var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("similar-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    /// Simple synthetic scenes: a disc on a background, or stripes.
    func image(_ name: String, background: CGColor, disc: CGColor? = nil, stripes: CGColor? = nil, discX: CGFloat = 128) throws -> String {
        let ctx = CGContext(data: nil, width: 256, height: 256, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(background)
        ctx.fill(CGRect(x: 0, y: 0, width: 256, height: 256))
        if let disc {
            ctx.setFillColor(disc)
            ctx.fillEllipse(in: CGRect(x: discX - 60, y: 68, width: 120, height: 120))
        }
        if let stripes {
            ctx.setFillColor(stripes)
            for x in stride(from: 0, to: 256, by: 32) { ctx.fill(CGRect(x: x, y: 0, width: 16, height: 256)) }
        }
        let url = dir.appendingPathComponent(name)
        try NSBitmapImageRep(cgImage: ctx.makeImage()!).representation(using: .png, properties: [:])!.write(to: url)
        return url.path
    }

    func testNearestNeighbourAndCache() async throws {
        let sky = CGColor(red: 0.3, green: 0.5, blue: 0.9, alpha: 1), sun = CGColor(red: 1, green: 0.85, blue: 0.2, alpha: 1)
        let a = try image("sun1.png", background: sky, disc: sun)
        let b = try image("sun2.png", background: sky, disc: sun, discX: 140)
        let c = try image("stripes.png", background: CGColor(gray: 0.1, alpha: 1), stripes: CGColor(red: 0.9, green: 0.1, blue: 0.1, alpha: 1))
        let store = dir.appendingPathComponent("features.json")
        let index = ImageSimilarityIndex(storageURL: store)

        let ranked = try await index.similar(to: a, among: [a, b, c])
        XCTAssertEqual(ranked.map(\.path), [b, c])                 // itself excluded, nearest first
        XCTAssertLessThan(ranked[0].distance, ranked[1].distance)
        let cached = await index.cachedCount
        XCTAssertEqual(cached, 3)
        let perms = try FileManager.default.attributesOfItem(atPath: store.path)[.posixPermissions] as? Int
        XCTAssertEqual(perms, 0o600)

        // A fresh index reads the cache and gives the same answer; missing files are skipped, not fatal.
        let reloaded = ImageSimilarityIndex(storageURL: store)
        let again = try await reloaded.similar(to: a, among: [a, b, c, dir.appendingPathComponent("gone.png").path])
        XCTAssertEqual(again.map(\.path), [b, c])
        await reloaded.prune(keeping: [a])
        let pruned = await reloaded.cachedCount
        XCTAssertEqual(pruned, 1)
    }

    @MainActor
    func testGallerySimilarModeRanksAndClears() async throws {
        let sky = CGColor(red: 0.3, green: 0.5, blue: 0.9, alpha: 1), sun = CGColor(red: 1, green: 0.85, blue: 0.2, alpha: 1)
        let paths = [try image("s1.png", background: sky, disc: sun),
                     try image("x.png", background: CGColor(gray: 0.1, alpha: 1), stripes: CGColor(red: 0.9, green: 0.1, blue: 0.1, alpha: 1)),
                     try image("s2.png", background: sky, disc: sun, discX: 150)]
        let vm = GalleryViewModel(similarity: ImageSimilarityIndex(storageURL: nil))
        vm.items = paths.map { MediaItem(type: .image, filePath: $0, metadata: ["seed": "1"]) }
        vm.applyFilters()
        XCTAssertEqual(vm.filteredItems.count, 3)

        await vm.showSimilar(to: vm.items[0], candidates: paths)
        XCTAssertEqual(vm.similarTo?.filePath, paths[0])
        XCTAssertEqual(vm.filteredItems.map(\.filePath), [paths[2], paths[1]])

        vm.filter.seed = "2"                                       // filters still apply on top
        vm.applyFilters()
        XCTAssertTrue(vm.filteredItems.isEmpty)
        vm.filter = GalleryFilter()
        vm.clearSimilar()
        XCTAssertNil(vm.similarTo)
        XCTAssertEqual(vm.filteredItems.count, 3)
    }
}
