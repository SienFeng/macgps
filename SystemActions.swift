import CoreServices
import Foundation

/// User-level actions that change system state. Tools/preview.sh swaps this file for a harmless stand-in.
enum SystemActions {
    static let isPreview = false

    /// Wall-clock time of the last boot; system uptime would leave out the time asleep.
    static func bootTime() -> Date {
        var time = timeval()
        var size = MemoryLayout<timeval>.size
        guard sysctlbyname("kern.boottime", &time, &size, nil, 0) == 0 else { return .distantPast }
        return Date(timeIntervalSince1970: TimeInterval(time.tv_sec))
    }
}

enum SystemLocaleSwitcher {
    private static let backupKey = "originalAppleLocaleBackup"
    private static let absentSentinel = "__MACGPS_LOCALE_ABSENT__"

    private static func explicitGlobalAppleLocale() -> String? {
        guard let global = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?["AppleLocale"] as? String,
              !global.isEmpty else {
            return nil
        }
        return global
    }

    static func currentAppleLocale() -> String {
        explicitGlobalAppleLocale() ?? Locale.current.identifier
    }

    static func hasBackup(defaults: UserDefaults) -> Bool {
        if let saved = defaults.string(forKey: backupKey), !saved.isEmpty {
            return true
        }
        return false
    }

    static func switchRegion(to regionCode: String, defaults: UserDefaults) -> (previous: String, updated: String)? {
        let explicit = explicitGlobalAppleLocale()
        let current = explicit ?? Locale.current.identifier
        let hadBackup = hasBackup(defaults: defaults)
        if !hadBackup {
            defaults.set(explicit ?? absentSentinel, forKey: backupKey)
        }
        let target = RegionLocaleHelper.targetLocale(currentLocale: current, targetRegion: regionCode)
        CFPreferencesSetValue(
            "AppleLocale" as CFString,
            target as CFString,
            kCFPreferencesAnyApplication,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        )
        guard CFPreferencesSynchronize(
            kCFPreferencesAnyApplication,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        ) else {
            if !hadBackup { defaults.removeObject(forKey: backupKey) }
            return nil
        }
        return (current, target)
    }

    static func restoreIfBackedUp(defaults: UserDefaults) -> String? {
        guard let saved = defaults.string(forKey: backupKey), !saved.isEmpty else {
            return nil
        }
        if saved == absentSentinel {
            CFPreferencesSetValue(
                "AppleLocale" as CFString,
                nil,
                kCFPreferencesAnyApplication,
                kCFPreferencesCurrentUser,
                kCFPreferencesAnyHost
            )
            // Keep the backup when the change was not saved, so restoring can be tried again.
            guard CFPreferencesSynchronize(
                kCFPreferencesAnyApplication,
                kCFPreferencesCurrentUser,
                kCFPreferencesAnyHost
            ) else { return nil }
            defaults.removeObject(forKey: backupKey)
            return "系统默认"
        }
        CFPreferencesSetValue(
            "AppleLocale" as CFString,
            saved as CFString,
            kCFPreferencesAnyApplication,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        )
        guard CFPreferencesSynchronize(
            kCFPreferencesAnyApplication,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        ) else { return nil }
        defaults.removeObject(forKey: backupKey)
        return saved
    }
}

enum SystemRestart {
    /// Requests a standard graceful macOS restart via loginwindow (apps can prompt to save work).
    static func requestGracefulRestart() -> OSStatus {
        var targetDesc = AEAddressDesc()
        let bundleID = Array("com.apple.loginwindow".utf8)
        let descErr = AECreateDesc(DescType(typeApplicationBundleID), bundleID, bundleID.count, &targetDesc)
        guard descErr == noErr else { return OSStatus(descErr) }
        defer { AEDisposeDesc(&targetDesc) }

        let permErr = AEDeterminePermissionToAutomateTarget(
            &targetDesc,
            AEEventClass(kCoreEventClass),
            AEEventID(kAERestart),
            true
        )
        guard permErr == noErr else { return permErr }

        var event = AppleEvent()
        let eventErr = AECreateAppleEvent(
            AEEventClass(kCoreEventClass),
            AEEventID(kAERestart),
            &targetDesc,
            AEReturnID(kAutoGenerateReturnID),
            AETransactionID(kAnyTransactionID),
            &event
        )
        guard eventErr == noErr else { return OSStatus(eventErr) }
        defer { AEDisposeDesc(&event) }

        var reply = AppleEvent()
        return AESendMessage(&event, &reply, AESendMode(kAENoReply), Int(kAEDefaultTimeout))
    }
}
