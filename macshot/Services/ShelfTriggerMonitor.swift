import Cocoa

enum ShelfTriggerMode: String, CaseIterable {
    case sideEdgesAndOptionTop = "sideEdgesAndOptionTop"
    case topEdgeCenter = "topEdgeCenter"
    case leftEdgeOnly = "leftEdgeOnly"
    case rightEdgeOnly = "rightEdgeOnly"
    case disabled = "disabled"

    static let defaultsKey = "shelfTriggerMode"
    static let widthPercentKey = "shelfTriggerWidthPercent"
    static let delayMsKey = "shelfTriggerDelayMs"
    static let maxCountKey = "shelfMaxDisplayCount"
    static let clearedAtKey = "shelfClearedAtTimestamp"
    static let removedIDsKey = "shelfRemovedEntryIDs"

    var displayName: String {
        switch self {
        case .sideEdgesAndOptionTop: return "屏幕左/右外边缘悬停（或按住 ⌥ 贴顶）"
        case .topEdgeCenter:         return "屏幕顶部居中悬停"
        case .leftEdgeOnly:          return "仅屏幕左边缘悬停"
        case .rightEdgeOnly:         return "仅屏幕右边缘悬停"
        case .disabled:              return "仅快捷键 / 菜单呼出（关闭悬停）"
        }
    }

    static var current: ShelfTriggerMode {
        get {
            guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
                  let mode = ShelfTriggerMode(rawValue: raw) else {
                return .sideEdgesAndOptionTop
            }
            return mode
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey)
        }
    }

    /// Percentage of screen edge width/height used as the hover hot zone (10–80, default 40).
    static var widthPercent: Int {
        get {
            let stored = UserDefaults.standard.integer(forKey: widthPercentKey)
            return stored == 0 ? 40 : min(max(stored, 10), 80)
        }
        set {
            UserDefaults.standard.set(min(max(newValue, 10), 80), forKey: widthPercentKey)
        }
    }

    /// Hover dwell delay in milliseconds (default 120ms).
    static var delayMs: Int {
        get {
            if UserDefaults.standard.object(forKey: delayMsKey) == nil { return 120 }
            return min(max(UserDefaults.standard.integer(forKey: delayMsKey), 40), 500)
        }
        set {
            UserDefaults.standard.set(min(max(newValue, 40), 500), forKey: delayMsKey)
        }
    }

    /// Maximum number of cards displayed on the screenshot shelf (1–50, default 15).
    static var maxDisplayCount: Int {
        get {
            let stored = UserDefaults.standard.integer(forKey: maxCountKey)
            return stored == 0 ? 15 : min(max(stored, 1), 50)
        }
        set {
            UserDefaults.standard.set(min(max(newValue, 1), 50), forKey: maxCountKey)
        }
    }

    static var clearedAt: Date? {
        let ts = UserDefaults.standard.double(forKey: clearedAtKey)
        return ts > 0 ? Date(timeIntervalSince1970: ts) : nil
    }

    static var removedIDs: Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: removedIDsKey) ?? [])
    }

    static func clearShelf() {
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: clearedAtKey)
    }

    static func removeFromShelf(id: String) {
        var ids = removedIDs
        ids.insert(id)
        if ids.count > 500 {
            ids = Set(ids.suffix(200))
        }
        UserDefaults.standard.set(Array(ids), forKey: removedIDsKey)
    }

    static func shouldShowOnShelf(_ entry: HistoryEntry) -> Bool {
        if let cleared = clearedAt, entry.effectiveSortDate <= cleared {
            return false
        }
        return !removedIDs.contains(entry.id)
    }
}

/// Monitors global mouse movement to open the screenshot shelf when hovering
/// at outer screen edges or top center, skipping internal multi-display seams.
@MainActor
final class ShelfTriggerMonitor {
    static let shared = ShelfTriggerMonitor()

    var onTrigger: ((NSScreen) -> Void)?
    var isShelfCurrentlyOpen: (() -> Bool)?

    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var hoverTimer: Timer?
    private var lastTriggerTime: TimeInterval = 0
    private let cooldown: TimeInterval = 0.40

    private init() {}

