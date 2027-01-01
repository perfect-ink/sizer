import Cocoa
import Carbon.HIToolbox
import ApplicationServices
import ServiceManagement

// MARK: - Types

// MARK: - Coordinate helpers

private func primaryScreenHeight() -> CGFloat {
    NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height
        ?? NSScreen.main?.frame.height
        ?? 900
}

// MARK: - Front-window resolution

private func frontWindow(for axApp: AXUIElement) -> AXUIElement? {
    var ref: CFTypeRef?

    if AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &ref) == .success,
       let ref {
        let win = ref as! AXUIElement
        var subroleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(win, kAXSubroleAttribute as CFString, &subroleRef) == .success,
           (subroleRef as? String) == "AXSheet" {
            var mainRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(axApp, kAXMainWindowAttribute as CFString, &mainRef) == .success,
               let mainRef { return (mainRef as! AXUIElement) }
        }
        return win
    }

    if AXUIElementCopyAttributeValue(axApp, kAXMainWindowAttribute as CFString, &ref) == .success,
       let ref { return (ref as! AXUIElement) }

    return nil
}

// MARK: - Animation

private var pendingAnimations: [DispatchWorkItem] = []

private func setFrame(_ axWindow: AXUIElement, position: CGPoint, size: CGSize,
                      resizeFirst: Bool) {
    var pos = position
    var sz = size
    let setPosition = {
        if let value = AXValueCreate(.cgPoint, &pos) {
            AXUIElementSetAttributeValue(axWindow, kAXPositionAttribute as CFString, value)
        }
    }
    let setSize = {
        if let value = AXValueCreate(.cgSize, &sz) {
            AXUIElementSetAttributeValue(axWindow, kAXSizeAttribute as CFString, value)
        }
    }

    if resizeFirst {
        setSize()
        setPosition()
    } else {
        setPosition()
        setSize()
    }
}

private func settle(_ axWindow: AXUIElement, snap: WindowSnap, endSize: CGSize,
                    visibleFrame v: CGRect, primaryH: CGFloat) {
    settleSnapFrame(
        snap: snap, endSize: endSize, visibleFrame: v, primaryH: primaryH,
        readSize: {
            var ref: CFTypeRef?
            var size = endSize
            if AXUIElementCopyAttributeValue(axWindow, kAXSizeAttribute as CFString, &ref) == .success,
               let ref { AXValueGetValue(ref as! AXValue, .cgSize, &size) }
            return size
        },
        readPosition: {
            var ref: CFTypeRef?
            var pos = CGPoint.zero
            if AXUIElementCopyAttributeValue(axWindow, kAXPositionAttribute as CFString, &ref) == .success,
               let ref { AXValueGetValue(ref as! AXValue, .cgPoint, &pos) }
            return pos
        },
        setSize: { size in
            var sz = size
            if let value = AXValueCreate(.cgSize, &sz) {
                AXUIElementSetAttributeValue(axWindow, kAXSizeAttribute as CFString, value)
            }
        },
        setPosition: { position in
            var pos = position
            if let value = AXValueCreate(.cgPoint, &pos) {
                AXUIElementSetAttributeValue(axWindow, kAXPositionAttribute as CFString, value)
            }
        })
}

/// Animate size and position simultaneously to the snap target.
/// On the final frame, corrects position if the window clamped to a minimum size.
private func animateSnap(_ axWindow: AXUIElement,
                          startSize: CGSize, endSize: CGSize,
                          snap: WindowSnap, visibleFrame v: CGRect, primaryH: CGFloat,
                          currentPos: CGPoint) {
    let duration = BindingStore.shared.animationSpeed.duration
    let targetPos = axOrigin(snap: snap, size: endSize, visibleFrame: v, primaryH: primaryH)
    let repositionFirst = shouldRepositionBeforeResizing(
        from: CGRect(origin: currentPos, size: startSize),
        to: CGRect(origin: targetPos, size: endSize)
    )
    let resizeFirst = !repositionFirst

    if duration == 0 {
        setFrame(axWindow, position: targetPos, size: endSize, resizeFirst: resizeFirst)
        settle(axWindow, snap: snap, endSize: endSize, visibleFrame: v, primaryH: primaryH)
        return
    }

    pendingAnimations += scheduleAnimation(duration: duration, steps: 12, easedDeadlines: true) { t in
        let sz = CGSize(width:  startSize.width  + (endSize.width  - startSize.width)  * t,
                        height: startSize.height + (endSize.height - startSize.height) * t)
        let pos = CGPoint(x: currentPos.x + (targetPos.x - currentPos.x) * t,
                          y: currentPos.y + (targetPos.y - currentPos.y) * t)
        setFrame(axWindow, position: pos, size: sz, resizeFirst: resizeFirst)
        // The window may have clamped its height on the way (see settleSnapFrame).
        // Fix it on the final frame so a quick follow-up snap can't cancel the fix.
        if t == 1 {
            settle(axWindow, snap: snap, endSize: endSize, visibleFrame: v, primaryH: primaryH)
        }
    }

    // Check again once the app has caught up, for apps that apply sizes late.
    let correction = DispatchWorkItem {
        settle(axWindow, snap: snap, endSize: endSize, visibleFrame: v, primaryH: primaryH)
    }
    pendingAnimations.append(correction)
    DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.1, execute: correction)
}

