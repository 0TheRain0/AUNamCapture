// Draws AU NAM Capture's app icon (1024x1024 PNG): a dial arc with a waveform that turns from a
// clean sine into a driven, clipped wave. Usage: swift scripts/make_icon.swift out.png
// Rebuild Support/AppIcon.icns with scripts/make_icon.sh.

import AppKit
import CoreGraphics

let S: CGFloat = 1024
let cs = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: Int(S), height: Int(S), bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
func c(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor { CGColor(colorSpace: cs, components: [r, g, b, a])! }

// macOS icon grid: 824x824 body centered, corner radius ~185, with drop shadow.
let body = CGRect(x: 100, y: 100, width: 824, height: 824)
let shape = CGPath(roundedRect: body, cornerWidth: 186, cornerHeight: 186, transform: nil)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: c(0, 0, 0, 0.45))
ctx.addPath(shape); ctx.setFillColor(c(0.1, 0.1, 0.11)); ctx.fillPath()
ctx.restoreGState()

// Background gradient.
ctx.saveGState()
ctx.addPath(shape); ctx.clip()
let bg = CGGradient(colorsSpace: cs, colors: [c(0.20, 0.20, 0.22), c(0.07, 0.07, 0.08)] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(bg, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
// Warm glow behind the center.
let glow = CGGradient(colorsSpace: cs, colors: [c(1.0, 0.48, 0.18, 0.35), c(1.0, 0.48, 0.18, 0)] as CFArray, locations: [0, 1])!
ctx.drawRadialGradient(glow, startCenter: CGPoint(x: 512, y: 512), startRadius: 0, endCenter: CGPoint(x: 512, y: 512), endRadius: 420, options: [])

// Knob ring: orange gradient arc (like a dial at ~3/4).
let center = CGPoint(x: 512, y: 512)
let ringR: CGFloat = 300
ctx.setLineCap(.round)
ctx.setLineWidth(44)
ctx.setStrokeColor(c(1, 1, 1, 0.08))
ctx.addArc(center: center, radius: ringR, startAngle: CGFloat.pi * 1.25, endAngle: -CGFloat.pi * 0.25, clockwise: true)
ctx.strokePath()
ctx.saveGState()
let arc = CGMutablePath()
arc.addArc(center: center, radius: ringR, startAngle: CGFloat.pi * 1.25, endAngle: CGFloat.pi * 0.05, clockwise: true)
ctx.addPath(arc.copy(strokingWithWidth: 44, lineCap: .round, lineJoin: .round, miterLimit: 10))
ctx.clip()
let og = CGGradient(colorsSpace: cs, colors: [c(1.0, 0.72, 0.30), c(1.0, 0.42, 0.14), c(0.93, 0.25, 0.12)] as CFArray, locations: [0, 0.5, 1])!
ctx.drawLinearGradient(og, start: CGPoint(x: 200, y: 300), end: CGPoint(x: 820, y: 760), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
ctx.restoreGState()

// Waveform across the middle: clean sine on the left turning into a driven, flattened wave on the right.
let wave = CGMutablePath()
let x0: CGFloat = 312, x1: CGFloat = 712
let n = 360
for i in 0...n {
    let t = CGFloat(i) / CGFloat(n)
    let x = x0 + (x1 - x0) * t
    let phase = t * 2 * .pi * 2.25
    let drive = 0.6 + 7 * t * t
    let y = 500 + 115 * tanh(drive * sin(phase)) / tanh(drive)
    if i == 0 { wave.move(to: CGPoint(x: x, y: y)) } else { wave.addLine(to: CGPoint(x: x, y: y)) }
}
ctx.setShadow(offset: .zero, blur: 26, color: c(1.0, 0.55, 0.2, 0.95))
ctx.beginTransparencyLayer(auxiliaryInfo: nil)
ctx.addPath(wave.copy(strokingWithWidth: 32, lineCap: .round, lineJoin: .round, miterLimit: 10))
ctx.setFillColor(c(1, 0.97, 0.92))
ctx.fillPath()
ctx.endTransparencyLayer()
ctx.restoreGState()

// Subtle top highlight edge.
ctx.saveGState()
ctx.addPath(shape); ctx.setStrokeColor(c(1, 1, 1, 0.10)); ctx.setLineWidth(3); ctx.strokePath()
ctx.restoreGState()

let img = ctx.makeImage()!
let rep = NSBitmapImageRep(cgImage: img)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
