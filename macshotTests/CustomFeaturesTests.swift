import XCTest
@testable import macshot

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
}
