import Foundation

/// Preview stand-in: shows the update flow with sample data and never downloads or replaces anything.
enum AppUpdater {
    static let isSimulated = true

    static func fetchReleases(session: URLSession, userAgent: String, completion: @escaping (Data?, Int?) -> Void) {
        let base = "https://github.com/\(ReleaseFeed.repository)/releases"
        let sample = """
        [{"tag_name":"v99.0.0","draft":false,"prerelease":false,"html_url":"\(base)/tag/v99.0.0","assets":[
          {"name":"MacGPS.zip","state":"uploaded","size":1,"digest":"sha256:\(String(repeating: "0", count: 64))",
           "browser_download_url":"\(base)/download/v99.0.0/MacGPS.zip"}]}]
        """
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.8) { completion(Data(sample.utf8), 200) }
    }

    static func download(
        _ package: AppRelease.Package,
        session: URLSession,
        progress: @escaping (Double) -> Void,
        completion: @escaping (Result<URL, Error>) -> Void
    ) -> (() -> Void) {
        let work = DispatchWorkItem { completion(.success(URL(fileURLWithPath: "/dev/null"))) }
        for step in 1...10 {
            DispatchQueue.global().asyncAfter(deadline: .now() + Double(step) * 0.15) { progress(Double(step) / 10) }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.7, execute: work)
        return { work.cancel(); completion(.failure(URLError(.cancelled))) }
    }

    static func blockedReason() -> String? { nil }
    static func install(zip: URL, package: AppRelease.Package, version: String) throws { Thread.sleep(forTimeInterval: 0.8) }
    static func reopenAfterQuit() throws {}
}
