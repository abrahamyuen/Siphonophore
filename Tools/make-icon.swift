import AppKit

// Draws Siphonophore app icon concepts on Apple's 1024 grid (824 squircle body).
let args = CommandLine.arguments
let concept = args[1], outPath = args[2], size = CGFloat(Double(args[3]) ?? 1024)

func green(_ t: CGFloat) -> NSColor { // 0 = top (lighter), 1 = bottom
    NSColor(srgbRed: 0.32 - 0.18*t, green: 0.86 - 0.22*t, blue: 0.44 - 0.14*t, alpha: 1)
}

let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size), bitsPerSample: 8,
                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
let ctx = NSGraphicsContext(bitmapImageRep: rep)!
NSGraphicsContext.current = ctx
let cg = ctx.cgContext
cg.scaleBy(x: size/1024, y: size/1024)

let body = NSRect(x: 100, y: 100, width: 824, height: 824)
let squircle = NSBezierPath(roundedRect: body, xRadius: 185, yRadius: 185)
// soft shadow
NSGraphicsContext.saveGraphicsState()
let sh = NSShadow(); sh.shadowColor = NSColor.black.withAlphaComponent(0.28); sh.shadowOffset = NSSize(width: 0, height: -10); sh.shadowBlurRadius = 22
sh.set(); green(0.5).setFill(); squircle.fill()
NSGraphicsContext.restoreGraphicsState()
NSGraphicsContext.saveGraphicsState()
squircle.addClip()
NSGradient(colors: [green(0), green(1)])!.draw(in: body, angle: -90)
// gentle top highlight
NSGradient(colors: [NSColor.white.withAlphaComponent(0.16), NSColor.white.withAlphaComponent(0)])!
    .draw(in: NSRect(x: 100, y: 512, width: 824, height: 412), angle: -90)
NSGraphicsContext.restoreGraphicsState()

let white = NSColor.white
func stroke(_ p: NSBezierPath, _ w: CGFloat, _ c: NSColor = white) {
    p.lineWidth = w; p.lineCapStyle = .round; p.lineJoinStyle = .round; c.setStroke(); p.stroke()
}
// soft glyph shadow for depth
let gsh = NSShadow(); gsh.shadowColor = NSColor(srgbRed: 0, green: 0.25, blue: 0.1, alpha: 0.35); gsh.shadowOffset = NSSize(width: 0, height: -8); gsh.shadowBlurRadius = 18
gsh.set()

switch concept {
case "chain":
    // A siphonophore: a float on top, a stem with bells along it, ending in a downward arrow.
    white.setFill()
    NSBezierPath(ovalIn: NSRect(x: 447, y: 655, width: 130, height: 175)).fill()
    let stem = NSBezierPath(); stem.move(to: NSPoint(x: 512, y: 670)); stem.line(to: NSPoint(x: 512, y: 250)); stroke(stem, 26)
    for (i, y) in [CGFloat(590), 500, 410].enumerated() {
        let w = CGFloat(118 - i*16), h = CGFloat(82 - i*10)
        for side in [-1.0, 1.0] as [CGFloat] {
            NSGraphicsContext.saveGraphicsState()
            let t = NSAffineTransform(); t.translateX(by: 512 + side * (w/2 + 6), yBy: y); t.rotate(byDegrees: side * -22); t.concat()
            NSBezierPath(roundedRect: NSRect(x: -w/2, y: -h/2, width: w, height: h), xRadius: h/2, yRadius: h/2).fill()
            NSGraphicsContext.restoreGraphicsState()
        }
    }
    let arrow = NSBezierPath(); arrow.move(to: NSPoint(x: 446, y: 314)); arrow.line(to: NSPoint(x: 512, y: 246)); arrow.line(to: NSPoint(x: 578, y: 314)); stroke(arrow, 26)
case "bell":
    // A jellyfish-like bell whose middle tentacle becomes a downward arrow.
    let dome = NSBezierPath()
    dome.move(to: NSPoint(x: 302, y: 560))
    dome.curve(to: NSPoint(x: 512, y: 790), controlPoint1: NSPoint(x: 302, y: 700), controlPoint2: NSPoint(x: 400, y: 790))
    dome.curve(to: NSPoint(x: 722, y: 560), controlPoint1: NSPoint(x: 624, y: 790), controlPoint2: NSPoint(x: 722, y: 700))
    // scalloped rim
    let n = 4
    for k in 0..<n {
        let x0 = 722 - CGFloat(k) * 420/CGFloat(n), x1 = x0 - 420/CGFloat(n)
        dome.curve(to: NSPoint(x: x1, y: 560), controlPoint1: NSPoint(x: x0 - 10, y: 525), controlPoint2: NSPoint(x: x1 + 10, y: 525))
    }
    dome.close(); white.setFill(); dome.fill()
    func tentacle(_ x: CGFloat, _ phase: CGFloat, _ len: CGFloat) {
        let p = NSBezierPath(); p.move(to: NSPoint(x: x, y: 520))
        var y: CGFloat = 520; var s = phase
        while y > 520 - len { p.curve(to: NSPoint(x: x, y: y - 80), controlPoint1: NSPoint(x: x + 34*s, y: y - 26), controlPoint2: NSPoint(x: x + 34*s, y: y - 54)); y -= 80; s = -s }
        stroke(p, 22, white.withAlphaComponent(0.85))
    }
    tentacle(380, 1, 160); tentacle(644, -1, 160)
    let mid = NSBezierPath(); mid.move(to: NSPoint(x: 512, y: 520)); mid.line(to: NSPoint(x: 512, y: 236)); stroke(mid, 30)
    let arrow = NSBezierPath(); arrow.move(to: NSPoint(x: 440, y: 308)); arrow.line(to: NSPoint(x: 512, y: 232)); arrow.line(to: NSPoint(x: 584, y: 308)); stroke(arrow, 30)
case "drives":
    // A card flowing into a drive through a chain of beads, with a check.
    let card = NSBezierPath()
    card.move(to: NSPoint(x: 230, y: 520)); card.line(to: NSPoint(x: 230, y: 760)); card.line(to: NSPoint(x: 345, y: 760)); card.line(to: NSPoint(x: 400, y: 705)); card.line(to: NSPoint(x: 400, y: 520)); card.close()
    stroke(card, 26)
    for (i, t) in [CGFloat(0.18), 0.38, 0.58, 0.78].enumerated() {
        let x = 440 + t * 220, y = 520 - t * 110 + sin(t * .pi) * 40
        let r = CGFloat(20 + i*3)
        white.setFill(); NSBezierPath(ovalIn: NSRect(x: x - r, y: y - r, width: 2*r, height: 2*r)).fill()
    }
    let drive = NSBezierPath(roundedRect: NSRect(x: 520, y: 250, width: 280, height: 190), xRadius: 40, yRadius: 40)
    stroke(drive, 26)
    let check = NSBezierPath(); check.move(to: NSPoint(x: 600, y: 345)); check.line(to: NSPoint(x: 645, y: 300)); check.line(to: NSPoint(x: 725, y: 385)); stroke(check, 26)
default: break
}
NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: outPath))
