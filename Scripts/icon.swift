import AppKit
let dir = URL(fileURLWithPath: "App/Assets.xcassets/AppIcon.appiconset")
try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let pixels = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1024, pixelsHigh: 1024, bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep:pixels)
let c = NSGraphicsContext.current!.cgContext
let rect=CGRect(x:0,y:0,width:1024,height:1024)
NSGradient(starting: NSColor(srgbRed:0.025,green:0.25,blue:0.66,alpha:1),ending: NSColor(srgbRed:0.03,green:0.83,blue:0.74,alpha:1))!.draw(in:rect,angle:66)
c.setLineCap(.round)
c.setLineJoin(.round)
for i in 0..<3 {
 let y=CGFloat(i)*77
 c.move(to:CGPoint(x:-15,y:155+y))
 c.addCurve(to:CGPoint(x:1040,y:265+y),control1:CGPoint(x:410,y:-90+y),control2:CGPoint(x:735,y:492+y))
 c.addLine(to:CGPoint(x:1040,y:0))
 c.addLine(to:.zero)
 c.closePath()
 c.setFillColor(NSColor.white.withAlphaComponent(0.15).cgColor)
 c.fillPath()
}
c.setStrokeColor(NSColor.white.cgColor)
c.setLineWidth(92)
c.move(to:CGPoint(x:512,y:792)); c.addLine(to:CGPoint(x:512,y:339))
c.move(to:CGPoint(x:279,y:551)); c.addLine(to:CGPoint(x:512,y:318));c.addLine(to:CGPoint(x:745,y:551));c.strokePath()
try pixels.representation(using:.png,properties:[:])!.write(to:dir.appendingPathComponent("Icon.png"))
try #"{"images":[{"idiom":"universal","platform":"ios","size":"1024x1024","filename":"Icon.png"}],"info":{"author":"xcode","version":1}}"#.write(to:dir.appendingPathComponent("Contents.json"),atomically:true,encoding:.utf8)
try #"{"info":{"author":"xcode","version":1}}"#.write(to:dir.deletingLastPathComponent().appendingPathComponent("Contents.json"),atomically:true,encoding:.utf8)
