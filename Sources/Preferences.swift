import Foundation

/// Every setting Flickli keeps in user defaults. Reset Settings removes them all.
enum Preferences {
    static let includeSubfolders = "IncludeSubfolders"
    static let skipSeconds = "SkipSeconds"
    static let advanceAfterRating = "AdvanceAfterRating"
    static let shortcuts = "Shortcuts"
    static let volume = "Volume"
    static let muted = "Muted"
    static let sidebarVisible = "ShowSidebar"
    static let sidebarPanel = "SidebarPanel"
    static let sidebarWidth = "SidebarWidth"
    static let dedupMode = "DedupMode"
    static let skipChoices = [5, 10, 15, 30]

    static func register() {
        UserDefaults.standard.register(defaults: [
            includeSubfolders: true, skipSeconds: skipChoices[0], advanceAfterRating: false,
            volume: Float(1), sidebarVisible: true, dedupMode: DedupMode.strict.rawValue,
        ])
    }

    static var subfolders: Bool { UserDefaults.standard.bool(forKey: includeSubfolders) }
    static var advancesAfterRating: Bool { UserDefaults.standard.bool(forKey: advanceAfterRating) }
    static var savedDedupMode: DedupMode {
        get {
            UserDefaults.standard.string(forKey: dedupMode).flatMap(DedupMode.init(rawValue:)) ?? .strict
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: dedupMode)
        }
    }
    static var skip: Double {
        let seconds = UserDefaults.standard.integer(forKey: skipSeconds)
        return Double(skipChoices.contains(seconds) ? seconds : skipChoices[0])
    }
}
