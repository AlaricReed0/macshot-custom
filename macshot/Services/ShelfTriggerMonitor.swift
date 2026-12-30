import Cocoa

enum ShelfTriggerMode: String, CaseIterable {
    case sideEdgesAndOptionTop = "sideEdgesAndOptionTop"
    case leftEdgeOnly = "leftEdgeOnly"
    case rightEdgeOnly = "rightEdgeOnly"
    case disabled = "disabled"

    static let defaultsKey = "shelfTriggerMode"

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
}

/// Monitors global mouse movement to open the screenshot shelf when hovering
/// at the middle band of the left/right screen edges (or top edge with Option held).
@MainActor
final class ShelfTriggerMonitor {
    static let shared = ShelfTriggerMonitor()

    var onTrigger: ((NSScreen) -> Void)?
    var isShelfCurrentlyOpen: (() -> Bool)?

    private var globalMonitor: Any?
    private var hoverTimer: Timer?
    private var lastTriggerTime: TimeInterval = 0
    private let hoverDelay: TimeInterval = 0.12
    private let cooldown: TimeInterval = 0.40

    private init() {}

    func start() {
        guard globalMonitor == nil else { return }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] event in
            let loc = NSEvent.mouseLocation
            let flags = event.modifierFlags
            DispatchQueue.main.async {
                self?.handleMouseMoved(at: loc, modifierFlags: flags)
            }
        }
    }

    func stop() {
        if let monitor = globalMonitor {
            NSEvent.removeMonitor(monitor)
            globalMonitor = nil
        }
        cancelPendingHover()
    }

    private func handleMouseMoved(at location: NSPoint, modifierFlags: NSEvent.ModifierFlags) {
        let mode = ShelfTriggerMode.current
        guard mode != .disabled else {
            cancelPendingHover()
            return
        }
        if isShelfCurrentlyOpen?() == true {
            cancelPendingHover()
            return
        }
        guard Date.timeIntervalSinceReferenceDate - lastTriggerTime > cooldown else {
            return
        }

        if triggerScreen(for: location, modifierFlags: modifierFlags, mode: mode) != nil {
            if hoverTimer == nil {
                hoverTimer = Timer.scheduledTimer(withTimeInterval: hoverDelay, repeats: false) { [weak self] _ in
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
        guard let screen = NSScreen.screens.first(where: { $0.frame.insetBy(dx: -4, dy: -4).contains(point) }) else {
            return nil
        }
        let f = screen.frame
        let edgeThreshold: CGFloat = 10.0

        // Option + top edge center (60% band)
        if modifierFlags.contains(.option),
           point.y >= f.maxY - edgeThreshold,
           point.x >= f.minX + f.width * 0.2,
           point.x <= f.maxX - f.width * 0.2 {
            return screen
        }

        // Middle 60% vertical band along left/right edges avoids corner hot-corners & top menu/tabs.
        let inMiddleVerticalBand = point.y >= f.minY + f.height * 0.20 && point.y <= f.minY + f.height * 0.80
        guard inMiddleVerticalBand else { return nil }

        switch mode {
        case .sideEdgesAndOptionTop:
            return (point.x <= f.minX + edgeThreshold || point.x >= f.maxX - edgeThreshold) ? screen : nil
        case .leftEdgeOnly:
            return point.x <= f.minX + edgeThreshold ? screen : nil
        case .rightEdgeOnly:
            return point.x >= f.maxX - edgeThreshold ? screen : nil
        case .disabled:
            return nil
        }
    }
}
