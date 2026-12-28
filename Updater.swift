import AppKit
import CryptoKit
import Foundation

/// Replaces this app with a package from the project's GitHub releases.
/// Tools/preview.sh swaps this file for a stand-in that never touches files.
enum AppUpdater {
    static let isSimulated = false

    static func fetchReleases(session: URLSession, userAgent: String, completion: @escaping (Data?, Int?) -> Void) {
        var request = URLRequest(url: ReleaseFeed.apiURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        session.dataTask(with: request) { data, response, error in
            completion(error == nil ? data : nil, (response as? HTTPURLResponse)?.statusCode)
        }.resume()
    }

    /// Returns the running task so that closing the sheet can cancel it.
    static func download(
        _ package: AppRelease.Package,
        session: URLSession,
        progress: @escaping (Double) -> Void,
        completion: @escaping (Result<URL, Error>) -> Void
    ) -> (() -> Void) {
        var observation: NSKeyValueObservation?
        let task = session.downloadTask(with: package.url) { file, response, error in
            observation?.invalidate()
            completion(Result {
                if let error { throw error }
                guard let file, (response as? HTTPURLResponse)?.statusCode == 200 else { throw GUIError("GitHub 没有返回更新包。") }
                // The system deletes its temporary file as soon as this handler returns.
                let kept = FileManager.default.temporaryDirectory.appendingPathComponent("MacGPS-update-\(UUID().uuidString).zip")
                try FileManager.default.moveItem(at: file, to: kept)
                return kept
            })
        }
        observation = task.progress.observe(\.fractionCompleted) { value, _ in progress(value.fractionCompleted) }
        task.resume()
        return { task.cancel() }
    }

    /// Why this copy cannot replace itself, or nil when it can.
    static func blockedReason(app: URL = Bundle.main.bundleURL) -> String? {
        if app.path.contains("/AppTranslocation/") {
            return "macOS 正在隔离位置运行本 App。请先把它拖进「应用程序」并重新打开，再更新。"
        }
        guard app.pathExtension == "app", FileManager.default.isWritableFile(atPath: app.deletingLastPathComponent().path),
              FileManager.default.isWritableFile(atPath: app.path) else {
            return "没有权限替换当前 App，请前往发布页手动下载。"
        }
        return nil
    }

    /// `move` and `trash` are parameters only so that tests can make them fail.
    /// Checks the package, then swaps the bundles. Nothing is replaced unless every check passes.
    static func install(zip: URL, package: AppRelease.Package, version: String, over app: URL = Bundle.main.bundleURL,
                        move: (URL, URL) throws -> Void = { try FileManager.default.moveItem(at: $0, to: $1) },
                        trash: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) throws {
        let files = FileManager.default
        let bytes = try Data(contentsOf: zip, options: .mappedIfSafe)
        guard bytes.count == package.size,
              SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == package.sha256 else {
            throw GUIError("更新包校验失败，没有安装。")
        }

        // Same volume as the app, so both moves below are plain renames.
        let work = try files.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app, create: true)
        var keepWork = false
        defer { if !keepWork { try? files.removeItem(at: work) } }
        let unpacked = work.appendingPathComponent("new")
        try run("/usr/bin/ditto", ["-x", "-k", zip.path, unpacked.path], failure: "更新包无法解压。")

        // Tools/package.sh puts the app and its documents into one folder; a plain zip has the app at the top.
        let top = try files.contentsOfDirectory(at: unpacked, includingPropertiesForKeys: [.isSymbolicLinkKey])
        let folders = try top.filter {
            let kind = try $0.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return kind.isDirectory == true && kind.isSymbolicLink != true && $0.pathExtension != "app"
        }
        let apps = try (top + folders.flatMap { try files.contentsOfDirectory(at: $0, includingPropertiesForKeys: [.isSymbolicLinkKey]) })
            .filter { $0.pathExtension == "app" }
        guard apps.count == 1, let fresh = apps.first,
              try fresh.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
            throw GUIError("更新包内容不符合预期，没有安装。")
        }
        guard let new = info(of: fresh), let old = info(of: app),
              new["CFBundleIdentifier"] as? String == old["CFBundleIdentifier"] as? String,
              new["CFBundleShortVersionString"] as? String == version else {
            throw GUIError("更新包的应用或版本号与发布信息不符，没有安装。")
        }
        if let minimum = new["LSMinimumSystemVersion"] as? String {
            let parts = minimum.split(separator: ".").map { Int($0) ?? 0 } + [0, 0, 0]
            let needed = OperatingSystemVersion(majorVersion: parts[0], minorVersion: parts[1], patchVersion: parts[2])
            guard ProcessInfo.processInfo.isOperatingSystemAtLeast(needed) else { throw GUIError("新版本需要 macOS \(minimum) 或更高版本。") }
        }
        try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", fresh.path], failure: "更新包签名不完整，没有安装。")

        let previous = work.appendingPathComponent(app.lastPathComponent)
        try move(app, previous)
        do {
            try move(fresh, app)
        } catch {
            do { try move(previous, app) } catch {
                // Never delete the only copy: when the Trash refuses it too, leave it where it is and say where.
                do { try trash(previous) } catch {
                    keepWork = true
                    throw GUIError("更新失败，且无法放回原 App。旧版本保留在：\(previous.path)")
                }
                throw GUIError("更新失败，且无法放回原 App。旧版本已移到废纸篓，请从那里还原。")
            }
            throw GUIError("无法替换当前 App，已保留原版本：\(error.localizedDescription)")
        }
        // The old version stays in the Trash as a way back; when that is impossible it goes with the work folder.
        try? trash(previous)
    }

    /// Opens the new copy once this process has quit.
    static func reopenAfterQuit(app: URL = Bundle.main.bundleURL) throws {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = [
            "-c", "n=0; while /bin/kill -0 \"$1\" 2>/dev/null && [ $n -lt 150 ]; do /bin/sleep 0.2; n=$((n+1)); done; exec /usr/bin/open \"$2\"",
            "sh", String(ProcessInfo.processInfo.processIdentifier), app.path,
        ]
        try task.run()
    }

    private static func info(of app: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")) else { return nil }
        return try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any]
    }

    private static func run(_ tool: String, _ arguments: [String], failure: String) throws {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: tool)
        task.arguments = arguments
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try task.run()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { throw GUIError(failure) }
    }
}