// MARK: - Window snapping

func snapFrontWindow(to snap: WindowSnap) {
    guard let frontApp = NSWorkspace.shared.frontmostApplication else { return }

    let axApp = AXUIElementCreateApplication(frontApp.processIdentifier)
    guard let axWindow = frontWindow(for: axApp) else { return }

    pendingAnimations.forEach { $0.cancel() }
    pendingAnimations.removeAll()
    snapWindow(axWindow, to: snap)
}

/// Snap a window that was dropped on an edge of `screen`.
func snapDraggedWindow(_ axWindow: AXUIElement, to snap: WindowSnap, on screen: NSScreen) {
    pendingAnimations.forEach { $0.cancel() }
    pendingAnimations.removeAll()
    snapWindow(axWindow, to: snap, on: screen)
}

/// Snaps on `targetScreen`, or on the screen the window is on if that is nil.
private func snapWindow(_ axWindow: AXUIElement, to snap: WindowSnap, on targetScreen: NSScreen? = nil) {
    var axPosRef: CFTypeRef?
    AXUIElementCopyAttributeValue(axWindow, kAXPositionAttribute as CFString, &axPosRef)
    var currentPos = CGPoint.zero
    if let ref = axPosRef { AXValueGetValue(ref as! AXValue, .cgPoint, &currentPos) }

    let screen = targetScreen ?? NSScreen.screens.first(where: {
        currentPos.x >= $0.frame.minX && currentPos.x < $0.frame.maxX
    }) ?? NSScreen.main ?? NSScreen.screens[0]

    let v  = screen.visibleFrame
    let ph = primaryScreenHeight()

    // Read current size as the starting point for the resize animation.
    var currentSizeRef: CFTypeRef?
    AXUIElementCopyAttributeValue(axWindow, kAXSizeAttribute as CFString, &currentSizeRef)
    var currentSize = desiredSize(for: snap, visibleFrame: v)
    if let ref = currentSizeRef { AXValueGetValue(ref as! AXValue, .cgSize, &currentSize) }

    let effectiveEndSize = snapEndSize(snap: snap, currentSize: currentSize, visibleFrame: v)

    animateSnap(axWindow, startSize: currentSize, endSize: effectiveEndSize,
                snap: snap, visibleFrame: v, primaryH: ph, currentPos: currentPos)
}

// MARK: - Move window to adjacent display

