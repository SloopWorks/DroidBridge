import XCTest
import CoreGraphics
@testable import DroidAllyCore
final class StartupFrameVisibilityTests:XCTestCase {
    func image(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, withDarkDetail: Bool = false) throws -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = try XCTUnwrap(CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8,
                                              bytesPerRow: 256, space: colorSpace,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColorSpace(colorSpace)
        context.setFillColor([r, g, b, 1])
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        if withDarkDetail {
            context.setFillColor([0.075, 0.075, 0.075, 1])
            context.fill(CGRect(x: 32, y: 0, width: 32, height: 64))
        }
        return try XCTUnwrap(context.makeImage())
    }
    func testInitialSolidBlackAndNearBlackAreHeld() throws {
        XCTAssertFalse(StartupFrameVisibility.hasVisibleContent(try image(0,0,0)))
        XCTAssertFalse(StartupFrameVisibility.hasVisibleContent(try image(0.02,0.02,0.02)))
    }
    func testDarkContrastIsVisibleBelowTheAbsoluteBrightnessThreshold() throws {
        XCTAssertFalse(StartupFrameVisibility.hasVisibleContent(try image(0.075, 0.075, 0.075)))
        XCTAssertTrue(StartupFrameVisibility.hasVisibleContent(try image(0.02, 0.02, 0.02, withDarkDetail: true)))
    }
    func testColoredAndLightSplashContentIsVisible() throws {
        XCTAssertTrue(StartupFrameVisibility.hasVisibleContent(try image(1,0,0)))
        XCTAssertTrue(StartupFrameVisibility.hasVisibleContent(try image(0,1,0)))
        XCTAssertTrue(StartupFrameVisibility.hasVisibleContent(try image(0,0,1)))
        XCTAssertTrue(StartupFrameVisibility.hasVisibleContent(try image(1,1,1)))
    }
}
