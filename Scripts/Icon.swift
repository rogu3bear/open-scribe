import AppKit

// The six strokes are the same two voices as the mark at the head of the library.
let folder = URL(filePath: CommandLine.arguments[1])
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let width = size * scale
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: width,
                                      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        let ctx = NSGraphicsContext(bitmapImageRep: bitmap)!
        NSGraphicsContext.current = ctx
        let factor = CGFloat(width) / 1024
        ctx.cgContext.scaleBy(x: factor, y: factor)
        NSColor(srgbRed: 45/255, green: 32/255, blue: 52/255, alpha: 1).setFill()
        NSBezierPath(roundedRect: NSRect(x: 92, y: 92, width: 840, height: 840), xRadius: 185, yRadius: 185).fill()
        for (index, h) in [184, 368, 548, 320, 432, 220].enumerated() {
            let color = index < 3 ? NSColor(srgbRed: 1, green: 137/255, blue: 105/255, alpha: 1)
                                  : NSColor(srgbRed: 216/255, green: 198/255, blue: 244/255, alpha: 1)
            color.setFill()
            let bar = NSRect(x: 202 + index * 110, y: 512 - h / 2, width: 70, height: h)
            NSBezierPath(roundedRect: bar, xRadius: 35, yRadius: 35).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        let suffix = scale == 2 ? "@2x" : ""
        try bitmap.representation(using: .png, properties: [:])!.write(
            to: folder.appending(path: "icon_\(size)x\(size)\(suffix).png"))
    }
}
