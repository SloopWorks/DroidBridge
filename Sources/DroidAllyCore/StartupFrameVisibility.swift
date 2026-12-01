import CoreGraphics

/// A bounded thumbnail check for the nearly uniform dark frames Android may
/// emit before an activity draws. Run only until the native window shows video.
public enum StartupFrameVisibility {
    public static func hasVisibleContent(_ image: CGImage) -> Bool {
        let side = 8
        let bytesPerRow = side * 4
        var pixels = [UInt8](repeating: 0, count: side * bytesPerRow)
        return pixels.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: side, height: side,
                                          bitsPerComponent: 8, bytesPerRow: bytesPerRow,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else {
                return true
            }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            var darkest = 255
            var brightest = 0
            for index in stride(from: 0, to: bytes.count, by: 4) {
                let red = Int(bytes[index]), green = Int(bytes[index + 1]), blue = Int(bytes[index + 2])
                darkest = min(darkest, red, green, blue)
                brightest = max(brightest, red, green, blue)
                // Keep the original brightness test and recognize contrast in
                // dark themes, even when all sampled channels are below it.
                if brightest >= 24 || brightest - darkest >= 10 { return true }
            }
            return false
        }
    }
}
