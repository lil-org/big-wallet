import AppKit

@MainActor
extension NSImage {
    func withCornerRadius(_ cornerRadius: CGFloat) -> NSImage {
        let x = cornerRadius * 2
        let newImage = NSImage(size: CGSize(width: x, height: x))
        newImage.lockFocus()
        defer { newImage.unlockFocus() }
        guard let ctx = NSGraphicsContext.current?.cgContext else { return self }
        let rect = NSRect(x: 0, y: 0, width: x, height: x)
        let path = CGPath(roundedRect: rect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
        ctx.addPath(path)
        ctx.clip()
        draw(in: rect)
        return newImage
    }
}
