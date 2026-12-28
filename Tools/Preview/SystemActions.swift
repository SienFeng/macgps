import Foundation

/// Preview stand-in: reads the current region but never changes it, and never restarts the Mac.
enum SystemActions {
    static let isPreview = true
    static func bootTime() -> Date { .distantPast }
}

enum SystemLocaleSwitcher {
    static func currentAppleLocale() -> String { Locale.current.identifier }
    static func hasBackup(defaults: UserDefaults) -> Bool { false }
    static func switchRegion(to regionCode: String, defaults: UserDefaults) -> (previous: String, updated: String)? {
        let current = currentAppleLocale()
        return (current, RegionLocaleHelper.targetLocale(currentLocale: current, targetRegion: regionCode))
    }
    static func restoreIfBackedUp(defaults: UserDefaults) -> String? { nil }
}

enum SystemRestart {
    static func requestGracefulRestart() -> OSStatus { -128 } // userCanceledErr: shown as "已取消重启"
}