func moveToAdjacentDisplay(goRight: Bool) {
    guard let frontApp = NSWorkspace.shared.frontmostApplication else { return }
    let axApp = AXUIElementCreateApplication(frontApp.processIdentifier)
    guard let axWindow = frontWindow(for: axApp) else { return }

    var axPosRef: CFTypeRef?
    AXUIElementCopyAttributeValue(axWindow, kAXPositionAttribute as CFString, &axPosRef)
    var currentPos = CGPoint.zero
    if let ref = axPosRef { AXValueGetValue(ref as! AXValue, .cgPoint, &currentPos) }

    var currentSizeRef: CFTypeRef?
    AXUIElementCopyAttributeValue(axWindow, kAXSizeAttribute as CFString, &currentSizeRef)
    var currentSize = CGSize(width: 800, height: 600)
    if let ref = currentSizeRef { AXValueGetValue(ref as! AXValue, .cgSize, &currentSize) }

    let screens = NSScreen.screens.sorted { $0.frame.minX < $1.frame.minX }
    guard screens.count > 1 else { return }

    let currentScreen = screens.first(where: {
        currentPos.x >= $0.frame.minX && currentPos.x < $0.frame.maxX
    }) ?? screens[0]

    guard let currentIndex = screens.firstIndex(of: currentScreen) else { return }
    let targetIndex = goRight
        ? (currentIndex + 1) % screens.count
        : (currentIndex - 1 + screens.count) % screens.count
    let targetScreen = screens[targetIndex]

    let ph  = primaryScreenHeight()
    let cv  = currentScreen.visibleFrame
    let tv  = targetScreen.visibleFrame

    let isMaximized = abs(currentSize.width  - cv.width)  <= 2 &&
                      abs(currentSize.height - cv.height) <= 2

    let targetSize: CGSize
    let tvTopAX = ph - tv.maxY
    let newX: CGFloat
    let newY: CGFloat

    if isMaximized {
        targetSize = CGSize(width: tv.width, height: tv.height)
        newX = tv.minX
        newY = tvTopAX
    } else {
        targetSize = currentSize
        // Relative position of window top-left within current visible frame (AX y-down coords)
        let cvTopAX = ph - cv.maxY
        let relX = (currentPos.x - cv.minX) / cv.width
        let relY = (currentPos.y - cvTopAX) / cv.height
        var px = tv.minX + relX * tv.width
        var py = tvTopAX + relY * tv.height
        px = max(tv.minX, min(px, tv.maxX - targetSize.width))
        py = max(tvTopAX, min(py, (ph - tv.minY) - targetSize.height))
        newX = px
        newY = py
    }

    var newPos = CGPoint(x: newX, y: newY)
    if let pv = AXValueCreate(.cgPoint, &newPos) {
        AXUIElementSetAttributeValue(axWindow, kAXPositionAttribute as CFString, pv)
    }
    var newSize = targetSize
    if let sv = AXValueCreate(.cgSize, &newSize) {
        AXUIElementSetAttributeValue(axWindow, kAXSizeAttribute as CFString, sv)
    }
}

// MARK: - Auto-arrange all app windows

private func frontAppWindows(includeMinimized: Bool = false) -> (windows: [AXUIElement], v: CGRect, ph: CGFloat)? {
    guard let frontApp = NSWorkspace.shared.frontmostApplication else { return nil }
    let axApp = AXUIElementCreateApplication(frontApp.processIdentifier)

    var windowsRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef) == .success,
          let rawWindows = windowsRef as? [AXUIElement] else { return nil }

    let windows = rawWindows.filter { win -> Bool in
        var subroleRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(win, kAXSubroleAttribute as CFString, &subroleRef) == .success,
              (subroleRef as? String) == "AXStandardWindow" else { return false }
        var minRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(win, kAXMinimizedAttribute as CFString, &minRef) == .success,
           (minRef as? Bool) == true && !includeMinimized { return false }
        return true
    }
    guard !windows.isEmpty else { return nil }

    let fw = frontWindow(for: axApp)
    var axPosRef: CFTypeRef?
    if let fw { AXUIElementCopyAttributeValue(fw, kAXPositionAttribute as CFString, &axPosRef) }
    var frontPos = CGPoint.zero
    if let r = axPosRef { AXValueGetValue(r as! AXValue, .cgPoint, &frontPos) }

    let screen = NSScreen.screens.first(where: {
        frontPos.x >= $0.frame.minX && frontPos.x < $0.frame.maxX
    }) ?? NSScreen.main ?? NSScreen.screens[0]

    return (windows, screen.visibleFrame, primaryScreenHeight())
}

private func animateArrange(_ windows: [AXUIElement], endSizes: [CGSize], endPositions: [CGPoint]) {
    pendingAnimations.forEach { $0.cancel() }
    pendingAnimations.removeAll()

    let duration = windows.count > 4 ? 0.0 : BindingStore.shared.animationSpeed.duration

    if duration == 0 {
        for (i, win) in windows.enumerated() {
            var pos = endPositions[i]
            if let pv = AXValueCreate(.cgPoint, &pos) {
                AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, pv)
            }
            var sz = endSizes[i]
            if let sv = AXValueCreate(.cgSize, &sz) {
                AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, sv)
            }
        }
        return
    }

    let startSizes: [CGSize] = windows.enumerated().map { i, win in
        var ref: CFTypeRef?
        AXUIElementCopyAttributeValue(win, kAXSizeAttribute as CFString, &ref)
        var sz = endSizes[i]
        if let r = ref { AXValueGetValue(r as! AXValue, .cgSize, &sz) }
        return sz
    }
    let startPositions: [CGPoint] = windows.enumerated().map { i, win in
        var ref: CFTypeRef?
        AXUIElementCopyAttributeValue(win, kAXPositionAttribute as CFString, &ref)
        var pos = endPositions[i]
        if let r = ref { AXValueGetValue(r as! AXValue, .cgPoint, &pos) }
        return pos
    }

    pendingAnimations += scheduleAnimation(duration: duration, steps: 8) { progress in
        for (i, win) in windows.enumerated() {
            let sp = startPositions[i], ep = endPositions[i]
            let ss = startSizes[i],     es = endSizes[i]
            let pos = CGPoint(x: sp.x + (ep.x - sp.x) * progress,
                              y: sp.y + (ep.y - sp.y) * progress)
            let sz = CGSize(width:  ss.width  + (es.width  - ss.width)  * progress,
                            height: ss.height + (es.height - ss.height) * progress)
            setFrame(win, position: pos, size: sz, resizeFirst: false)
        }
    }
}

