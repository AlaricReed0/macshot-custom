import CoreGraphics
import XCTest

final class CustomFeaturesTests: XCTestCase {

    func testOCRPostprocessorStripsNewlinesAndConvertsPunctuation() {
        let input = "你好，\n世界！\nHello\nworld。"
        let out = OCRTextPostprocessor.apply(
            input,
            stripNewlines: true,
            forceASCIIPunctuation: true
        )
        XCTAssertEqual(out, "你好,世界!Hello world.")
    }

    func testPinPlacementDefaultsToCaptureLocation() {
        let key = PinPlacement.userDefaultsKey
        let prev = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.removeObject(forKey: key)
        defer {
            if let prev { UserDefaults.standard.set(prev, forKey: key) }
        }
        XCTAssertEqual(PinPlacement.current, .captureLocation)
    }

    func testShelfClearDoesNotAffectMaxCountOrArchiveSemantics() {
        let maxKey = ShelfTriggerMode.maxCountKey
        let clearedKey = ShelfTriggerMode.clearedAtKey
        let prevMax = UserDefaults.standard.object(forKey: maxKey)
        let prevCleared = UserDefaults.standard.object(forKey: clearedKey)
        defer {
            if let prevMax { UserDefaults.standard.set(prevMax, forKey: maxKey) } else { UserDefaults.standard.removeObject(forKey: maxKey) }
            if let prevCleared { UserDefaults.standard.set(prevCleared, forKey: clearedKey) } else { UserDefaults.standard.removeObject(forKey: clearedKey) }
        }

        ShelfTriggerMode.maxDisplayCount = 20
        XCTAssertEqual(ShelfTriggerMode.maxDisplayCount, 20)

        let oldEntry = HistoryEntry(
            id: "old-id", fileExtension: "png",
            timestamp: Date(timeIntervalSinceNow: -60),
            pixelWidth: 100, pixelHeight: 100
        )
        ShelfTriggerMode.clearShelf()
        XCTAssertFalse(ShelfTriggerMode.shouldShowOnShelf(oldEntry))

        let newEntry = HistoryEntry(
            id: "new-id", fileExtension: "png",
            timestamp: Date(timeIntervalSinceNow: 5),
            pixelWidth: 100, pixelHeight: 100
        )
        XCTAssertTrue(ShelfTriggerMode.shouldShowOnShelf(newEntry))
    }

    func testScrollCaptureStitcherForceAxisLocksDirection() {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil, width: 120, height: 120, bitsPerComponent: 8, bytesPerRow: 120 * 4,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let img = ctx.makeImage() else {
            XCTFail("Failed to allocate test image")
            return
        }
        let stitcher = ScrollCaptureStitcher(firstFrame: img)
        XCTAssertNil(stitcher.axis)
        stitcher.forceAxis(.vertical)
        XCTAssertEqual(stitcher.axis, .vertical)
    }

    func testIndentedQuotesFollowedByFullWidthArticleDoesNotEraseLeftSide() {
        let width = 480, height = 1200
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let cg = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return XCTFail("Failed to allocate world context")
        }
        cg.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        cg.fill(CGRect(x: 0, y: 0, width: width, height: height))

        // Top section: right-side bars with distinct widths (left side empty)
        cg.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        for i in 0..<10 {
            let w = 120 + (i * 29) % 110
            cg.fill(CGRect(x: 240, y: height - 60 - i * 50, width: w, height: 18))
        }
        // Bottom section: full-width bars starting at x=24 with distinct widths (must NOT be erased)
        for i in 0..<12 {
            let w = 260 + (i * 37) % 170
            cg.fill(CGRect(x: 24, y: height - 620 - i * 44, width: w, height: 18))
        }
        guard let world = cg.makeImage(),
              let first = world.cropping(to: CGRect(x: 0, y: 0, width: width, height: 420)) else {
            return XCTFail("Failed to crop first frame")
        }

        let stitcher = ScrollCaptureStitcher(firstFrame: first)
        stitcher.forceAxis(.vertical)
        for y in stride(from: 70, through: 770, by: 70) {
            if let f = world.cropping(to: CGRect(x: 0, y: y, width: width, height: 420)) {
                _ = stitcher.add(f, preferredAxis: .vertical)
            }
        }
        let out = stitcher.finish()
        let rep = NSBitmapImageRep(cgImage: out)
        guard let data = rep.bitmapData else { return XCTFail("No bitmap data") }
        var darkOnLeft = 0
        for row in 0..<out.height {
            for col in 24..<180 {
                let g = data[row * rep.bytesPerRow + col * 4 + 1]
                if g < 128 { darkOnLeft += 1 }
            }
        }
        XCTAssertGreaterThan(darkOnLeft, 500, "Left-aligned content must not be erased by sideFill")
    }
}
