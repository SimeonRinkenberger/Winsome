// Renders the app icon as a 1024x1024 PNG: a Mac window (traffic lights in
// the title bar) whose content is split into four panes, a nod to the
// Windows logo.
// Usage: swift scripts/make_icon.swift /path/to/output.png
import AppKit

let size: CGFloat = 1024
let image = NSImage(size: NSSize(width: size, height: size))
image.lockFocus()

func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> NSColor {
    NSColor(calibratedRed: r / 255, green: g / 255, blue: b / 255, alpha: 1)
}

// Rounded-square body with a soft top-to-bottom gradient.
let inset = size * 0.1
let body = NSRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
let radius = size * 0.18
let bodyPath = NSBezierPath(roundedRect: body, xRadius: radius, yRadius: radius)
NSGradient(starting: color(250, 250, 252), ending: color(226, 229, 236))!.draw(in: bodyPath, angle: -90)
color(200, 204, 214).setStroke()
bodyPath.lineWidth = size * 0.008
bodyPath.stroke()

// Traffic lights in the title bar.
let barHeight = size * 0.15
let dot = size * 0.062
let dotY = body.maxY - barHeight / 2 - dot / 2
for (index, fill) in [color(255, 95, 87), color(254, 188, 46), color(40, 200, 64)].enumerated() {
    let x = body.minX + size * 0.07 + CGFloat(index) * dot * 1.55
    fill.setFill()
    NSBezierPath(ovalIn: NSRect(x: x, y: dotY, width: dot, height: dot)).fill()
}

// Four panes below the title bar.
let pad = size * 0.065
let gap = size * 0.03
let area = NSRect(x: body.minX + pad, y: body.minY + pad,
                  width: body.width - pad * 2, height: body.height - barHeight - pad)
let paneW = (area.width - gap) / 2
let paneH = (area.height - gap) / 2
let paneColors = [color(0, 120, 212), color(0, 164, 239), color(0, 99, 177), color(80, 140, 230)]
for row in 0..<2 {
    for column in 0..<2 {
        let pane = NSRect(x: area.minX + CGFloat(column) * (paneW + gap),
                          y: area.minY + CGFloat(1 - row) * (paneH + gap),
                          width: paneW, height: paneH)
        paneColors[row * 2 + column].setFill()
        NSBezierPath(roundedRect: pane, xRadius: size * 0.035, yRadius: size * 0.035).fill()
    }
}

image.unlockFocus()

guard let tiff = image.tiffRepresentation,
      let rep = NSBitmapImageRep(data: tiff),
      let png = rep.representation(using: .png, properties: [:]) else {
    fatalError("could not render icon")
}
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon_1024.png"
try! png.write(to: URL(fileURLWithPath: out))
print("wrote \(out)")
