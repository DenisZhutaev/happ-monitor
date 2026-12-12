import AppKit
let root = URL(fileURLWithPath:CommandLine.arguments[1])
for size in [16,32,128,256,512] {
    for scale in [1,2] {
        let n = size * scale
        let image = NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:n,pixelsHigh:n,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep:image)
        let transform = NSAffineTransform(); transform.scale(by:CGFloat(n)/1024); transform.concat()
        let box = NSBezierPath(roundedRect:NSRect(x:92,y:92,width:840,height:840),xRadius:192,yRadius:192)
        let shadow = NSShadow(); shadow.shadowBlurRadius = 28; shadow.shadowOffset = NSSize(width:0,height:-14)
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.35); shadow.set()
        NSColor.black.setFill(); box.fill()
        NSShadow().set()
        NSGradient(starting:NSColor(srgbRed:0.045,green:0.085,blue:0.16,alpha:1),ending:NSColor(srgbRed:0.13,green:0.25,blue:0.37,alpha:1))!.draw(in:box,angle:73)
        func stroke(_ pts:[(Int,Int)], _ color:NSColor) {
            let path = NSBezierPath(); path.lineWidth = 79; path.lineCapStyle = .round; path.lineJoinStyle = .round
            for (i,p) in pts.enumerated() {
                let v = NSPoint(x:p.0,y:p.1)
                if i == 0 { path.move(to:v) } else { path.line(to:v) }
            }
            color.setStroke(); path.stroke()
        }
        stroke([(242,316),(242,708)],.white); stroke([(242,512),(465,512)],.white)
        stroke([(465,316),(465,708),(625,518),(782,708),(782,316)],.white)
        stroke([(465,380),(465,644)],NSColor(srgbRed:0.19,green:0.86,blue:0.53,alpha:1))
        NSGraphicsContext.restoreGraphicsState()
        let file = "icon_\(size)x\(size)" + (scale == 2 ? "@2x" : "") + ".png"
        try image.representation(using:.png,properties:[:])!.write(to:root.appendingPathComponent(file))
    }
}
