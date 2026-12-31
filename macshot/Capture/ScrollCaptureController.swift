import Cocoa
import ScreenCaptureKit

// MARK: - ScrollCaptureController

/// Scroll capture engine:
///
/// - **`CGWindowListCreateImage`** for on-demand frame capture — each grab is a
///   complete, compositor-finished snapshot. No stream management, no stale frames.
/// - **Bounded settling** — use matching TIFFs when possible and pass the
///   last usable frame to the matcher when the page keeps animating.
/// - **Incremental stitching** — `ScrollStitcher` appends only the new rows of
///   each frame, keeping memory bounded (no storing all raw strips).
/// - **Row matching that ignores what doesn't scroll** — `ScrollFrameMatcher`
///   aligns only the columns that move, cancels fixed backgrounds and leaves out
///   navbars (opaque or translucent) and pinned banners.
/// - **Bounded retries** — stop auto-scroll when repeated frames add nothing.
/// - **Programmatic scrolling** via `CGEventCreateScrollWheelEvent2`.
/// - **Sticky content appears once** — new rows are taken from just above a
///   pinned bottom banner, so headers stay at the top and banners at the end;
///   fixed sidebars beside the scrolling column are cropped away.
/// - **Continuous grabs while scrolling** — frames are taken every 50 ms during
///   a scroll, so a mouse wheel's large silent jumps can't outrun the overlap.
/// - **Either axis** — `ScrollCaptureStitcher` measures each frame vertically
///   and (transposed) horizontally until the first strip is appended, then
///   locks to that axis; auto-scroll follows a horizontal lock.
/// - **Max length: 30,000 pixels** along the scroll axis (configurable via
///   UserDefaults, `scrollMaxHeight`).
@MainActor
final class ScrollCaptureController {

    // MARK: - Public state

    private(set) var stripCount: Int = 0
    private(set) var stitchedPixelSize: CGSize = .zero
    private(set) var isActive: Bool = false
    private var isCancelled: Bool = false

    // MARK: - Callbacks

    var onStripAdded:  ((Int) -> Void)?
    var onSessionDone: ((NSImage?) -> Void)?
    var onAutoScrollStarted: (() -> Void)?
    var onPreviewUpdated: ((NSImage) -> Void)?

    // MARK: - Config

    var excludedWindowIDs: [CGWindowID] = []

    // MARK: - Settings

    private var autoScrollEnabled: Bool = false
    private var autoScrollSpeed: Int = 3
    private var maxScrollHeight: Int = 30000
    private var frozenDetectionEnabled: Bool = true

    // MARK: - Private

    private let captureRect: NSRect
    private let screen: NSScreen
    private let backingScale: CGFloat

    // Dedicated serial queue for capture-and-compare (off main thread)
    private let captureQueue = DispatchQueue(label: "macshot.scrollcapture", qos: .userInitiated)

    // Frame state
    private var stitcher: ScrollCaptureStitcher?

    // Match tracking
    private var matchNotFoundCount: Int = 0
    private let maxMatchNotFound: Int = 8  // stop after 8 consecutive failures
    private var didReportFirstMatch: Bool = false
    private var hasScrolledOnce: Bool = false
    private var consecutiveZeroShifts: Int = 0
    private let maxZeroShiftsBeforeStop: Int = 6

    // Scroll monitors (for manual scroll)
    private var scrollMonitorGlobal: Any?
    private var scrollMonitorLocal:  Any?

    // Auto-scroll
    private(set) var autoScrollActive: Bool = false
    private var autoScrollTask: Task<Void, Never>?
    /// The wheel the auto-scroll posts on: horizontal only when the capture was
    /// already locked horizontal (by manual scrolling) when auto-scroll began.
    private var autoScrollAxis: ScrollAxis = .vertical
    /// Synthetic wheel sign (+1 = up/left, -1 = down/right by default).
    private var autoScrollSign: Int32 = -1
    private var didAttemptSignCalibration: Bool = false
    private var awaitingDirectionGuide: Bool = false
    private var hasLastManualDirection: Bool = false
    private var lastManualAxis: ScrollAxis = .vertical
    private var lastManualSign: Int32 = -1