    func start() {
        if globalMonitor == nil {
            globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] event in
                let loc = NSEvent.mouseLocation
                let flags = event.modifierFlags
                DispatchQueue.main.async {
                    self?.handleMouseMoved(at: loc, modifierFlags: flags)
                }
            }
        }
        if localMonitor == nil {
            localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { [weak self] event in
                let loc = NSEvent.mouseLocation
                let flags = event.modifierFlags
                DispatchQueue.main.async {
                    self?.handleMouseMoved(at: loc, modifierFlags: flags)
                }
                return event
            }
        }
    }

    func stop() {
        if let monitor = globalMonitor {
            NSEvent.removeMonitor(monitor)
            globalMonitor = nil
        }
        if let monitor = localMonitor {
            NSEvent.removeMonitor(monitor)
            localMonitor = nil
        }
        cancelPendingHover()
    }

    private func handleMouseMoved(at location: NSPoint, modifierFlags: NSEvent.ModifierFlags) {
        let mode = ShelfTriggerMode.current
        guard mode != .disabled, isShelfCurrentlyOpen?() != true else {
            cancelPendingHover()
            return
        }
        guard Date.timeIntervalSinceReferenceDate - lastTriggerTime > cooldown else {
            return
        }

        if triggerScreen(for: location, modifierFlags: modifierFlags, mode: mode) != nil {
            if hoverTimer == nil {
                let delay = TimeInterval(ShelfTriggerMode.delayMs) / 1000.0
                hoverTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
                    DispatchQueue.main.async {
                        self?.fireIfStillInZone()
                    }
                }
            }
        } else {
            cancelPendingHover()
        }
    }

    private func fireIfStillInZone() {
        hoverTimer = nil
        let mode = ShelfTriggerMode.current
        guard mode != .disabled, isShelfCurrentlyOpen?() != true else { return }
        let loc = NSEvent.mouseLocation
        let flags = NSEvent.modifierFlags
        guard let matchedScreen = triggerScreen(for: loc, modifierFlags: flags, mode: mode) else { return }
        lastTriggerTime = Date.timeIntervalSinceReferenceDate
        onTrigger?(matchedScreen)
    }

    private func cancelPendingHover() {
        hoverTimer?.invalidate()
        hoverTimer = nil
    }

    private func triggerScreen(
        for point: NSPoint,
        modifierFlags: NSEvent.ModifierFlags,
        mode: ShelfTriggerMode
    ) -> NSScreen? {
        let allScreens = NSScreen.screens
        guard let screen = allScreens.first(where: { $0.frame.insetBy(dx: -4, dy: -4).contains(point) }) else {
            return nil
        }
        let f = screen.frame
        let edgeThreshold: CGFloat = 14.0
        let bandFraction = CGFloat(ShelfTriggerMode.widthPercent) / 100.0
        let halfBand = bandFraction / 2.0

        // Top-edge check helper (centered band)
        let inTopCenterBand = point.y >= f.maxY - edgeThreshold
            && point.x >= f.midX - f.width * halfBand
            && point.x <= f.midX + f.width * halfBand

        if mode == .topEdgeCenter && inTopCenterBand {
            return screen
        }
        if mode == .sideEdgesAndOptionTop && modifierFlags.contains(.option) && inTopCenterBand {
            return screen
        }

        // Side-edge vertical band (centered)
        let inMiddleVerticalBand = point.y >= f.midY - f.height * halfBand
            && point.y <= f.midY + f.height * halfBand
        guard inMiddleVerticalBand else { return nil }

        // Detect internal seams between adjacent monitors so side-edge trigger
        // doesn't fight cursor crossing between main and extended displays.
        let hasAdjacentLeft = allScreens.contains { other in
            other !== screen && abs(other.frame.maxX - f.minX) <= 8
                && other.frame.maxY > f.minY && other.frame.minY < f.maxY
        }
        let hasAdjacentRight = allScreens.contains { other in
            other !== screen && abs(other.frame.minX - f.maxX) <= 8
                && other.frame.maxY > f.minY && other.frame.minY < f.maxY
        }

        let nearLeftOuter = !hasAdjacentLeft && point.x <= f.minX + edgeThreshold
        let nearRightOuter = !hasAdjacentRight && point.x >= f.maxX - edgeThreshold

        switch mode {
        case .sideEdgesAndOptionTop:
            return (nearLeftOuter || nearRightOuter) ? screen : nil
        case .leftEdgeOnly:
            return point.x <= f.minX + edgeThreshold ? screen : nil
        case .rightEdgeOnly:
            return point.x >= f.maxX - edgeThreshold ? screen : nil
        case .topEdgeCenter, .disabled:
            return nil
        }
    }
}
