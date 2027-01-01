import Foundation

/// Keeps values in memory, so the test never touches the real macOS settings or
/// leaves a preferences file behind.
final class FakeDefaults: UserDefaults {
    private var values: [String: Bool] = [:]
    override func object(forKey key: String) -> Any? { values[key] }
    override func bool(forKey key: String) -> Bool { values[key] ?? false }
    override func set(_ value: Bool, forKey key: String) { values[key] = value }
}

@main
struct MacTilingTests {
    static func main() {
        let defaults = FakeDefaults(suiteName: nil)!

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