func maximizeFrontAppWindows() {
    guard let (windows, _, _) = frontAppWindows(includeMinimized: true) else { return }
    // Cancel once so every window's snap animation can run together.
    pendingAnimations.forEach { $0.cancel() }
    pendingAnimations.removeAll()
    for window in windows {
        snapWindow(window, to: .maximize)
    }
}

func arrangeFrontAppWindows() {
    guard let (windows, v, ph) = frontAppWindows() else { return }
    let n  = windows.count
    let cw = v.width / CGFloat(n)
    let endSizes     = (0..<n).map { _ in CGSize(width: cw, height: v.height) }
    let endPositions = (0..<n).map { i in CGPoint(x: v.minX + CGFloat(i) * cw, y: ph - v.maxY) }
    hideFinderSidebarsIfNeeded(windowCount: n)
    animateArrange(windows, endSizes: endSizes, endPositions: endPositions)
}

func arrangeFrontAppWindowsGrid() {
    guard let (windows, v, ph) = frontAppWindows() else { return }
    let n = windows.count

    let endSizes:     [CGSize]
    let endPositions: [CGPoint]

    if n == 1 {
        endSizes     = [CGSize(width: v.width, height: v.height)]
        endPositions = [CGPoint(x: v.minX, y: ph - v.maxY)]
    } else {
        let topCount = n / 2
        let botCount = (n + 1) / 2
        let rowH     = v.height / 2

        var sizes:     [CGSize]  = []
        var positions: [CGPoint] = []

        if topCount > 0 {
            let cw = v.width / CGFloat(topCount)
            for i in 0..<topCount {
                sizes.append(CGSize(width: cw, height: rowH))
                positions.append(CGPoint(x: v.minX + CGFloat(i) * cw, y: ph - v.maxY))
            }
        }

        let cw = v.width / CGFloat(botCount)
        for i in 0..<botCount {
            sizes.append(CGSize(width: cw, height: rowH))
            positions.append(CGPoint(x: v.minX + CGFloat(i) * cw, y: ph - (v.minY + rowH)))
        }

        endSizes     = sizes
        endPositions = positions
    }

    hideFinderSidebarsIfNeeded(windowCount: n)
    animateArrange(windows, endSizes: endSizes, endPositions: endPositions)
}

private func hideFinderSidebarsIfNeeded(windowCount: Int) {
    #if APPSTORE
    return  // Sandboxed: scripting Finder needs an Apple Events exception App Review rejects.
    #else
    guard BindingStore.shared.finderSidebarHideEnabled else { return }
    let threshold = BindingStore.shared.finderSidebarHideThreshold
    guard threshold > 0,
          windowCount >= threshold,
          NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.finder" else { return }
    let task = Process()
    task.launchPath = "/usr/bin/osascript"
    task.arguments = ["-e", "tell application \"Finder\" to set sidebar width of every window to 0"]
    try? task.run()
    #endif
}

