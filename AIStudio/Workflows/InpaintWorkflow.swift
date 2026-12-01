//
//  InpaintWorkflow.swift
//  AIStudio
//
//  Inpainting and outpainting through ComfyUI core nodes. The user paints a mask (white = regenerate) over a gallery
//  image and can extend the canvas on any side. The graph: LoadImage + LoadImageMask → ImagePadForOutpaint (padding
//  plus its mask) → MaskComposite (painted mask added at the pad offset) → GrowMask → InpaintModelConditioning →
//  KSampler → VAEDecode → ImageCompositeMasked (paste the result only inside the mask, so untouched pixels stay
//  byte-identical) → SaveImage.
//
//  Copyright © 2026 Jordan Koch. All rights reserved.
//

import AppKit
import CoreGraphics
import ImageIO

/// One brush stroke in image pixel coordinates (origin top-left).
struct InpaintStroke: Equatable {
    var points: [CGPoint]
    var radius: CGFloat
    var erase = false
}

enum InpaintMask {
    /// Renders strokes into an 8-bit grayscale mask the size of the image: white = regenerate.
    static func render(_ strokes: [InpaintStroke], width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0,
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        ctx.setFillColor(gray: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // Flip so stroke coordinates (top-left origin) land where the user painted.
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1, y: -1)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        for stroke in strokes where !stroke.points.isEmpty {
            let level: CGFloat = stroke.erase ? 0 : 1
            ctx.setStrokeColor(gray: level, alpha: 1)
            ctx.setFillColor(gray: level, alpha: 1)
            ctx.setLineWidth(stroke.radius * 2)
            if stroke.points.count == 1 {
                let p = stroke.points[0]
                ctx.fillEllipse(in: CGRect(x: p.x - stroke.radius, y: p.y - stroke.radius, width: stroke.radius * 2, height: stroke.radius * 2))
            } else {
                ctx.addLines(between: stroke.points)
                ctx.strokePath()
            }
        }
        return ctx.makeImage()
    }

    /// Fraction of the mask that is painted (0–1).
    static func coverage(_ mask: CGImage) -> Double {
        guard let data = mask.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { return 0 }
        var painted = 0
        for y in 0..<mask.height {
            let row = bytes + y * mask.bytesPerRow
            for x in 0..<mask.width where row[x] > 127 { painted += 1 }
        }
        return Double(painted) / Double(max(1, mask.width * mask.height))
    }

    static func png(_ image: CGImage) -> Data? {
        let rep = NSBitmapImageRep(cgImage: image)
        return rep.representation(using: .png, properties: [:])
    }

    /// Pixel size of an image file (NSImage.size is in points and lies for Retina images).
    static func pixelSize(of url: URL) -> (width: Int, height: Int)? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return (w, h)
    }
}

/// Maps a point in the on-screen (aspect-fit) view to image pixels.
enum InpaintGeometry {
    static func fittedRect(image: CGSize, in view: CGSize) -> CGRect {
        guard image.width > 0, image.height > 0 else { return .zero }
        let scale = min(view.width / image.width, view.height / image.height)
        let size = CGSize(width: image.width * scale, height: image.height * scale)
        return CGRect(x: (view.width - size.width) / 2, y: (view.height - size.height) / 2, width: size.width, height: size.height)
    }

    /// nil when the point is outside the image.
    static func imagePoint(_ p: CGPoint, image: CGSize, view: CGSize) -> CGPoint? {
        let r = fittedRect(image: image, in: view)
        guard r.width > 0, r.contains(p) else { return nil }
        return CGPoint(x: (p.x - r.minX) * image.width / r.width, y: (p.y - r.minY) * image.height / r.height)
    }
}

struct InpaintRequest: Equatable {
    var prompt: String
    var negativePrompt = ""
    var checkpoint = "sd_xl_base_1.0.safetensors"
    var steps = 25
    var cfg = 7.0
    /// 1.0 repaints the masked area from scratch; lower keeps more of what was there.
    var denoise = 1.0
    var seed = -1
    var padLeft = 0, padTop = 0, padRight = 0, padBottom = 0
    /// Grows the mask a little so the seam blends.
    var growMask = 8

    var isOutpaint: Bool { padLeft + padTop + padRight + padBottom > 0 }

    /// Padding in multiples of 8 (latent grid), 0–1024; sane sampler values.
    func normalized() -> InpaintRequest {
        var r = self
        func pad(_ v: Int) -> Int { min(1024, max(0, (v / 8) * 8)) }
        r.padLeft = pad(padLeft); r.padTop = pad(padTop); r.padRight = pad(padRight); r.padBottom = pad(padBottom)
        r.steps = min(100, max(1, steps))
        r.cfg = min(30, max(1, cfg))
        r.denoise = min(1, max(0.05, denoise))
        r.growMask = min(64, max(0, growMask))
        return r
    }
}

enum InpaintWorkflow {
    static func build(_ request: InpaintRequest, imageName: String, maskName: String, seed: Int) -> [String: Any] {
        let r = request.normalized()
        return [
            "1": ["class_type": "CheckpointLoaderSimple", "inputs": ["ckpt_name": r.checkpoint]],
            "2": ["class_type": "LoadImage", "inputs": ["image": imageName]],
            "3": ["class_type": "LoadImageMask", "inputs": ["image": maskName, "channel": "red"]],
            "4": ["class_type": "ImagePadForOutpaint", "inputs": [
                "image": ["2", 0], "left": r.padLeft, "top": r.padTop, "right": r.padRight, "bottom": r.padBottom,
                "feathering": r.isOutpaint ? 40 : 0,
            ] as [String: Any]],
            "5": ["class_type": "MaskComposite", "inputs": [
                "destination": ["4", 1], "source": ["3", 0], "x": r.padLeft, "y": r.padTop, "operation": "add",
            ] as [String: Any]],
            "6": ["class_type": "GrowMask", "inputs": ["mask": ["5", 0], "expand": r.growMask, "tapered_corners": true] as [String: Any]],
            "7": ["class_type": "CLIPTextEncode", "inputs": ["text": r.prompt, "clip": ["1", 1]] as [String: Any]],
            "8": ["class_type": "CLIPTextEncode", "inputs": ["text": r.negativePrompt, "clip": ["1", 1]] as [String: Any]],
            "9": ["class_type": "InpaintModelConditioning", "inputs": [
                "positive": ["7", 0], "negative": ["8", 0], "vae": ["1", 2], "pixels": ["4", 0], "mask": ["6", 0], "noise_mask": true,
            ] as [String: Any]],
            "10": ["class_type": "KSampler", "inputs": [
                "model": ["1", 0], "positive": ["9", 0], "negative": ["9", 1], "latent_image": ["9", 2],
                "seed": seed, "steps": r.steps, "cfg": r.cfg, "sampler_name": "euler_ancestral", "scheduler": "normal", "denoise": r.denoise,
            ] as [String: Any]],
            "11": ["class_type": "VAEDecode", "inputs": ["samples": ["10", 0], "vae": ["1", 2]] as [String: Any]],
            "12": ["class_type": "ImageCompositeMasked", "inputs": [
                "destination": ["4", 0], "source": ["11", 0], "x": 0, "y": 0, "resize_source": false, "mask": ["6", 0],
            ] as [String: Any]],
            "13": ["class_type": "SaveImage", "inputs": ["images": ["12", 0], "filename_prefix": "AIStudio_inpaint"] as [String: Any]],
        ]
    }
}
