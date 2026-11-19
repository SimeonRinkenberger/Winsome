// Renders the app icon (a red close button) as a 1024x1024 PNG.
// Usage: swift scripts/make_icon.swift /path/to/output.png
import AppKit

let size: CGFloat = 1024
let image = NSImage(size: NSSize(width: size, height: size))
image.lockFocus()

let inset = size * 0.09
let circleRect = NSRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
let circle = NSBezierPath(ovalIn: circleRect)
NSColor(calibratedRed: 1.00, green: 0.373, blue: 0.341, alpha: 1).setFill() // traffic-light red
circle.fill()
circle.lineWidth = size * 0.015
NSColor(calibratedRed: 0.85, green: 0.29, blue: 0.26, alpha: 1).setStroke()
circle.stroke()

let cross = NSBezierPath()
let center = size / 2
let reach = size * 0.17
cross.move(to: NSPoint(x: center - reach, y: center - reach))
cross.line(to: NSPoint(x: center + reach, y: center + reach))
cross.move(to: NSPoint(x: center - reach, y: center + reach))
cross.line(to: NSPoint(x: center + reach, y: center - reach))
cross.lineWidth = size * 0.075
cross.lineCapStyle = .round
NSColor(calibratedRed: 0.55, green: 0.06, blue: 0.05, alpha: 1).setStroke()
cross.stroke()

image.unlockFocus()

guard let tiff = image.tiffRepresentation,
      let rep = NSBitmapImageRep(data: tiff),
      let png = rep.representation(using: .png, properties: [:]) else {
    fatalError("could not render icon")
}
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon_1024.png"
try! png.write(to: URL(fileURLWithPath: out))
print("wrote \(out)")
