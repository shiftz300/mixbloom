import AppKit

// Mark.png was extracted from the supplied artwork with ImageGen.
// Both appearances use only the template's alpha channel.
let template = NSImage(contentsOfFile: "Resources/Icon/Mark.png")!
let mask = template.cgImage(forProposedRect: nil, context: nil, hints: nil)!
func draw(_ pixels: Int, _ name: String, dark: Bool) throws {
    let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image)!
    let ctx = NSGraphicsContext.current!.cgContext
    ctx.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
    let tile = NSRect(x: 100, y: 100, width: 824, height: 824)
    let path = NSBezierPath(roundedRect: tile, xRadius: 192, yRadius: 192)
    (dark ? NSColor.black : .white).setFill()
    path.fill()
    path.addClip()
    ctx.interpolationQuality = .high
    ctx.clip(to: CGRect(x: 85, y: 106, width: 854, height: 854), mask: mask)
    (dark ? NSColor.white : .black).setFill()
    path.fill()
    NSGraphicsContext.restoreGraphicsState()
    try image.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: name))
}
for appearance in ["Light", "Dark"] {
    let dir = ".build/MixBloom\(appearance).iconset"
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    for size in [16, 32, 128, 256, 512] {
        let path = "\(dir)/icon_\(size)x\(size)"
        try draw(size, path + ".png", dark: appearance == "Dark")
        try draw(size * 2, path + "@2x.png", dark: appearance == "Dark")
    }
}
