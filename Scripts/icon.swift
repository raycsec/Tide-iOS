import AppKit
let dir = URL(fileURLWithPath: "App/Assets.xcassets/AppIcon.appiconset")
try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let space=CGColorSpaceCreateDeviceRGB()
let c=CGContext(data:nil,width:1024,height:1024,bitsPerComponent:8,bytesPerRow:4096,space:space,bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue)!
let rect=CGRect(x:0,y:0,width:1024,height:1024)
let gradient=CGGradient(colorsSpace:space,colors:[NSColor(srgbRed:0.025,green:0.25,blue:0.66,alpha:1).cgColor,NSColor(srgbRed:0.03,green:0.83,blue:0.74,alpha:1).cgColor] as CFArray,locations:[0,1])!
c.drawLinearGradient(gradient,start:.zero,end:CGPoint(x:400,y:1024),options:[.drawsBeforeStartLocation,.drawsAfterEndLocation])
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
let pixels=NSBitmapImageRep(cgImage:c.makeImage()!)
try pixels.representation(using:.png,properties:[:])!.write(to:dir.appendingPathComponent("Icon.png"))
try #"{"images":[{"idiom":"universal","platform":"ios","size":"1024x1024","filename":"Icon.png"}],"info":{"author":"xcode","version":1}}"#.write(to:dir.appendingPathComponent("Contents.json"),atomically:true,encoding:.utf8)
try #"{"info":{"author":"xcode","version":1}}"#.write(to:dir.deletingLastPathComponent().appendingPathComponent("Contents.json"),atomically:true,encoding:.utf8)
