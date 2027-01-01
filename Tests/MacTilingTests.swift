import Foundation

@main
struct MacTilingTests {
    static func main() {
        // A throwaway domain, so the test never touches the real macOS settings.
        let suite = "sizer-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        precondition(MacTiling.isOn(in: defaults), "Untouched switches count as on")

        defaults.set(false, forKey: "EnableTilingByEdgeDrag")
        precondition(MacTiling.isOn(in: defaults), "One switch left on still overlaps")

        defaults.set(true, forKey: "EnableTilingOptionAccelerator")
        MacTiling.turnOff(in: defaults)
        precondition(!MacTiling.isOn(in: defaults), "Both drag switches should be off")
        precondition(defaults.bool(forKey: "EnableTilingOptionAccelerator"), "The hold-Option switch is left alone")

        defaults.set(true, forKey: "EnableTopTilingByEdgeDrag")
        precondition(MacTiling.isOn(in: defaults), "Turning one back on counts as on again")

        print("✓ macOS tiling tests passed")
    }
}
