// 앱 아이콘 1024px PNG를 그림. 사용: swift make-icon.swift out.png
import AppKit

let s: CGFloat = 1024
func c(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> NSColor { NSColor(calibratedRed: r/255, green: g/255, blue: b/255, alpha: 1) }

let img = NSImage(size: NSSize(width: s, height: s), flipped: false) { r in
    let path = NSBezierPath(roundedRect: r.insetBy(dx: 100, dy: 100), xRadius: 185, yRadius: 185)
    NSGradient(starting: c(70, 200, 170), ending: c(30, 120, 200))!.draw(in: path, angle: -90)   // 민트 → 파랑
    let cfg = NSImage.SymbolConfiguration(pointSize: 480, weight: .semibold).applying(.init(paletteColors: [.white]))
    let sym = NSImage(systemSymbolName: "memorychip", accessibilityDescription: nil)!.withSymbolConfiguration(cfg)!
    let sz = sym.size
    sym.draw(in: NSRect(x: (s - sz.width) / 2, y: (s - sz.height) / 2, width: sz.width, height: sz.height))
    return true
}
let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
