// Renders the app icon to a 1024x1024 PNG.
// Usage: swift Resources/make_icon.swift <output.png>
import AppKit

let size: CGFloat = 1024
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon_1024.png"

let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let ctx = NSGraphicsContext.current!.cgContext

// macOS icon grid: 824pt body centered in 1024 canvas, with drop shadow.
let body = CGRect(x: 100, y: 100, width: 824, height: 824)
let radius: CGFloat = 185
let squircle = CGPath(roundedRect: body, cornerWidth: radius, cornerHeight: radius, transform: nil)

ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: NSColor.black.withAlphaComponent(0.35).cgColor)
ctx.addPath(squircle)
ctx.setFillColor(NSColor.black.cgColor)
ctx.fillPath()
ctx.restoreGState()

// Background gradient: deep indigo -> violet.
ctx.saveGState()
ctx.addPath(squircle)
ctx.clip()
let bg = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [
    NSColor(red: 0.20, green: 0.16, blue: 0.55, alpha: 1).cgColor,
    NSColor(red: 0.47, green: 0.27, blue: 0.86, alpha: 1).cgColor,
] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(bg, start: CGPoint(x: 0, y: 100), end: CGPoint(x: 0, y: 924), options: [])

// Soft top highlight.
let hi = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [
    NSColor.white.withAlphaComponent(0.18).cgColor,
    NSColor.white.withAlphaComponent(0).cgColor,
] as CFArray, locations: [0, 1])!
ctx.drawRadialGradient(hi, startCenter: CGPoint(x: 512, y: 960), startRadius: 0,
                       endCenter: CGPoint(x: 512, y: 960), endRadius: 620, options: [])

// Waveform bars (sound -> text).
let heights: [CGFloat] = [120, 230, 360, 470, 330, 420, 250, 150]
let barW: CGFloat = 44, gap: CGFloat = 30
let total = CGFloat(heights.count) * barW + CGFloat(heights.count - 1) * gap
var x = 512 - total / 2
let midY: CGFloat = 540
ctx.setFillColor(NSColor.white.cgColor)
for h in heights {
    let r = CGRect(x: x, y: midY - h / 2, width: barW, height: h)
    ctx.addPath(CGPath(roundedRect: r, cornerWidth: barW / 2, cornerHeight: barW / 2, transform: nil))
    x += barW + gap
}
ctx.fillPath()

// Text lines under the waveform (the transcript/summary).
ctx.setFillColor(NSColor.white.withAlphaComponent(0.55).cgColor)
for (i, w) in [CGFloat(420), 300].enumerated() {
    let r = CGRect(x: 512 - 210, y: 250 - CGFloat(i) * 56, width: w, height: 26)
    ctx.addPath(CGPath(roundedRect: r, cornerWidth: 13, cornerHeight: 13, transform: nil))
}
ctx.fillPath()

// Red record dot, top-right.
ctx.setShadow(offset: .zero, blur: 18, color: NSColor.black.withAlphaComponent(0.3).cgColor)
ctx.setFillColor(NSColor(red: 1.0, green: 0.27, blue: 0.30, alpha: 1).cgColor)
ctx.fillEllipse(in: CGRect(x: 722, y: 722, width: 120, height: 120))
ctx.setShadow(offset: .zero, blur: 0, color: nil)
ctx.setStrokeColor(NSColor.white.cgColor)
ctx.setLineWidth(12)
ctx.strokeEllipse(in: CGRect(x: 722, y: 722, width: 120, height: 120))
ctx.restoreGState()

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
print("Wrote \(out)")
