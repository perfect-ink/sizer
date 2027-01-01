import Foundation

/// macOS 15's own tiling of dragged windows, which would react to the same drags as
/// Snap While Dragging. These are two of the switches in System Settings →
/// Desktop & Dock → Windows; the hold-Option one is a separate gesture, so it is left alone.
enum MacTiling {
    static let settingsDomain = "com.apple.WindowManager"
    private static let dragKeys = ["EnableTilingByEdgeDrag", "EnableTopTilingByEdgeDrag"]

    /// macOS treats a switch that was never touched as on.
    static func isOn(in defaults: UserDefaults) -> Bool {
        dragKeys.contains { defaults.object(forKey: $0) == nil || defaults.bool(forKey: $0) }
    }

    static func turnOff(in defaults: UserDefaults) {
        dragKeys.forEach { defaults.set(false, forKey: $0) }
    }
}
