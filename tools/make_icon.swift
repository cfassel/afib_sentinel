import AppKit
let size = 1024.0
let cs = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: 1024, height: 1024, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
// Night-blue gradient background
let grad = CGGradient(colorsSpace: cs, colors: [CGColor(red: 0.05, green: 0.07, blue: 0.16, alpha: 1), CGColor(red: 0.02, green: 0.02, blue: 0.06, alpha: 1)] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: size), end: CGPoint(x: 0, y: 0), options: [])
// Crescent moon
ctx.setFillColor(CGColor(red: 0.95, green: 0.9, blue: 0.7, alpha: 1))
ctx.fillEllipse(in: CGRect(x: 640, y: 700, width: 220, height: 220))
ctx.setFillColor(CGColor(red: 0.05, green: 0.07, blue: 0.16, alpha: 1))
ctx.fillEllipse(in: CGRect(x: 700, y: 740, width: 220, height: 220))
// ECG trace with an early beat
let pts: [(Double, Double)] = [(90,430),(250,430),(290,470),(320,430),(360,430),(395,250),(430,640),(465,430),(540,430),(570,330),(600,560),(630,430),(700,430),(735,250),(770,640),(805,430),(934,430)]
ctx.setStrokeColor(CGColor(red: 1.0, green: 0.36, blue: 0.38, alpha: 1))
ctx.setLineWidth(46); ctx.setLineCap(.round); ctx.setLineJoin(.round)
ctx.move(to: CGPoint(x: pts[0].0, y: pts[0].1))
for p in pts.dropFirst() { ctx.addLine(to: CGPoint(x: p.0, y: p.1)) }
ctx.strokePath()
let img = ctx.makeImage()!
let rep = NSBitmapImageRep(cgImage: img)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
