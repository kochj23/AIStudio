//
//  InpaintTests.swift
//  AIStudioTests
//
//  Mask rendering, view→image mapping, request normalisation, the ComfyUI graph and the canvas view model.
//

import XCTest
@testable import AIStudio

final class InpaintTests: XCTestCase {

    private func pixel(_ mask: CGImage, _ x: Int, _ y: Int) -> UInt8 {
        let bytes = CFDataGetBytePtr(mask.dataProvider!.data!)!
        return bytes[y * mask.bytesPerRow + x]
    }

    func testMaskPaintsWhereTheUserPaintedTopLeftOrigin() throws {
        // A dot near the top-left and a horizontal line lower down, then erase part of the line.
        let strokes = [
            InpaintStroke(points: [CGPoint(x: 10, y: 10)], radius: 5),
            InpaintStroke(points: [CGPoint(x: 10, y: 60), CGPoint(x: 90, y: 60)], radius: 4),
            InpaintStroke(points: [CGPoint(x: 80, y: 60), CGPoint(x: 95, y: 60)], radius: 6, erase: true),
        ]
        let mask = try XCTUnwrap(InpaintMask.render(strokes, width: 100, height: 100))
        XCTAssertEqual(mask.width, 100)
        XCTAssertEqual(pixel(mask, 10, 10), 255)       // dot (row 10 from the top)
        XCTAssertEqual(pixel(mask, 10, 89), 0)         // flipped would put the dot here
        XCTAssertEqual(pixel(mask, 50, 60), 255)       // line
        XCTAssertEqual(pixel(mask, 85, 60), 0)         // erased
        XCTAssertEqual(pixel(mask, 50, 50), 0)
        let coverage = InpaintMask.coverage(mask)
        XCTAssertGreaterThan(coverage, 0.05)
        XCTAssertLessThan(coverage, 0.15)
        XCTAssertEqual(InpaintMask.coverage(try XCTUnwrap(InpaintMask.render([], width: 8, height: 8))), 0)
        XCTAssertNil(InpaintMask.render([], width: 0, height: 10))
    }

    func testViewToImageMapping() {
        let image = CGSize(width: 1000, height: 500)
        let view = CGSize(width: 400, height: 400)           // letterboxed: 400×200 at y 100
        XCTAssertEqual(InpaintGeometry.fittedRect(image: image, in: view), CGRect(x: 0, y: 100, width: 400, height: 200))
        XCTAssertEqual(InpaintGeometry.imagePoint(CGPoint(x: 200, y: 200), image: image, view: view), CGPoint(x: 500, y: 250))
        XCTAssertNil(InpaintGeometry.imagePoint(CGPoint(x: 200, y: 50), image: image, view: view))
        XCTAssertNil(InpaintGeometry.imagePoint(.zero, image: .zero, view: view))
    }

    func testRequestNormalization() {
        var r = InpaintRequest(prompt: "a red door")
        XCTAssertFalse(r.isOutpaint)
        r.padLeft = 130; r.padBottom = 5000; r.steps = 0; r.denoise = 0; r.growMask = -3
        let n = r.normalized()
        XCTAssertEqual(n.padLeft, 128)
        XCTAssertEqual(n.padBottom, 1024)
        XCTAssertEqual(n.steps, 1)
        XCTAssertEqual(n.denoise, 0.05)
        XCTAssertEqual(n.growMask, 0)
        XCTAssertTrue(n.isOutpaint)
    }

    func testWorkflowGraph() throws {
        var r = InpaintRequest(prompt: "a red door", padRight: 256)
        r.denoise = 0.8
        let wf = InpaintWorkflow.build(r, imageName: "img.png", maskName: "mask.png", seed: 7)
        func inputs(_ id: String) -> [String: Any] { ((wf[id] as? [String: Any])?["inputs"] as? [String: Any]) ?? [:] }
        func type(_ id: String) -> String? { (wf[id] as? [String: Any])?["class_type"] as? String }
        for (id, raw) in wf {
            for (_, v) in ((raw as? [String: Any])?["inputs"] as? [String: Any] ?? [:]) {
                if let l = v as? [Any], l.count == 2, let t = l[0] as? String { XCTAssertNotNil(wf[t], "\(id) → \(t)") }
            }
        }
        XCTAssertEqual(inputs("3")["image"] as? String, "mask.png")
        XCTAssertEqual(inputs("3")["channel"] as? String, "red")
        XCTAssertEqual(inputs("4")["right"] as? Int, 256)
        XCTAssertEqual(inputs("4")["feathering"] as? Int, 40)
        XCTAssertEqual(inputs("5")["operation"] as? String, "add")
        XCTAssertEqual(inputs("10")["seed"] as? Int, 7)
        XCTAssertEqual(inputs("10")["denoise"] as? Double, 0.8)
        XCTAssertEqual(type("12"), "ImageCompositeMasked")          // paste back only inside the mask
        XCTAssertEqual(type("13"), "SaveImage")
        let plain = InpaintWorkflow.build(InpaintRequest(prompt: "x"), imageName: "a", maskName: "b", seed: 1)
        XCTAssertEqual(((plain["4"] as? [String: Any])?["inputs"] as? [String: Any])?["feathering"] as? Int, 0)
    }

    @MainActor
    func testViewModelBuildsPayloadAndRefusesEmptyMask() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("inpaint-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("base.png")
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 48, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        try rep.representation(using: .png, properties: [:])!.write(to: url)

        let vm = InpaintViewModel(imageURL: url, prompt: "a lantern")
        XCTAssertEqual(vm.pixelSize, CGSize(width: 64, height: 48))
        XCTAssertFalse(vm.canGenerate)                                   // nothing painted
        XCTAssertThrowsError(try vm.payload())
        vm.request.padTop = 64
        XCTAssertTrue(vm.canGenerate)                                    // outpaint alone is enough
        vm.request.padTop = 0
        vm.begin(at: CGPoint(x: 20, y: 20)); vm.extend(to: CGPoint(x: 40, y: 20))
        XCTAssertTrue(vm.canGenerate)
        let payload = try vm.payload()
        let mask = try XCTUnwrap(NSBitmapImageRep(data: payload.mask))
        XCTAssertEqual(mask.pixelsWide, 64)
        XCTAssertEqual(mask.pixelsHigh, 48)
        XCTAssertNotNil(NSBitmapImageRep(data: payload.image))
        vm.undo()
        XCTAssertTrue(vm.strokes.isEmpty)
    }
}