// MARK: - Carbon hotkey callback (C-compatible global function)
func hotkeyCallback(
    _ callRef: EventHandlerCallRef?,
    _ event: EventRef?,
    _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    var hkID = EventHotKeyID()
    GetEventParameter(
        event!,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &hkID
    )

    if hkID.id == 12 {
        DispatchQueue.main.async { AppDelegate.shared?.pulseIcon() }
        if AXIsProcessTrusted() { arrangeFrontAppWindows() }
        else { AppDelegate.shared?.checkAccessibility() }
        return noErr
    }

    if hkID.id == 13 {
        DispatchQueue.main.async { AppDelegate.shared?.pulseIcon() }
        if AXIsProcessTrusted() { arrangeFrontAppWindowsGrid() }
        else { AppDelegate.shared?.checkAccessibility() }
        return noErr
    }

    if hkID.id == 14 {
        DispatchQueue.main.async { AppDelegate.shared?.pulseIcon() }
        if AXIsProcessTrusted() { moveToAdjacentDisplay(goRight: true) }
        else { AppDelegate.shared?.checkAccessibility() }
        return noErr
    }

    if hkID.id == 15 {
        DispatchQueue.main.async { AppDelegate.shared?.pulseIcon() }
        if AXIsProcessTrusted() { moveToAdjacentDisplay(goRight: false) }
        else { AppDelegate.shared?.checkAccessibility() }
        return noErr
    }

    if hkID.id == 16 {
        DispatchQueue.main.async { AppDelegate.shared?.pulseIcon() }
        if AXIsProcessTrusted() { maximizeFrontAppWindows() }
        else { AppDelegate.shared?.checkAccessibility() }
        return noErr
    }

    let snap: WindowSnap? = {
        switch hkID.id {
        case 1:  return .left
        case 2:  return .right
        case 3:  return .top
        case 4:  return .bottom
        case 5:  return .topLeft
        case 6:  return .topRight
        case 7:  return .bottomRight
        case 8:  return .bottomLeft
        case 9:  return .maximize
        case 10: return .center
        case 11: return .center50
        default: return nil
        }
    }()

    if let snap {
        DispatchQueue.main.async { AppDelegate.shared?.pulseIcon() }
        if AXIsProcessTrusted() {
            snapFrontWindow(to: snap)
        } else {
            AppDelegate.shared?.checkAccessibility()
        }
    }
    return noErr
}

// MARK: - Four-char code helper

private func fcc(_ s: String) -> FourCharCode {
    s.utf8.prefix(4).reduce(0) { ($0 << 8) | FourCharCode($1) }
}

// MARK: - App delegate

class AppDelegate: NSObject, NSApplicationDelegate {

    static weak var shared: AppDelegate?

    var statusItem: NSStatusItem!
    var hotKeyRefs: [EventHotKeyRef] = []
    var eventHandlerRef: EventHandlerRef?
    private var settingsController: SettingsWindowController?
    private let dragSnap = DragSnapController()

