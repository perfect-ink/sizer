import Cocoa
import ApplicationServices

/// Snaps a window when it is dragged to a screen edge or corner and dropped there.
///
/// Drags are recognised from the window server's list of window frames, which never
/// waits on the dragged app. Accessibility is only used after the drop.
final class DragSnapController {

    private struct DraggedWindow {
        let id: CGWindowID
        let pid: pid_t
        let startBounds: CGRect   // AX coordinates (top-left origin, y downward)
        var isMoving = false
    }

    private var monitor: Any?
    private var dragged: DraggedWindow?
    private var target: (snap: WindowSnap, screen: NSScreen)?
    private let preview = SnapPreview()

    var isActive: Bool = false {
        didSet {
            guard isActive != oldValue else { return }
            if isActive {
                monitor = NSEvent.addGlobalMonitorForEvents(
                    matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
                ) { [weak self] in self?.handle($0) }
            } else {
                if let monitor { NSEvent.removeMonitor(monitor) }
                monitor = nil
                endDrag()
            }
        }
    }

    private func handle(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            endDrag()
            if AXIsProcessTrusted() { dragged = windowUnderCursor() }
        case .leftMouseDragged:
            updateTarget()
        case .leftMouseUp:
            updateTarget()
            if let dragged, let target { drop(dragged, to: target.snap, on: target.screen) }
            endDrag()
        default:
            break
        }
    }

    private func endDrag() {
        dragged = nil
        target = nil
        preview.hide()
    }

    private func updateTarget() {
        guard let window = dragged else { return }
        let cursor = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { screenFrame($0.frame, contains: cursor) }),
              let snap = dragSnap(at: cursor, screenFrame: screen.frame),
              window.isMoving || hasMoved(window) else {
            target = nil
            preview.hide()
            return
        }
        dragged?.isMoving = true
        if let target, target.snap == snap, target.screen == screen { return }
        target = (snap, screen)
        preview.show(snapFrame(for: snap, visibleFrame: screen.visibleFrame))
    }

    private func drop(_ window: DraggedWindow, to snap: WindowSnap, on screen: NSScreen) {
        guard let bounds = currentBounds(of: window.id) else { return }
        // The app may be slow to answer, so find its window away from the main thread.
        DispatchQueue.global(qos: .userInteractive).async {
            guard let axWindow = axWindow(pid: window.pid, bounds: bounds) else { return }
            DispatchQueue.main.async { snapDraggedWindow(axWindow, to: snap, on: screen) }
        }
    }

    // MARK: Window server lookups

    private func windowUnderCursor() -> DraggedWindow? {
        guard let cursor = CGEvent(source: nil)?.location,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[CFString: Any]] else { return nil }
        // Front to back, so the first match is the window that was pressed.
        for info in list {
            guard info[kCGWindowLayer] as? Int == 0,
                  (info[kCGWindowAlpha] as? Double ?? 1) > 0,
                  let bounds = bounds(from: info), bounds.contains(cursor),
                  let id = info[kCGWindowNumber] as? CGWindowID,
                  let pid = info[kCGWindowOwnerPID] as? pid_t else { continue }
            return DraggedWindow(id: id, pid: pid, startBounds: bounds)
        }
        return nil
    }

    private func currentBounds(of id: CGWindowID) -> CGRect? {
        let list = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[CFString: Any]]
        return list?.first.flatMap(bounds(from:))
    }

    private func bounds(from info: [CFString: Any]) -> CGRect? {
        guard let dict = info[kCGWindowBounds] as? NSDictionary else { return nil }
        return CGRect(dictionaryRepresentation: dict as CFDictionary)
    }

    private func hasMoved(_ window: DraggedWindow) -> Bool {
        guard let now = currentBounds(of: window.id) else { return false }
        return isWindowMove(from: window.startBounds, to: now)
    }
}

/// The app's Accessibility window for the window-server window at `bounds`.
private func axWindow(pid: pid_t, bounds: CGRect) -> AXUIElement? {
    let axApp = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(axApp, 1)

    var ref: CFTypeRef?
    guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &ref) == .success,
          let windows = ref as? [AXUIElement] else { return nil }

    let frames = windows.map { window -> CGRect in
        var frame = CGRect.null
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &posRef) == .success,
           AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &sizeRef) == .success,
           let posRef, let sizeRef {
            var origin = CGPoint.zero
            var size = CGSize.zero
            AXValueGetValue(posRef as! AXValue, .cgPoint, &origin)
            AXValueGetValue(sizeRef as! AXValue, .cgSize, &size)
            frame = CGRect(origin: origin, size: size)
        }
        return frame
    }
    return indexOfWindow(at: bounds, in: frames).map { windows[$0] }
}

// MARK: - Preview

/// Translucent outline of where the window will land. Never takes clicks or focus.
private final class SnapPreview {

    private var isShown = false

    private lazy var panel: NSPanel = {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: true)
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        panel.alphaValue = 0
        panel.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]

        let box = NSBox()
        box.boxType = .custom
        box.titlePosition = .noTitle
        box.cornerRadius = 10
        box.borderWidth = 2
        box.borderColor = .controlAccentColor.withAlphaComponent(0.7)
        box.fillColor = .controlAccentColor.withAlphaComponent(0.2)
        panel.contentView = box
        return panel
    }()

    func show(_ frame: CGRect) {
        panel.setFrame(frame.insetBy(dx: 6, dy: 6), display: true)
        isShown = true
        panel.orderFrontRegardless()
        fade(to: 1)
    }

    func hide() {
        guard isShown else { return }
        isShown = false
        fade(to: 0) { [weak self] in
            guard let self, !self.isShown else { return }
            self.panel.orderOut(nil)
        }
    }

    private func fade(to alpha: CGFloat, then done: (() -> Void)? = nil) {
        let instant = BindingStore.shared.animationSpeed == .off
            || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = instant ? 0 : 0.15
            panel.animator().alphaValue = alpha
        }, completionHandler: done)
    }
}
