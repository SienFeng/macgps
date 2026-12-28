import Foundation

struct GUIError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Preview stand-in: returns the helper's success text without authorization or any system change.
enum PrivilegedAction {
    enum CountryAction: Equatable {
        case apply(String)
        case keep
        case restore
    }

    static func run(_ action: String, lat: Double, lon: Double, countryAction: CountryAction = .keep) throws -> (Int32, String) {
        Thread.sleep(forTimeInterval: 0.6)
        if action == "restore" { return (0, "restored|country_restored|country_refreshed|service_refreshed") }
        if case .apply(let code) = countryAction { return (0, "applied|country_applied:\(code)|country_refreshed|service_refreshed") }
        return (0, "applied|service_refreshed")
    }
}
