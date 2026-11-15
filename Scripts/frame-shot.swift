// frame-shot.swift — put a window screenshot on a soft gradient with a drop shadow (README images).
//   swift Scripts/frame-shot.swift <in.png> <out.png> [canvas-width]
// Input: a `screencapture -o -l` window PNG (transparent rounded corners). Output: 16:10 canvas.
import AppKit
import CoreGraphics
import Foundation

let args = CommandLine.arguments
guard args.count >= 3, let src = NSImage(contentsOfFile: args[1]),
      let cg = src.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
    FileHandle.standardError.write("usage: frame-shot <in.png> <out.png> [width]\n".data(using: .utf8)!); exit(1)
}
let W = Double(args.count > 3 ? Int(args[3]) ?? 3200 : 3200), H = (W / 1.6).rounded()
let win = CGSize(width: cg.width, height: cg.height)
let scale = min((W * 0.86) / win.width, (H * 0.86) / win.height)
let size = CGSize(width: win.width * scale, height: win.height * scale)
let origin = CGPoint(x: (W - size.width) / 2, y: (H - size.height) / 2 - H * 0.005)

let cs = CGColorSpace(name: CGColorSpace.displayP3)!
let ctx = CGContext(data: nil, width: Int(W), height: Int(H), bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
func c(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) -> CGColor { CGColor(colorSpace: cs, components: [r, g, b, a])! }

// Background: deep indigo → teal diagonal, plus two soft glows.
let bg = CGGradient(colorsSpace: cs, colors: [c(0.07, 0.08, 0.18), c(0.10, 0.13, 0.30), c(0.05, 0.20, 0.24)] as CFArray,
                    locations: [0, 0.55, 1])!
ctx.drawLinearGradient(bg, start: CGPoint(x: 0, y: H), end: CGPoint(x: W, y: 0), options: [])
for (x, y, r, col) in [(0.18, 0.85, 0.55, c(0.37, 0.55, 1.0, 0.30)), (0.85, 0.12, 0.5, c(0.21, 0.76, 0.71, 0.22))] {
    let g = CGGradient(colorsSpace: cs, colors: [col, c(0, 0, 0, 0)] as CFArray, locations: [0, 1])!
    ctx.drawRadialGradient(g, startCenter: CGPoint(x: W * x, y: H * y), startRadius: 0,
                           endCenter: CGPoint(x: W * x, y: H * y), endRadius: W * r, options: [])
}

// Window with a large, soft shadow.
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -W * 0.008), blur: W * 0.03, color: c(0, 0, 0, 0.55))
ctx.draw(cg, in: CGRect(origin: origin, size: size))
ctx.restoreGState()
ctx.draw(cg, in: CGRect(origin: origin, size: size))

let out = ctx.makeImage()!
let rep = NSBitmapImageRep(cgImage: out)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: args[2]))
print(args[2])