    private(set) var isEnabled: Bool = UserDefaults.standard.object(forKey: "sizerEnabled") as? Bool ?? true
    private weak var toggleMenuItem: NSMenuItem?
    private weak var dragSnapMenuItem: NSMenuItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppDelegate.shared = self
        NSApp.setActivationPolicy(.accessory)
        buildMenu()
        checkAccessibility()
        registerHotkeys()
        updateDragSnap()
        restoreLaunchAtLogin()
        syncLaunchAtLoginState()
    }

    // MARK: Menu

    private func buildMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let btn = statusItem.button {
            btn.image = makeSizerIcon()
            applyIconState()
        }

        let menu = NSMenu()

        let titleItem = NSMenuItem(title: "Sizer", action: nil, keyEquivalent: "")
        titleItem.isEnabled = false
        menu.addItem(titleItem)

        menu.addItem(.separator())
        let toggle = NSMenuItem(title: "Enabled",
                                action: #selector(toggleEnabled(_:)),
                                keyEquivalent: "")
        toggle.state = isEnabled ? .on : .off
        toggleMenuItem = toggle
        menu.addItem(toggle)

        let dragItem = NSMenuItem(title: "Snap While Dragging",
                                  action: #selector(toggleDragSnap(_:)),
                                  keyEquivalent: "")
        dragItem.state = BindingStore.shared.dragSnapEnabled ? .on : .off
        dragSnapMenuItem = dragItem
        menu.addItem(dragItem)

        for group in [[1,2,3,4], [5,6,7,8], [9,16,10,11], [12,13], [14,15]] {
            menu.addItem(.separator())
            for id in group {
                guard let def = BindingStore.shared.definitions.first(where: { $0.id == UInt32(id) }) else { continue }
                let kc   = BindingStore.shared.keyCode(for: def.id)
                let mods = BindingStore.shared.modifiers(for: def.id)
                let item = NSMenuItem(title: def.label,
                                      action: #selector(menuSnapAction(_:)),
                                      keyEquivalent: carbonKeyToMenuEquivalent(kc))
                item.keyEquivalentModifierMask = carbonModToMenuMask(mods)
                item.tag = Int(def.id)
                menu.addItem(item)
            }
        }

        menu.addItem(.separator())
        let settingsItem = NSMenuItem(title: "Settings…",
                                      action: #selector(openSettings(_:)),
                                      keyEquivalent: ",")
        settingsItem.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
        menu.addItem(settingsItem)
        menu.addItem(NSMenuItem(title: "Quit Sizer",
                                action: #selector(NSApplication.terminate(_:)),
                                keyEquivalent: "q"))

        statusItem.menu = menu
    }

    @objc func menuSnapAction(_ sender: NSMenuItem) {
        guard let def = BindingStore.shared.definitions.first(where: { $0.id == UInt32(sender.tag) }) else { return }
        if let snap = def.snap {
            snapFrontWindow(to: snap)
        } else if def.id == 16 {
            maximizeFrontAppWindows()
        } else if def.id == 12 {
            arrangeFrontAppWindows()
        } else if def.id == 13 {
            arrangeFrontAppWindowsGrid()
        } else if def.id == 14 {
            moveToAdjacentDisplay(goRight: true)
        } else if def.id == 15 {
            moveToAdjacentDisplay(goRight: false)
        }
    }

    // MARK: Launch at Login

    /// True when the app is currently enrolled as a login item, or waiting for the
    /// user to approve it in System Settings.
    var loginItemEnabled: Bool {
        if #available(macOS 13.0, *) {
            switch SMAppService.mainApp.status {
            case .enabled, .requiresApproval: return true
            default:                          return false
            }
        }
        return false
    }

    /// Reinstalling or rebuilding the app changes its code signature, which makes
    /// macOS drop the login item. If the user wanted it on, quietly register again
    /// instead of letting the sync below record it as turned off.
    func restoreLaunchAtLogin() {
        guard #available(macOS 13.0, *), BindingStore.shared.launchAtLogin else { return }
        guard SMAppService.mainApp.status == .notRegistered || SMAppService.mainApp.status == .notFound else { return }
        do { try SMAppService.mainApp.register() }
        catch { NSLog("Sizer: launch-at-login re-register failed: \(error)") }
    }

    /// Reconcile the stored preference with the real login-item status. Called on
    /// launch and whenever Settings regains focus so an external change (e.g. the
    /// user toggling Sizer in System Settings → Login Items) wins — we never
    /// silently re-register behind their back.
    func syncLaunchAtLoginState() {
        guard #available(macOS 13.0, *) else { return }
        let enabled = loginItemEnabled
        if BindingStore.shared.launchAtLogin != enabled {
            BindingStore.shared.launchAtLogin = enabled
        }
    }

    /// Explicit user action from Settings: register or unregister as needed and
    /// persist whatever state actually resulted.
    func setLaunchAtLogin(_ enabled: Bool) {
        guard #available(macOS 13.0, *) else {
            BindingStore.shared.launchAtLogin = enabled
            return
        }
        do {
            let status = SMAppService.mainApp.status
            if enabled {
                if status == .notRegistered { try SMAppService.mainApp.register() }
            } else {
                if status != .notRegistered { try SMAppService.mainApp.unregister() }
            }
            BindingStore.shared.launchAtLogin = enabled
        } catch {
            NSLog("Sizer: launch-at-login \(enabled ? "register" : "unregister") failed: \(error)")
            BindingStore.shared.launchAtLogin = loginItemEnabled
        }
        if enabled && SMAppService.mainApp.status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
        }
    }

    // MARK: Toggle

    @objc func toggleEnabled(_ sender: Any?) {
        isEnabled.toggle()
        UserDefaults.standard.set(isEnabled, forKey: "sizerEnabled")
        toggleMenuItem?.state = isEnabled ? .on : .off
        applyIconState()
        isEnabled ? reloadHotkeys() : suspendHotkeys()
        updateDragSnap()
    }

    @objc private func toggleDragSnap(_ sender: Any?) {
        setDragSnap(!BindingStore.shared.dragSnapEnabled)
    }

    /// Saves the drag setting and shows it in both the menu and the Settings window.
    func setDragSnap(_ enabled: Bool) {
        BindingStore.shared.dragSnapEnabled = enabled
        dragSnapMenuItem?.state = enabled ? .on : .off
        settingsController?.refreshDragSnap()
        updateDragSnap()
        // Wait for the menu to close or the checkbox to redraw before showing an alert.
        if enabled { DispatchQueue.main.async { [weak self] in self?.offerToTurnOffMacTiling() } }
    }

    /// Asks once about macOS's own drag tiling, which would react to the same drags.
    /// The App Store build is sandboxed and can't read or change that setting, so it
    /// offers to open System Settings instead.
    private func offerToTurnOffMacTiling() {
        guard #available(macOS 15.0, *) else { return }
        let askedKey = "askedAboutMacTiling"
        guard !UserDefaults.standard.bool(forKey: askedKey) else { return }

        #if !APPSTORE
        guard let tiling = UserDefaults(suiteName: MacTiling.settingsDomain),
              MacTiling.isOn(in: tiling) else { return }
        #endif
        UserDefaults.standard.set(true, forKey: askedKey)

        let alert = NSAlert()
        #if APPSTORE
        alert.messageText = "Turn off macOS’s window tiling?"
        alert.informativeText = "macOS can also tile windows you drag to a screen edge, so both could react to the same drag. In Desktop & Dock → Windows, turn off dragging windows to screen edges and to the menu bar."
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Not Now")
        #else
        alert.messageText = "Turn off macOS’s window tiling too?"
        alert.informativeText = "macOS also tiles windows you drag to a screen edge, so both could react to the same drag. You can turn it back on in System Settings → Desktop & Dock → Windows."
        alert.addButton(withTitle: "Turn Off")
        alert.addButton(withTitle: "Keep On")
        #endif
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        #if APPSTORE
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Desktop-Settings.extension")!)
        #else
        MacTiling.turnOff(in: tiling)
        #endif
    }

    /// Watches window drags only while Sizer and the drag setting are both on.
    private func updateDragSnap() {
        dragSnap.isActive = isEnabled && BindingStore.shared.dragSnapEnabled
    }

    private func applyIconState() {
        statusItem.button?.alphaValue = isEnabled ? 1.0 : 0.5
    }

    func pulseIcon() {
        statusItem.button?.alphaValue = 0.25
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            self?.applyIconState()
        }
    }

    // MARK: Settings

    @objc func openSettings(_ sender: Any?) {
        if settingsController == nil {
            let ctrl = SettingsWindowController()
            ctrl.onHotkeysChanged = { [weak self] in self?.reloadHotkeys() }
            ctrl.onStartRecording = { [weak self] in self?.suspendHotkeys() }
            ctrl.onStopRecording  = { [weak self] in self?.reloadHotkeys() }
            settingsController = ctrl
        }
        settingsController?.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: Accessibility

    private var lastAccessibilityPrompt: Date?

    func checkAccessibility() {
        let defaults = UserDefaults.standard
        let signature = codeRequirement()
        if AXIsProcessTrusted() {
            defaults.set(signature, forKey: Self.accessibilitySignatureKey)
            return
        }
        // Don't ask again on every hotkey press.
        if let last = lastAccessibilityPrompt, Date().timeIntervalSince(last) < 60 { return }
        lastAccessibilityPrompt = Date()

        // macOS ties access to the app's signature. An entry left by a differently signed
        // build shows as on but is never trusted, so drop it once and let macOS add this one.
        // tccutil can't run inside the sandbox; App Store builds have one stable signature anyway.
        #if !APPSTORE
        if signature != defaults.string(forKey: Self.accessibilitySignatureKey) {
            defaults.set(signature, forKey: Self.accessibilitySignatureKey)
            let reset = Process()
            reset.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
            reset.arguments = ["reset", "Accessibility", Bundle.main.bundleIdentifier ?? "org.perfectink.sizer"]
            if (try? reset.run()) != nil { reset.waitUntilExit() }
        }
        #endif

        // macOS's own prompt explains the permission, adds Sizer to the list and links to
        // System Settings, so Sizer shows no alert of its own.
        let opts = [kAXTrustedCheckOptionPrompt.takeRetainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
    }

    private static let accessibilitySignatureKey = "accessibilitySignature"

    /// The signing requirement macOS matches permissions against. It stays the same between
    /// builds signed with one certificate, and changes with every ad hoc build.
    private func codeRequirement() -> String? {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var requirement: SecRequirement?
        var text: CFString?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopyDesignatedRequirement(staticCode, [], &requirement) == errSecSuccess, let requirement,
              SecRequirementCopyString(requirement, [], &text) == errSecSuccess else { return nil }
        return text as String?
    }

    func openAccessibilitySettings() {
        NSWorkspace.shared.open(
            URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        )
    }

    // MARK: Hotkeys

    private func registerHotkeys() {
        var spec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind:  UInt32(kEventHotKeyPressed)
        )
        InstallEventHandler(GetApplicationEventTarget(), hotkeyCallback, 1, &spec, nil, &eventHandlerRef)
        reloadHotkeys()
    }

    func reloadHotkeys() {
        suspendHotkeys()
        guard isEnabled else { return }
        for def in BindingStore.shared.definitions {
            let hkID = EventHotKeyID(signature: fcc("SIZE"), id: def.id)
            var ref: EventHotKeyRef?
            RegisterEventHotKey(
                BindingStore.shared.keyCode(for: def.id),
                BindingStore.shared.modifiers(for: def.id),
                hkID, GetApplicationEventTarget(), 0, &ref
            )
            if let ref { hotKeyRefs.append(ref) }
        }
    }

    func suspendHotkeys() {
        hotKeyRefs.forEach { UnregisterEventHotKey($0) }
        hotKeyRefs.removeAll()
    }

    private func carbonKeyToMenuEquivalent(_ keyCode: UInt32) -> String {
        switch keyCode {
        case 123: return "\u{F702}"  // left arrow
        case 124: return "\u{F703}"  // right arrow
        case 125: return "\u{F701}"  // down arrow
        case 126: return "\u{F700}"  // up arrow
        default:  return (keyNames[keyCode] ?? "").lowercased()
        }
    }

    private func carbonModToMenuMask(_ mods: UInt32) -> NSEvent.ModifierFlags {
        var mask: NSEvent.ModifierFlags = []
        if mods & UInt32(controlKey) != 0 { mask.insert(.control) }
        if mods & UInt32(optionKey)  != 0 { mask.insert(.option) }
        if mods & UInt32(shiftKey)   != 0 { mask.insert(.shift) }
        if mods & UInt32(cmdKey)     != 0 { mask.insert(.command) }
        return mask
    }

    func applicationWillTerminate(_ notification: Notification) {
        suspendHotkeys()
        if let handler = eventHandlerRef { RemoveEventHandler(handler) }
    }
}