    private var guideScrollMonitorGlobal: Any?
    private var guideScrollMonitorLocal: Any?
    private var guideKeyMonitorGlobal: Any?
    private var guideKeyMonitorLocal: Any?
    private var guideFallbackTimer: Timer?

    // Scroll event direction, accumulated until the stitcher decides the axis
    private var scrolledX: CGFloat = 0
    private var scrolledY: CGFloat = 0

    // Manual scroll throttle
    private let manualCaptureInterval: TimeInterval = 0.05
    private var lastScrollEventTime: TimeInterval = 0
    private var burstTimer: Timer?
    /// Keep grabbing this long after the last scroll event: a mouse wheel's
    /// smooth-scroll animation keeps moving the page without further events.
    private let burstTail: TimeInterval = 0.6
    private var pendingCaptureTask: Task<Void, Never>?
    private var settlementTimer: Timer?
    private let settlementInterval: TimeInterval = 0.25

    // Guard: only one capture at a time
    private var isCapturing: Bool = false

    // Target app for scroll events
    private var targetAppPID: pid_t = 0

    // CGWindowList capture config
    private var targetWindowID: CGWindowID = kCGNullWindowID
    private var targetWindowBoundsCG: CGRect = .zero
    private var captureRectCG: CGRect = .zero  // CG coordinates (top-left origin)
    var onGuideWaitingChanged: ((Bool) -> Void)?

    // MARK: - Init

    init(captureRect: NSRect, screen: NSScreen) {
        self.captureRect = captureRect
        self.screen      = screen
        self.backingScale = screen.backingScaleFactor
    }

    // MARK: - Session

    func startSession() async {
        guard !isActive, !isCancelled else { return }

        let ud = UserDefaults.standard
        autoScrollEnabled = ud.object(forKey: "scrollAutoScrollEnabled") as? Bool ?? false
        autoScrollSpeed = ud.object(forKey: "scrollAutoScrollSpeed") as? Int ?? 3
        maxScrollHeight = ud.object(forKey: "scrollMaxHeight") as? Int ?? 30000
        frozenDetectionEnabled = ud.object(forKey: "scrollFrozenDetection") as? Bool ?? true

        // Convert AppKit coords to CG coords (top-left origin) for CGWindowListCreateImage
        let primaryScreenH = NSScreen.screens.first?.frame.height ?? screen.frame.height
        captureRectCG = CGRect(
            x: captureRect.origin.x,
            y: primaryScreenH - captureRect.maxY,
            width: captureRect.width,
            height: captureRect.height
        )

        // Find the target window under the capture region
        resolveTargetWindow()
        resolveTargetApp()

        // Capture first settled frame
        guard let firstFrame = await captureSettledFrame() else {
            if !isCancelled { stopSession() }
            return
        }
        guard !isCancelled else { return }

        isActive = true
        stitcher = ScrollCaptureStitcher(firstFrame: firstFrame, handlesPinnedContent: frozenDetectionEnabled)
        scrolledX = 0
        scrolledY = 0
        matchNotFoundCount = 0
        didReportFirstMatch = false
        hasScrolledOnce = false
        consecutiveZeroShifts = 0
        stripCount = 1

        stitchedPixelSize = CGSize(width: CGFloat(firstFrame.width), height: CGFloat(firstFrame.height))
        emitPreview()
        onStripAdded?(stripCount)

        if autoScrollEnabled {
            beginGuidedAutoScroll()
        } else {
            startManualScrollMonitors()
        }
    }

    private var didDeliver = false

