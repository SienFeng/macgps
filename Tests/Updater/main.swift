import CryptoKit
import Foundation

// Exercises the real update installer on small signed bundles in a temporary folder.
// The Trash is replaced by a folder there, so nothing outside it is touched.
struct TestFailure: Error { let message: String }
var passed = 0
let files = FileManager.default
let root = files.temporaryDirectory.appendingPathComponent("MacGPS updater test " + UUID().uuidString)

func expect(_ condition: Bool, _ message: String) throws { if !condition { throw TestFailure(message: message) } }
func test(_ name: String, _ body: (URL) throws -> Void) {
    let folder = root.appendingPathComponent(UUID().uuidString)
    do {
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        try body(folder)
        passed += 1
        print("✓ \(name)")
    } catch {
        print("✗ \(name): \(error)")
        try? files.removeItem(at: root)
        exit(1)
    }
}
func run(_ tool: String, _ arguments: [String]) throws {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: tool)
    task.arguments = arguments
    task.standardError = FileHandle.nullDevice
    try task.run()
    task.waitUntilExit()
    guard task.terminationStatus == 0 else { throw TestFailure(message: "\(tool) failed") }
}
@discardableResult
func makeApp(_ url: URL, version: String, id: String = "local.macgps.updatertest", minimum: String = "13.0") throws -> URL {
    let contents = url.appendingPathComponent("Contents")
    try files.createDirectory(at: contents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
    try files.copyItem(atPath: "/usr/bin/true", toPath: contents.appendingPathComponent("MacOS/App").path)
    let info = ["CFBundleIdentifier": id, "CFBundleShortVersionString": version, "CFBundleExecutable": "App",
                "CFBundlePackageType": "APPL", "LSMinimumSystemVersion": minimum]
    try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: contents.appendingPathComponent("Info.plist"))
    try run("/usr/bin/codesign", ["--force", "--sign", "-", url.path])
    return url
}
func version(of app: URL) -> String? {
    guard let data = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")) else { return nil }
    return (try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])?["CFBundleShortVersionString"] as? String
}
/// Zips a folder's contents and describes the archive the way a release would.
func pack(_ source: URL, in folder: URL) throws -> (URL, AppRelease.Package) {
    let zip = folder.appendingPathComponent("update.zip")
    try run("/usr/bin/ditto", ["-c", "-k", source.path, zip.path])
    let data = try Data(contentsOf: zip)
    let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    return (zip, AppRelease.Package(url: zip, size: data.count, sha256: hash))
}
/// An installed 1.0 plus a source folder for the package.
func fixture(_ folder: URL) throws -> (app: URL, source: URL, trash: URL) {
    let app = try makeApp(folder.appendingPathComponent("Installed/App.app"), version: "1.0")
    let source = folder.appendingPathComponent("source"), trash = folder.appendingPathComponent("trash")
    for url in [source, trash] { try files.createDirectory(at: url, withIntermediateDirectories: true) }
    return (app, source, trash)
}
/// Runs an install that must fail, and checks that the installed app is unchanged.
func expectRefusal(_ folder: URL, expected: String, version wanted: String = "2.0", prepare: (URL) throws -> Void,
                   alter: (AppRelease.Package) -> AppRelease.Package = { $0 }) throws {
    let (app, source, _) = try fixture(folder)
    try prepare(source)
    let (zip, package) = try pack(source, in: folder)
    do {
        try AppUpdater.install(zip: zip, package: alter(package), version: wanted, over: app, trash: { _ in throw TestFailure(message: "trash used") })
    } catch let error as GUIError {
        try expect(error.message.contains(expected), "unexpected message: \(error.message)")
        try expect(version(of: app) == "1.0", "installed app must stay")
        return
    }
    throw TestFailure(message: "install should have been refused")
}