// MARK: - Status bar icon

/// Draws an "S" with four outward-pointing arrowheads as a template image.
func makeSizerIcon(dim: CGFloat = 18) -> NSImage {
    let img = NSImage(size: NSSize(width: dim, height: dim), flipped: false) { _ in
        guard let ctx = NSGraphicsContext.current?.cgContext else { return false }

        let s = dim / 18   // scale factor relative to the original 18 pt grid

        let attrs: [NSAttributedString.Key: Any] = [
            .font:            NSFont.boldSystemFont(ofSize: 10 * s),
            .foregroundColor: NSColor.black,
        ]
        let str = "S" as NSString
        let sz  = str.size(withAttributes: attrs)
        str.draw(at: CGPoint(x: (dim - sz.width) / 2, y: (dim - sz.height) / 2),
                 withAttributes: attrs)

        func arrow(tip: CGPoint, l: CGPoint, r: CGPoint) {
            ctx.beginPath(); ctx.move(to: tip)
            ctx.addLine(to: l); ctx.addLine(to: r)
            ctx.closePath(); ctx.fillPath()
        }

        ctx.setFillColor(NSColor.black.cgColor)
        let m = dim / 2
        arrow(tip: CGPoint(x: m,         y: dim - 1*s), l: CGPoint(x: m - 2.5*s, y: dim - 4.5*s), r: CGPoint(x: m + 2.5*s, y: dim - 4.5*s)) // ▲
        arrow(tip: CGPoint(x: m,         y: 1*s),       l: CGPoint(x: m - 2.5*s, y: 4.5*s),       r: CGPoint(x: m + 2.5*s, y: 4.5*s))       // ▼
        arrow(tip: CGPoint(x: 1*s,       y: m),         l: CGPoint(x: 4.5*s,     y: m - 2.5*s),   r: CGPoint(x: 4.5*s,     y: m + 2.5*s))   // ◀
        arrow(tip: CGPoint(x: dim - 1*s, y: m),         l: CGPoint(x: dim-4.5*s, y: m - 2.5*s),   r: CGPoint(x: dim-4.5*s, y: m + 2.5*s))   // ▶
        return true
    }
    img.isTemplate = true
    return img
}

// MARK: - Entry point

migrateLegacySettings()

let app      = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