    func stopSession() {
        // The HUD (and its Stop button) is on screen before `isActive` becomes
        // true — startSession first awaits a settled frame, which can take a
        // couple of seconds on a page with a blinking caret or a clock. A stop
        // in that window used to do nothing at all, and the session then
        // installed its scroll monitors anyway.
        // Delivers at most once: Stop, Return and ⌘C can all arrive for the
        // same session, and a second stop must not report an empty result.
        guard !didDeliver, isActive || !isCancelled else { return }
        didDeliver = true
        guard isActive else {
            isCancelled = true
            onSessionDone?(nil)
            return
        }
        isActive = false

        autoScrollTask?.cancel(); autoScrollTask = nil
        settlementTimer?.invalidate(); settlementTimer = nil
        burstTimer?.invalidate(); burstTimer = nil
        pendingCaptureTask?.cancel(); pendingCaptureTask = nil
        removeDirectionGuideMonitors()
        if let m = scrollMonitorGlobal { NSEvent.removeMonitor(m); scrollMonitorGlobal = nil }
        if let m = scrollMonitorLocal  { NSEvent.removeMonitor(m); scrollMonitorLocal  = nil }
        autoScrollActive = false

        // Deliver final image
        let finalImage: NSImage?
        if let cg = stitcher?.finish() {
            let ptSize = CGSize(width: CGFloat(cg.width) / backingScale,
                                height: CGFloat(cg.height) / backingScale)
            finalImage = NSImage(cgImage: cg, size: ptSize)
        } else {
            finalImage = nil
        }
        onSessionDone?(finalImage)
    }

    func cancelSession() {
        // Cancellation is also valid while the initial settled frame is being
        // captured, before `isActive` becomes true. The cancelled flag keeps
        // that asynchronous startup from installing monitors after the UI has
        // already been dismissed.
        isCancelled = true
        isActive = false

        autoScrollTask?.cancel(); autoScrollTask = nil
        settlementTimer?.invalidate(); settlementTimer = nil
        burstTimer?.invalidate(); burstTimer = nil
        pendingCaptureTask?.cancel(); pendingCaptureTask = nil
        removeDirectionGuideMonitors()
        if let m = scrollMonitorGlobal { NSEvent.removeMonitor(m); scrollMonitorGlobal = nil }
        if let m = scrollMonitorLocal  { NSEvent.removeMonitor(m); scrollMonitorLocal  = nil }
        autoScrollActive = false
    }