test("A valid package replaces the app and the old version goes to the Trash") { folder in
    let (app, source, trash) = try fixture(folder)
    try makeApp(source.appendingPathComponent("Package/App.app"), version: "2.0")
    let (zip, package) = try pack(source, in: folder)
    try AppUpdater.install(zip: zip, package: package, version: "2.0", over: app, trash: { try files.moveItem(at: $0, to: trash.appendingPathComponent("App.app")) })
    try expect(version(of: app) == "2.0", "new version in place")
    try expect(version(of: trash.appendingPathComponent("App.app")) == "1.0", "old version kept")
}
test("A wrong hash or size is refused") { folder in
    let make: (URL) throws -> Void = { try makeApp($0.appendingPathComponent("App.app"), version: "2.0") }
    try expectRefusal(folder.appendingPathComponent("a"), expected: "校验失败", prepare: make) {
        AppRelease.Package(url: $0.url, size: $0.size, sha256: String(repeating: "0", count: 64))
    }
    try expectRefusal(folder.appendingPathComponent("b"), expected: "校验失败", prepare: make) {
        AppRelease.Package(url: $0.url, size: $0.size + 1, sha256: $0.sha256)
    }
}
test("Two apps, no app, or a symbolic link are refused") { folder in
    try expectRefusal(folder.appendingPathComponent("a"), expected: "不符合预期", prepare: {
        try makeApp($0.appendingPathComponent("App.app"), version: "2.0")
        try makeApp($0.appendingPathComponent("Other.app"), version: "2.0")
    })
    try expectRefusal(folder.appendingPathComponent("b"), expected: "不符合预期", prepare: {
        try Data("x".utf8).write(to: $0.appendingPathComponent("readme.txt"))
    })
    try expectRefusal(folder.appendingPathComponent("c"), expected: "不符合预期", prepare: {
        try files.createSymbolicLink(at: $0.appendingPathComponent("App.app"), withDestinationURL: URL(fileURLWithPath: "/System/Applications/Maps.app"))
    })
}
test("Another bundle ID, version or a newer required macOS is refused") { folder in
    try expectRefusal(folder.appendingPathComponent("a"), expected: "不符", prepare: { try makeApp($0.appendingPathComponent("App.app"), version: "2.0", id: "other.app") })
    try expectRefusal(folder.appendingPathComponent("b"), expected: "不符", prepare: { try makeApp($0.appendingPathComponent("App.app"), version: "3.0") })
    try expectRefusal(folder.appendingPathComponent("c"), expected: "macOS 99", prepare: { try makeApp($0.appendingPathComponent("App.app"), version: "2.0", minimum: "99.0") })
}
test("A package changed after signing is refused") { folder in
    try expectRefusal(folder, expected: "签名", prepare: {
        let app = try makeApp($0.appendingPathComponent("App.app"), version: "2.0")
        try Data("changed".utf8).write(to: app.appendingPathComponent("Contents/added.txt"))
    })
}
test("When the new version cannot be placed, the old one is put back") { folder in
    let (app, source, _) = try fixture(folder)
    try makeApp(source.appendingPathComponent("App.app"), version: "2.0")
    let (zip, package) = try pack(source, in: folder)
    var moves = 0
    do {
        try AppUpdater.install(zip: zip, package: package, version: "2.0", over: app, move: {
            moves += 1
            if moves == 2 { throw TestFailure(message: "injected") }
            try files.moveItem(at: $0, to: $1)
        }, trash: { _ in throw TestFailure(message: "trash used") })
    } catch let error as GUIError {
        try expect(error.message.contains("已保留原版本") && version(of: app) == "1.0", "old version back in place")
        return
    }
    throw TestFailure(message: "install should have failed")
}
test("The only copy is never deleted, even when every step after the first fails") { folder in
    let (app, source, _) = try fixture(folder)
    try makeApp(source.appendingPathComponent("App.app"), version: "2.0")
    let (zip, package) = try pack(source, in: folder)
    var moves = 0
    do {
        try AppUpdater.install(zip: zip, package: package, version: "2.0", over: app, move: {
            moves += 1
            if moves > 1 { throw TestFailure(message: "injected") }
            try files.moveItem(at: $0, to: $1)
        }, trash: { _ in throw TestFailure(message: "injected") })
    } catch let error as GUIError {
        let marker = "旧版本保留在："
        guard let range = error.message.range(of: marker) else { throw TestFailure(message: "path missing: \(error.message)") }
        let kept = URL(fileURLWithPath: String(error.message[range.upperBound...]))
        try expect(version(of: kept) == "1.0", "old version still exists at the reported path")
        try files.removeItem(at: kept.deletingLastPathComponent())
        return
    }
    throw TestFailure(message: "install should have failed")
}
try? files.removeItem(at: root)
print("\n\(passed) updater tests passed")