    private func beginGuidedAutoScroll() {
        awaitingDirectionGuide = true
        autoScrollActive = true
        onAutoScrollStarted?()
        onGuideWaitingChanged?(true)

        let cursorCG = scrollCursorPointCG()
        CGWarpMouseCursorPosition(cursorCG)
        activateTargetApp()

        removeDirectionGuideMonitors()
        awaitingDirectionGuide = true
        guideScrollMonitorGlobal = NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            self?.handleGuideScrollEvent(event)
        }
        guideScrollMonitorLocal = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            self?.handleGuideScrollEvent(event)
            return event
        }
        guideKeyMonitorGlobal = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.handleGuideKeyEvent(event)
        }
        guideKeyMonitorLocal = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if self?.handleGuideKeyEvent(event) == true { return nil }
            return event
        }
    }

    private func removeDirectionGuideMonitors() {
        awaitingDirectionGuide = false
        guideFallbackTimer?.invalidate()
        guideFallbackTimer = nil
        onGuideWaitingChanged?(false)
        if let m = guideScrollMonitorGlobal { NSEvent.removeMonitor(m); guideScrollMonitorGlobal = nil }
        if let m = guideScrollMonitorLocal  { NSEvent.removeMonitor(m); guideScrollMonitorLocal  = nil }
        if let m = guideKeyMonitorGlobal { NSEvent.removeMonitor(m); guideKeyMonitorGlobal = nil }
        if let m = guideKeyMonitorLocal  { NSEvent.removeMonitor(m); guideKeyMonitorLocal  = nil }
    }

    private func handleGuideScrollEvent(_ event: NSEvent) {
        guard isActive, awaitingDirectionGuide else { return }
        let dx = event.scrollingDeltaX
        let dy = event.scrollingDeltaY
        guard abs(dx) >= 0.8 || abs(dy) >= 0.8 else { return }
        if abs(dx) > abs(dy) {
            lockGuidedDirection(axis: .horizontal, sign: dx >= 0 ? 1 : -1)
        } else {
            lockGuidedDirection(axis: .vertical, sign: dy >= 0 ? 1 : -1)
        }
    }

    @discardableResult
    private func handleGuideKeyEvent(_ event: NSEvent) -> Bool {
        guard isActive, autoScrollActive else { return false }
        let newDir: (ScrollAxis, Int32)?
        switch event.keyCode {
        case 126: newDir = (.vertical, 1)    // Up
        case 125: newDir = (.vertical, -1)   // Down
        case 123: newDir = (.horizontal, 1)  // Left
        case 124: newDir = (.horizontal, -1) // Right
        default: newDir = nil
        }
        guard let (axis, sign) = newDir else { return false }
        if awaitingDirectionGuide {
            lockGuidedDirection(axis: axis, sign: sign)
        } else {
            autoScrollAxis = axis
            autoScrollSign = sign
            stitcher?.forceAxis(axis)
        }
        return true
    }

    private func lockGuidedDirection(axis: ScrollAxis, sign: Int32) {
        awaitingDirectionGuide = false
        guideFallbackTimer?.invalidate()
        guideFallbackTimer = nil
        onGuideWaitingChanged?(false)
        // Keep arrow-key monitors alive during auto-scroll so user can steer anytime
        if let m = guideScrollMonitorGlobal { NSEvent.removeMonitor(m); guideScrollMonitorGlobal = nil }
        if let m = guideScrollMonitorLocal  { NSEvent.removeMonitor(m); guideScrollMonitorLocal  = nil }
        autoScrollAxis = axis
        autoScrollSign = sign
        stitcher?.forceAxis(axis)
        startAutoScroll()
    }

    // MARK: - Target window/app management

    /// Finds the window ID under or overlapping the capture region.
    /// Falls back to largest overlap area when the selection extends past window edges.
    private func resolveTargetWindow() {
        let center = CGPoint(x: captureRectCG.midX, y: captureRectCG.midY)

        guard let windowList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] else { return }

        let excluded = Set(excludedWindowIDs)
        var bestOverlap: CGFloat = 0
        var bestWinID: CGWindowID = kCGNullWindowID
        var bestBounds: CGRect = .zero

        for info in windowList {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let boundsDict = info[kCGWindowBounds as String] as? [String: CGFloat],
                  let winID = info[kCGWindowNumber as String] as? Int,
                  !excluded.contains(CGWindowID(winID))
            else { continue }

            let cgRect = CGRect(
                x: boundsDict["X"] ?? 0,
                y: boundsDict["Y"] ?? 0,
                width: boundsDict["Width"] ?? 0,
                height: boundsDict["Height"] ?? 0
            )
            if cgRect.contains(center) {
                targetWindowID = CGWindowID(winID)
                targetWindowBoundsCG = cgRect
                return
            }
            let overlap = cgRect.intersection(captureRectCG)
            if !overlap.isNull {
                let area = overlap.width * overlap.height
                if area > bestOverlap {
                    bestOverlap = area
                    bestWinID = CGWindowID(winID)
                    bestBounds = cgRect
                }
            }
        }
        if bestWinID != kCGNullWindowID {
            targetWindowID = bestWinID
            targetWindowBoundsCG = bestBounds
        }
    }

    private func resolveTargetApp() {
        let center = CGPoint(x: captureRectCG.midX, y: captureRectCG.midY)

        guard let windowList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] else { return }

        let excluded = Set(excludedWindowIDs)
        var bestOverlap: CGFloat = 0
        var bestPID: pid_t = 0

        for info in windowList {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let boundsDict = info[kCGWindowBounds as String] as? [String: CGFloat],
                  let winID = info[kCGWindowNumber as String] as? Int,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  !excluded.contains(CGWindowID(winID))
            else { continue }

            let cgRect = CGRect(
                x: boundsDict["X"] ?? 0,
                y: boundsDict["Y"] ?? 0,
                width: boundsDict["Width"] ?? 0,
                height: boundsDict["Height"] ?? 0
            )
            if cgRect.contains(center) {
                targetAppPID = pid
                return
            }
            let overlap = cgRect.intersection(captureRectCG)
            if !overlap.isNull {
                let area = overlap.width * overlap.height
                if area > bestOverlap {
                    bestOverlap = area
                    bestPID = pid
                }
            }
        }
        if bestPID != 0 {
            targetAppPID = bestPID
        }
    }

    private func scrollCursorPointCG() -> CGPoint {
        if !targetWindowBoundsCG.isEmpty {
            let intersection = captureRectCG.intersection(targetWindowBoundsCG.insetBy(dx: 8, dy: 8))
            if !intersection.isNull && intersection.width > 4 && intersection.height > 4 {
                return CGPoint(x: intersection.midX, y: intersection.midY)
            }
        }
        return CGPoint(x: captureRectCG.midX, y: captureRectCG.midY)
    }

    private func activateTargetApp() {
        guard targetAppPID != 0 else { return }
        NSRunningApplication(processIdentifier: targetAppPID)?.activate(options: [])
    }

    // MARK: - Frame capture via CGWindowListCreateImage

    /// Captures the screen region using CGWindowListCreateImage.
    /// Uses the current display's overlay window ID (first in excludedWindowIDs)
    /// so multi-display setups never capture the overlay tint on the target screen.
    private func captureFrame() -> CGImage? {
        let listOption: CGWindowListOption = [.optionOnScreenBelowWindow]
        let windowID = excludedWindowIDs.first ?? kCGNullWindowID
        let imageOption: CGWindowImageOption = [.boundsIgnoreFraming]

        guard let image = CGWindowListCreateImage(
            captureRectCG, listOption, windowID, imageOption
        ) else { return nil }

        return image
    }

    /// Captures a settled frame: grabs frames until two consecutive TIFF representations
    /// match byte-for-byte. Animation may prevent an exact match, so offer the
    /// last usable frame to the matcher instead of treating movement as failure.
    private func captureSettledFrame(automatic: Bool = false) async -> CGImage? {
        await settledFrame(timeout: isActive ? 0.45 : 2.4) {
            guard !self.isCancelled, !automatic || (self.isActive && self.autoScrollActive) else { return nil }
            return self.captureFrame()
        }
    }

    func settledFrame(timeout: TimeInterval, capture: () -> CGImage?) async -> CGImage? {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var previousTIFF: Data? = nil
        var previousCG: CGImage? = nil
        var waitNs: UInt64 = 10_000_000  // 10ms

        for _ in 0..<30 {
            guard !isCancelled, !Task.isCancelled else { return nil }
            if ProcessInfo.processInfo.systemUptime >= deadline { break }
            guard let cg = capture() else {
                try? await Task.sleep(nanoseconds: 30_000_000)
                continue
            }

            let tiffData: Data? = await withCheckedContinuation { cont in
                captureQueue.async {
                    let bitmapRep = NSBitmapImageRep(cgImage: cg)
                    cont.resume(returning: bitmapRep.tiffRepresentation)
                }
            }
            guard !isCancelled, !Task.isCancelled else { return nil }
            guard let currentTIFF = tiffData else {
                try? await Task.sleep(nanoseconds: waitNs)
                waitNs = min(waitNs * 3 / 2, 80_000_000)
                continue
            }

            if let prevTIFF = previousTIFF, currentTIFF == prevTIFF {
                return cg
            }

            previousTIFF = currentTIFF
            previousCG = cg
            try? await Task.sleep(nanoseconds: waitNs)
            waitNs = min(waitNs * 3 / 2, 80_000_000)
        }

        return isCancelled || Task.isCancelled ? nil : previousCG
    }

    // MARK: - Auto-scroll

    /// Starts posting synthetic scroll-wheel events at the capture region and
    /// stitching after each burst. Warps the pointer to the region's centre and
    /// activates the target app so the events reach it. Scrolls right instead
    /// of down when the capture is already locked horizontal; otherwise down,
    /// keeping that wheel even if the frames then lock horizontal (the page
    /// evidently maps it sideways). No return value; runs until stopped, the
    /// length limit is reached or matching keeps failing.
    private func startAutoScroll() {
        pendingCaptureTask?.cancel()
        consecutiveZeroShifts = 0
        matchNotFoundCount = 0
        didAttemptSignCalibration = false
        autoScrollActive = true
        onAutoScrollStarted?()

        CGWarpMouseCursorPosition(scrollCursorPointCG())

        activateTargetApp()

        // Use pixel-based scroll steps scaled to the capture region (~15%-28% per burst)
        // so every consecutive frame keeps 70%+ overlap regardless of app line-height.
        let axisSpan = autoScrollAxis == .horizontal ? captureRect.width : captureRect.height
        let targetFraction: CGFloat
        switch autoScrollSpeed {
        case 1: targetFraction = 0.14
        case 2: targetFraction = 0.20
        case 4: targetFraction = 0.30
        default: targetFraction = 0.24
        }
        let totalPixels = max(24, min(Int32(axisSpan * targetFraction), 240))
        let burstCount = 2
        let pixelsPerTick = max(12, totalPixels / Int32(burstCount))

        autoScrollTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 280_000_000)
            guard let self = self, self.isActive, self.autoScrollActive else { return }
            await self.autoScrollLoop(pixelsPerTick: pixelsPerTick, burstCount: burstCount)
        }
    }

    /// Core auto-scroll loop: scroll → captureAndCompare → repeat, on the
    /// `autoScrollAxis` wheel. Stops the session (delivering the image) after
    /// too many failed matches, at the length limit, or when the page stops
    /// moving. No return value.
    private func autoScrollLoop(pixelsPerTick: Int32, burstCount: Int) async {
        while isActive && autoScrollActive && !Task.isCancelled {
            if isCapturing {
                try? await Task.sleep(nanoseconds: 20_000_000)
                continue
            }
            let horizontal = autoScrollAxis == .horizontal
            let signedPixels = autoScrollSign * pixelsPerTick
            for _ in 0..<burstCount {
                if let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: horizontal ? 2 : 1,
                                       wheel1: horizontal ? 0 : signedPixels,
                                       wheel2: horizontal ? signedPixels : 0, wheel3: 0) {
                    event.post(tap: .cgSessionEventTap)
                }
            }

            // Let the target window repaint before settling
            try? await Task.sleep(nanoseconds: 50_000_000)

            isCapturing = true
            let success = await captureAndCompare(automatic: true)
            isCapturing = false

            guard isActive, autoScrollActive, !Task.isCancelled else { return }
            if !success {
                matchNotFoundCount += 1
                // Closed-loop direction self-calibration: if the first 2 ticks fail to
                // append (e.g. inverted by system natural scroll or mouse driver), flip once.
                if !didAttemptSignCalibration && !hasScrolledOnce && matchNotFoundCount == 2 {
                    didAttemptSignCalibration = true
                    autoScrollSign = -autoScrollSign
                    matchNotFoundCount = 0
                    continue
                }
                if matchNotFoundCount >= maxMatchNotFound {
                    stopSession()
                    return
                }
            } else {
                matchNotFoundCount = 0
            }

            // Check max length along the scroll axis
            if let stitcher, maxScrollHeight > 0, stitcher.length >= maxScrollHeight {
                stopSession()
                return
            }

            // Small breathing room
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// Stop detection uses actual image growth, even when a blinking
    /// cursor or spinner keeps the page from becoming pixel-identical.
    private func captureAndCompare(automatic: Bool) async -> Bool {
        try? await Task.sleep(nanoseconds: 50_000_000)
        guard let currentFrame = await captureSettledFrame(automatic: automatic),
              isActive, autoScrollActive == automatic, !Task.isCancelled else { return false }
        switch process(currentFrame) {
        case .appended:
            consecutiveZeroShifts = 0
            return true
        case .noMovement:
            // A manual gesture normally ends with the same frame the burst
            // just captured. Pauses between gestures must never end a session.
            guard automatic else { return false }
            consecutiveZeroShifts += 1
            if hasScrolledOnce && consecutiveZeroShifts >= maxZeroShiftsBeforeStop {
                stopSession()
            }
            return false
        case .pending, .noMatch:
            return false
        }
    }

    // MARK: - Stitching

    /// The mouse pointer's area in a captured frame (pixels, top-left origin),
    /// generous enough for the large accessibility pointer sizes.
    private func pointerRect(in frame: CGImage) -> CGRect? {
        let mouse = NSEvent.mouseLocation
        guard captureRect.insetBy(dx: -40, dy: -40).contains(mouse) else { return nil }
        let scale = CGFloat(frame.width) / max(1, captureRect.width)
        let x = (mouse.x - captureRect.minX) * scale, y = (captureRect.maxY - mouse.y) * scale
        // The hotspot is the arrow's tip: the pointer extends down and right.
        return CGRect(x: x - 8 * scale, y: y - 8 * scale, width: 48 * scale, height: 56 * scale)
    }

    /// The axis the user's scrolling points to, for the stitcher's tie-break
    /// while the axis is undecided: the auto-scroll wheel while it runs,
    /// otherwise whichever of the accumulated manual deltas is larger. Nil
    /// before any scroll event.
    private var preferredAxis: ScrollAxis? {
        if autoScrollActive { return autoScrollAxis }
        guard scrolledX + scrolledY > 0 else { return nil }
        return scrolledX > scrolledY ? .horizontal : .vertical
    }

    /// Feeds a frame to the stitcher and reports new strips: on an append it
    /// updates `stripCount` and the stitched image/size, emits a preview and
    /// calls `onStripAdded`.
    /// - Parameter frame: a just-captured frame of the capture region.
    /// - Returns: the stitcher's outcome; `.noMatch` before the session starts.
    private func process(_ frame: CGImage) -> ScrollStitcher.Outcome {
        guard let stitcher else { return .noMatch }
        let outcome = stitcher.add(frame, pointer: pointerRect(in: frame), preferredAxis: preferredAxis)
        if outcome == .appended {
            hasScrolledOnce = true
            stripCount += 1
            didReportFirstMatch = true
            stitchedPixelSize = stitcher.pixelSize
            emitPreview()
            onStripAdded?(stripCount)
            if maxScrollHeight > 0, stitcher.length >= maxScrollHeight {
                stopSession()
            }
        }
        return outcome
    }

    private func stopAutoScroll() {
        removeDirectionGuideMonitors()
        autoScrollActive = false
        autoScrollTask?.cancel(); autoScrollTask = nil
    }

    func toggleAutoScroll() {
        if autoScrollActive {
            stopAutoScroll()
            startManualScrollMonitors()
        } else {
            if let m = scrollMonitorGlobal { NSEvent.removeMonitor(m); scrollMonitorGlobal = nil }
            if let m = scrollMonitorLocal  { NSEvent.removeMonitor(m); scrollMonitorLocal  = nil }
            settlementTimer?.invalidate(); settlementTimer = nil
            burstTimer?.invalidate(); burstTimer = nil
            beginGuidedAutoScroll()
        }
    }

    // MARK: - Manual scroll

    /// Watches scroll-wheel events in every app (and macshot itself, passing
    /// them on unchanged) to drive grabs while the user scrolls. No return value.
    private func startManualScrollMonitors() {
        scrollMonitorGlobal = NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            self?.onManualScrollEvent(event)
        }
        scrollMonitorLocal = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            self?.onManualScrollEvent(event)
            return event
        }
    }

    /// A trackpad sends a stream of scroll events, but a mouse wheel sends one
    /// per notch and then animates the page silently. Grabbing only on events
    /// let a fast wheel move the page past the overlap between grabs (#484), so
    /// keep grabbing on a timer until the page has been still for a moment.
    /// - Parameter event: the scroll event; until the stitcher decides the
    ///   axis its deltas are accumulated as the tie-break for `preferredAxis`
    ///   (Shift + wheel and sideways trackpad swipes arrive as X deltas).
    private func onManualScrollEvent(_ event: NSEvent) {
        guard isActive, !autoScrollActive else { return }
        let dx = event.scrollingDeltaX
        let dy = event.scrollingDeltaY
        if abs(dx) >= 0.4 || abs(dy) >= 0.4 {
            hasLastManualDirection = true
            if abs(dx) > abs(dy) {
                lastManualAxis = .horizontal
                lastManualSign = dx >= 0 ? 1 : -1
            } else {
                lastManualAxis = .vertical
                lastManualSign = dy >= 0 ? 1 : -1
            }
        }
        if stitcher?.axis == nil {
            scrolledX += abs(dx)
            scrolledY += abs(dy)
            if scrolledY >= 24 && scrolledY > scrolledX * 2.0 {
                stitcher?.forceAxis(.vertical)
            } else if scrolledX >= 24 && scrolledX > scrolledY * 2.0 {
                stitcher?.forceAxis(.horizontal)
            }
        }
        pendingCaptureTask?.cancel()
        lastScrollEventTime = ProcessInfo.processInfo.systemUptime
        settlementTimer?.invalidate(); settlementTimer = nil
        guard burstTimer == nil else { return }
        grabAndProcess()
        guard isActive else { return }
        burstTimer = Timer.scheduledTimer(withTimeInterval: manualCaptureInterval, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, self.isActive else { timer.invalidate(); return }
                if ProcessInfo.processInfo.systemUptime - self.lastScrollEventTime > self.burstTail {
                    timer.invalidate()
                    self.burstTimer = nil
                    // After scrolling stops, a final settled capture.
                    self.settlementTimer = Timer.scheduledTimer(withTimeInterval: self.settlementInterval,
                                                                repeats: false) { [weak self] _ in
                        MainActor.assumeIsolated {
                            guard let self else { return }
                            self.pendingCaptureTask = Task { @MainActor in await self.settledCapture() }
                        }
                    }
                    return
                }
                self.grabAndProcess()
            }
        }
    }

    /// Immediate frame grab + process during active scrolling.
    private func grabAndProcess() {
        guard isActive, !isCapturing else { return }
        isCapturing = true
        defer { isCapturing = false }
        guard let currentFrame = captureFrame() else { return }
        _ = process(currentFrame)
    }

    /// Final settled capture after manual scrolling stops.
    private func settledCapture() async {
        guard isActive, !isCapturing, !Task.isCancelled else { return }
        isCapturing = true
        defer { isCapturing = false }

        _ = await captureAndCompare(automatic: false)
    }

    // MARK: - Preview

    private func emitPreview() {
        guard let callback = onPreviewUpdated, let cg = stitcher?.preview else { return }
        let ptSize = CGSize(width: CGFloat(cg.width) / backingScale,
                            height: CGFloat(cg.height) / backingScale)
        callback(NSImage(cgImage: cg, size: ptSize))
    }
}
