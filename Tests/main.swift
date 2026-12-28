import Foundation
func emptySnapshot() -> Snapshot {
    var data:Snapshot=[:]
    for d in domains { var values:[String:Pref?]=[:]; for k in keys { values[k] = .some(nil) }; data[d]=values }
    return data
}
final class MockPreferences: Preferences {
    var data=emptySnapshot(), failNext=false, persistFailure=false, corruptNext=false
    var writes=0
    func snapshot() throws -> Snapshot { data }
    func replace(_ value:Snapshot) throws {
        writes += 1
        if failNext || persistFailure { failNext=false; data[domains[0]] = value[domains[0]]; throw AppError("injected partial failure") }
        data=value
        if corruptNext { corruptNext=false; data[domains[0]]![keys[0]] = .some(Pref(kind:"float",value:"999")) }
    }
}
final class MockBackups: Backups {
    var files:[String:Snapshot]=[:]
    var failRemoving: String?
    func load(_ name:String) throws -> Snapshot? { if let data=files[name] { try validate(data); return data }; return nil }
    func save(_ data:Snapshot,as name:String) throws { guard files[name]==nil else { throw AppError("exists") }; files[name]=data }
    func remove(_ name:String) throws {
        if name == failRemoving { throw AppError("injected cleanup failure") }
        files.removeValue(forKey:name)
    }
}
var passed=0
func expect(_ condition:Bool,_ message:String) { if !condition { fputs("FAIL: " + message + "\n",stderr); exit(1) } }
func test(_ name:String,_ body:() throws -> Void) {
    do { try body(); passed += 1; print("PASS: " + name) }
    catch { fputs("FAIL: " + name + ": " + error.localizedDescription + "\n",stderr); exit(1) }
}
func expectFailure(_ body:()throws->Void) { do { try body(); expect(false,"expected failure") } catch {} }
func fixtures()->(MockPreferences,MockBackups,LocationEngine){let p=MockPreferences(),b=MockBackups();return(p,b,LocationEngine(p,b))}
test("Apply writes all six values and preserves an original backup") {
    let(p,b,e)=fixtures();expect(try e.apply(lat:31.2,lon:121.5)=="applied","apply result")
    expect(equivalent(p.data,simulated(31.2,121.5)),"six values")
    expect(equivalent(b.files["original.json"]!,emptySnapshot()),"backup");expect(b.files["pending.json"]==nil,"journal cleared")
}
test("Repeated moves retain the initial backup; restore removes simulated keys") {
    let(p,b,e)=fixtures();_=try e.apply(lat:1,lon:2);_=try e.apply(lat:-23.45,lon:67.89)
    expect(equivalent(p.data,simulated(-23.45,67.89)),"updated location")
    expect(equivalent(b.files["original.json"]!,emptySnapshot()),"original retained")
    expect(try e.restore()=="restored","restore result");expect(equivalent(p.data,emptySnapshot()),"restored original");expect(b.files.isEmpty,"backup cleaned")
}
test("Invalid and nonfinite coordinates do not write or back up") {
    let(p,b,e)=fixtures();for coords in [(91.0,0.0),(0.0,181.0),(Double.nan,0.0),(0.0,Double.infinity)] {expectFailure{_=try e.apply(lat:coords.0,lon:coords.1)}}
    expect(p.writes==0 && b.files.isEmpty,"no effects")
}
test("Unmanaged simulated settings are never overwritten") {
    let(p,b,e)=fixtures();p.data=simulated(4,5);expectFailure{_=try e.apply(lat:1,lon:2)};expect(p.writes==0 && b.files.isEmpty,"unknown config protected")
}
test("Partial update failure rolls back to the previous selected point") {
    let(p,b,e)=fixtures();_=try e.apply(lat:1,lon:2);p.failNext=true
    expectFailure{_=try e.apply(lat:3,lon:4)};expect(equivalent(p.data,simulated(1,2)),"rolled back previous point");expect(b.files["pending.json"]==nil,"journal cleared");expect(b.files["original.json"] != nil,"original retained")
}
test("First apply failure restores original and retains recoverable backup") {
    let(p,b,e)=fixtures();p.failNext=true;expectFailure{_=try e.apply(lat:3,lon:4)}
    expect(equivalent(p.data,emptySnapshot()),"first rollback");expect(b.files["original.json"] != nil,"backup retained")
}
test("Verification mismatch triggers rollback") {
    let(p,_,e)=fixtures();p.corruptNext=true;expectFailure{_=try e.apply(lat:3,lon:4)};expect(equivalent(p.data,emptySnapshot()),"rollback verification")
}
test("Interrupted write recovers before the next apply") {
    let(p,b,e)=fixtures();b.files["original.json"]=emptySnapshot();b.files["pending.json"]=simulated(1,2);p.data=simulated(8,9)
    _=try e.apply(lat:4,lon:5);expect(equivalent(p.data,simulated(4,5)),"recovered then applied");expect(p.writes==2,"recovery wrote first")
}
test("Legacy restore after an interrupted move never replays stale coordinates") {
    let (p,b,e)=fixtures()
    b.files["pending.json"]=simulated(1,2)
    expect(try e.restore()=="nothing","old script already restored the configuration")
    expect(p.writes==0 && b.files.isEmpty,"only the stale journal is removed")
}
test("A new move after legacy restore backs up the clean state") {
    let (p,b,e)=fixtures()
    b.files["pending.json"]=simulated(1,2)
    _=try e.apply(lat:3,lon:4)
    expect(p.writes==1 && equivalent(p.data,simulated(3,4)),"apply only the requested point")
    expect(try e.restore()=="restored" && equivalent(p.data,emptySnapshot()),"new original is clean")
}
test("An orphan journal with existing simulation settings blocks both operations") {
    let (p,b,e)=fixtures()
    b.files["pending.json"]=simulated(1,2);p.data=simulated(8,9)
    expectFailure { _=try e.restore() }; expectFailure { _=try e.apply(lat:3,lon:4) }
    expect(p.writes==0 && equivalent(p.data,simulated(8,9)),"unknown configuration unchanged")
    expect(b.files.count==1 && equivalent(b.files["pending.json"]!,simulated(1,2)),"journal retained for diagnosis")
}
test("A malformed original never authorizes replay of a pending move") {
    let (p,b,e)=fixtures()
    b.files["original.json"]=["unexpected":[:]];b.files["pending.json"]=simulated(1,2)
    expectFailure { _=try e.restore() };expectFailure { _=try e.apply(lat:3,lon:4) }
    expect(p.writes==0 && b.files.count==2,"both files preserved")
}
test("Restore writes the original directly and can retry a failed journal cleanup") {
    let (p,b,e)=fixtures()
    p.data=simulated(8,9);b.files["original.json"]=emptySnapshot();b.files["pending.json"]=simulated(1,2)
    b.failRemoving="pending.json";expectFailure { _=try e.restore() }
    expect(p.writes==1 && equivalent(p.data,emptySnapshot()),"no intermediate simulated location")
    expect(b.files.count==2,"original is not removed before journal cleanup")
    b.failRemoving=nil;expect(try e.restore()=="restored" && b.files.isEmpty,"retry succeeds")
}
test("Failed rollback retains its journal for recovery") {
    let(p,b,e)=fixtures();p.persistFailure=true;expectFailure{_=try e.apply(lat:3,lon:4)};expect(b.files["pending.json"] != nil,"journal retained")
    p.persistFailure=false;_=try e.restore();expect(equivalent(p.data,emptySnapshot()),"recovered original");expect(b.files.isEmpty,"clean")
}
test("Failed restore keeps original backup for retry") {
    let(p,b,e)=fixtures();_=try e.apply(lat:1,lon:2);p.failNext=true;expectFailure{_=try e.restore()};expect(b.files["original.json"] != nil,"original retained")
    _=try e.restore();expect(equivalent(p.data,emptySnapshot()),"retry succeeded")
}
test("Restore without a backup is a no-op") {let(p,_,e)=fixtures();expect(try e.restore()=="nothing","no backup result");expect(p.writes==0,"no writes")}
test("Python JSON null backup round-trips; malformed domain rejected") {
    let data=try JSONEncoder().encode(emptySnapshot());let parsed=try JSONDecoder().decode(Snapshot.self,from:data)
    expect(equivalent(parsed,emptySnapshot()),"null keys retained")
    let(_,b,e)=fixtures();b.files["original.json"]=["unexpected":[:]];expectFailure{_=try e.apply(lat:1,lon:2)}
}
test("Float formatting differences are accepted during restoration") {var a=simulated(1,2);a[domains[0]]![keys[0]] = .some(Pref(kind:"float",value:"1.000000"));expect(equivalent(a,simulated(1,2)),"float equality")}

final class MockRawBackups: RawBackups {
    var files: [String: Data] = [:]
    func loadRaw(_ name: String) throws -> Data? { files[name] }
    func saveRaw(_ data: Data, as name: String) throws {
        guard files[name] == nil else { throw AppError("exists") }
        files[name] = data
    }
    func removeRaw(_ name: String) throws { files.removeValue(forKey: name) }
}

final class MockCountryStore: CountryCacheStore {
    var present = true
    var locked = false
    var bytes: Data
    var writes = 0
    var failNextWrite = false
    var failNextLock = false
    init(_ bytes: Data) { self.bytes = bytes }
    func exists() -> Bool { present }
    func isLocked() -> Bool { locked }
    func readBytes() throws -> Data { bytes }
    func writeBytes(_ data: Data, lock: Bool) throws {
        writes += 1
        if failNextWrite {
            failNextWrite = false
            throw AppError("injected countryd write failure")
        }
        bytes = data
        if failNextLock {
            failNextLock = false
            throw AppError("injected lock failure after replacing the file")
        }
        locked = lock
    }
}

final class TestEstimate: NSObject, NSCoding {
    let code: String
    let priority: Int
    let date: Date
    let extraNote: String?
    init(_ code: String, priority: Int, date: Date = Date(timeIntervalSinceReferenceDate: 1000), extraNote: String? = nil) {
        self.code = code; self.priority = priority; self.date = date; self.extraNote = extraNote
    }
    func encode(with coder: NSCoder) {
        coder.encode(code, forKey: "CountryCode")
        coder.encode(priority, forKey: "Priority")
        coder.encode(date, forKey: "Timestamp")
        if let extraNote { coder.encode(extraNote, forKey: "SchemaNote") }
    }
    required init?(coder: NSCoder) { fatalError() }
}

final class TestCountryCacheArchive: NSObject, NSCoding {
    let combined: [TestEstimate]
    let wifi: [TestEstimate]
    let geoIP: [TestEstimate]
    let unrelatedDate: Date?
    init(combined: [TestEstimate], wifi: [TestEstimate], geoIP: [TestEstimate], unrelatedDate: Date? = nil) {
        self.combined = combined; self.wifi = wifi; self.geoIP = geoIP; self.unrelatedDate = unrelatedDate
    }
    func encode(with coder: NSCoder) {
        coder.encode(combined, forKey: "CombinedEstimate")
        coder.encode(wifi, forKey: "LocalCountryEstimatesWiFiAPs")
        coder.encode(geoIP, forKey: "LocalCountryEstimatesGeoIP")
        if let unrelatedDate { coder.encode(unrelatedDate, forKey: "UnrelatedMetaDate") }
    }
    required init?(coder: NSCoder) { fatalError() }
}

func sampleCountryCacheData(extraNote: String? = nil, unrelatedDate: Date? = nil) -> Data {
    let archiver = NSKeyedArchiver(requiringSecureCoding: false)
    let root = TestCountryCacheArchive(
        combined: [TestEstimate("CN", priority: 1, extraNote: extraNote)],
        wifi: [TestEstimate("CN", priority: 1)],
        geoIP: [TestEstimate("US", priority: 5)],
        unrelatedDate: unrelatedDate
    )
    archiver.encode(root, forKey: NSKeyedArchiveRootObjectKey)
    archiver.finishEncoding()
    return archiver.encodedData
}

test("A failed lock after the file was replaced keeps the backup, and it restores") {
    let original = sampleCountryCacheData()
    let store = MockCountryStore(original), backups = MockRawBackups()
    let engine = CountryCacheEngine(store, backups)
    store.failNextLock = true
    expectFailure { _ = try engine.apply(countryCode: "US") }
    expect(store.bytes != original, "file was replaced")
    expect(backups.files[CountryCacheEngine.backupName] == original, "backup kept")
    expect(try engine.restore() == "country_restored" && store.bytes == original, "original restored")
}

test("CountryCodePatcher inspects and patches real binary NSKeyedArchiver countryd plists") {
    let original = sampleCountryCacheData(unrelatedDate: Date(timeIntervalSinceReferenceDate: 42))
    let inspected = CountryCodePatcher.inspect(data: original)
    expect(inspected != nil, "inspect succeeds")
    expect(inspected?.combined == ["CN"] && inspected?.wifi == ["CN"] && inspected?.geoIP == ["US"], "original breakdown accurate")

    let (patchedUS, replacedCount) = try CountryCodePatcher.patch(data: original, to: "us")
    expect(replacedCount >= 2, "replaced both CN and US UIDs")
    let afterUS = CountryCodePatcher.inspect(data: patchedUS)
    expect(afterUS?.combined == ["US"] && afterUS?.wifi == ["US"] && afterUS?.geoIP == ["US"], "all estimates patched to US")
    // Verify only estimate NSDate timestamps were refreshed, leaving unrelated NSDate intact
    if let plist = try PropertyListSerialization.propertyList(from: patchedUS, options: [], format: nil) as? [String: Any],
       let objs = plist["$objects"] as? [Any] {
        let times = objs.compactMap { ($0 as? [String: Any])?["NS.time"] as? Double }
        expect(times.contains(where: { abs($0 - 42.0) < 0.001 }), "unrelated NSDate preserved")
        expect(times.contains(where: { $0 > 500_000_000 }), "estimate NSDate timestamps refreshed")
    } else {
        expect(false, "patched plist should decode")
    }

    let (patchedJP, _) = try CountryCodePatcher.patch(data: patchedUS, to: "JP")
    let afterJP = CountryCodePatcher.inspect(data: patchedJP)
    expect(afterJP?.combined == ["JP"] && afterJP?.wifi == ["JP"] && afterJP?.geoIP == ["JP"], "re-patching works cleanly")

    // Reject binary archive containing random 2-letter strings without CountryCode estimate fields
    let randomArchiver = NSKeyedArchiver(requiringSecureCoding: false)
    randomArchiver.encode(["AB", "CD"], forKey: NSKeyedArchiveRootObjectKey)
    randomArchiver.finishEncoding()
    expectFailure { _ = try CountryCodePatcher.patch(data: randomArchiver.encodedData, to: "US") }

    for bad in ["", "U", "USA", "12", "U1", "cn!"] {
        expectFailure { _ = try CountryCodePatcher.patch(data: original, to: bad) }
    }
}

/// macOS 15 layout: Wi-Fi countries are plain strings that no estimate has to reference.
func plainListCacheData(estimate: String?, wifi: [String]) -> Data {
    func uid(_ n: Int) -> [String: Any] { ["CF$UID": n] }
    var objects: [Any] = ["$null", [String: Any](), ["NS.objects": wifi.indices.map { uid(3 + $0) }]]
    objects += wifi as [Any]
    var root: [String: Any] = ["LocalCountryCodesWiFiAPs": uid(2), "LocalCountryCodesLocation": uid(0), "CombinedEstimate": uid(0)]
    if let estimate {
        let next = objects.count
        objects += [estimate, ["CountryCode": uid(next)], ["NS.objects": [uid(next + 1)]]] as [Any]
        root["CombinedEstimate"] = uid(next + 2)
    }
    objects[1] = root
    let archive: [String: Any] = ["$archiver": "NSKeyedArchiver", "$version": 100000, "$top": ["root": uid(1)], "$objects": objects]
    return try! PropertyListSerialization.data(fromPropertyList: archive, format: .xml, options: 0)
}

test("The binary property list macOS writes is patched like the XML form") {
    let xml = plainListCacheData(estimate: "CN", wifi: ["CN", "US"])
    let object = try! PropertyListSerialization.propertyList(from: xml, options: [], format: nil)
    let binary = try! PropertyListSerialization.data(fromPropertyList: object, format: .binary, options: 0)
    expect(binary.starts(with: Data("bplist".utf8)), "binary fixture")
    let (patched, _) = try! CountryCodePatcher.patch(data: binary, to: "JP")
    let after = CountryCodePatcher.inspect(data: patched)
    expect(Set(after?.combined ?? []) == ["JP"] && Set(after?.wifi ?? []) == ["JP"], "all countries replaced")
}

test("A failed first write leaves no stale country backup") {
    let store = MockCountryStore(plainListCacheData(estimate: "CN", wifi: ["CN"]))
    let backups = MockRawBackups()
    store.failNextWrite = true
    expectFailure { _ = try CountryCacheEngine(store, backups).apply(countryCode: "US") }
    expect(try! backups.loadRaw(CountryCacheEngine.backupName) == nil, "unused backup removed")
    _ = try! CountryCacheEngine(store, backups).apply(countryCode: "US")
    store.failNextWrite = true
    expectFailure { _ = try CountryCacheEngine(store, backups).apply(countryCode: "JP") }
    expect(try! backups.loadRaw(CountryCacheEngine.backupName) != nil, "the original backup survives later failures")
}

test("Patching replaces every nearby Wi-Fi country, not only the one behind the estimate") {
    let mixed = plainListCacheData(estimate: "US", wifi: ["US", "CN"])
    let before = CountryCodePatcher.inspect(data: mixed)
    expect(before?.combined == ["US"] && before?.wifi == ["US", "CN"], "plain Wi-Fi list is read")
    let after = CountryCodePatcher.inspect(data: try CountryCodePatcher.patch(data: mixed, to: "JP").data)
    expect(after?.combined == ["JP"] && after?.wifi == ["JP", "JP"], "no other country is left in the Wi-Fi list")
    expect(after?.allCountryCodes.allSatisfy { $0 == "JP" } == true, "verification covers the Wi-Fi list")
}

test("A cache without any country leaves no backup behind when patching fails") {
    let store = MockCountryStore(plainListCacheData(estimate: nil, wifi: []))
    let backups = MockRawBackups()
    expectFailure { _ = try CountryCacheEngine(store, backups).apply(countryCode: "US") }
    expect(store.writes == 0 && backups.files.isEmpty, "nothing written and no stale backup")
}

test("CountryCacheEngine preserves original backup, patches current schema on disk, and restores safely") {
    let original = sampleCountryCacheData(extraNote: "macOS-15")
    let store = MockCountryStore(original)
    let backups = MockRawBackups()
    let engine = CountryCacheEngine(store, backups)

    expect(try engine.apply(countryCode: "US") == "country_applied:US", "first apply US")
    expect(store.locked && backups.files[CountryCacheEngine.backupName] == original, "locked and original backed up")
    expect(CountryCodePatcher.inspect(data: store.bytes)?.combined == ["US"], "store updated to US")

    // Simulate OS upgrade updating on-disk schema while original backup remains from earlier macOS
    store.bytes = sampleCountryCacheData(extraNote: "macOS-26-NewField")
    expect(try engine.apply(countryCode: "JP") == "country_applied:JP", "second apply JP")
    expect(backups.files[CountryCacheEngine.backupName] == original, "original backup still preserved")
    expect(CountryCodePatcher.inspect(data: store.bytes)?.combined == ["JP"], "store updated to JP")
    if let plist = try PropertyListSerialization.propertyList(from: store.bytes, options: [], format: nil) as? [String: Any],
       let objs = plist["$objects"] as? [Any] {
        expect(objs.contains(where: { ($0 as? String) == "macOS-26-NewField" }), "current on-disk schema preserved when re-patching")
    } else {
        expect(false, "patched plist should decode")
    }

    expect(try engine.restore() == "country_restored", "restore succeeds")
    expect(!store.locked && store.bytes == original && backups.files.isEmpty, "unlocked, byte-identical original restored, backup removed")
    expect(try engine.restore() == "country_nothing", "second restore is no-op")

    // Restore when on-disk file was removed by OS should clean backup without writing an orphan 0444 file
    _ = try engine.apply(countryCode: "US")
    let writesBefore = store.writes
    store.present = false
    expect(try engine.restore() == "country_restored", "restore succeeds when on-disk file absent")
    expect(store.writes == writesBefore && backups.files.isEmpty, "no orphan file written, backup cleaned")
}

test("CountryCacheEngine protects unmanaged locked files and skips cleanly when file is absent") {
    let original = sampleCountryCacheData()
    let lockedStore = MockCountryStore(original)
    lockedStore.locked = true
    let backups = MockRawBackups()
    let lockedEngine = CountryCacheEngine(lockedStore, backups)
    expectFailure { _ = try lockedEngine.apply(countryCode: "US") }
    expect(lockedStore.writes == 0 && backups.files.isEmpty, "unmanaged locked file untouched")

    let missingStore = MockCountryStore(original)
    missingStore.present = false
    let missingEngine = CountryCacheEngine(missingStore, MockRawBackups())
    expect(try missingEngine.apply(countryCode: "US") == "country_skipped_missing", "missing cache skipped cleanly")
    expect(missingStore.writes == 0, "no writes when missing")
}

test("SystemCountryCacheStore handles real temp-directory uchg locking, atomic replace, unlock, and symlink rejection") {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("macgps-country-test-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    let filePath = tempDir.appendingPathComponent("countryCodeCache.plist").path
    defer {
        _ = chflags(filePath, 0)
        try? FileManager.default.removeItem(at: tempDir)
    }

    let original = sampleCountryCacheData()
    try original.write(to: URL(fileURLWithPath: filePath))

    let store = SystemCountryCacheStore(directoryPath: tempDir.path, fileName: "countryCodeCache.plist")
    expect(store.exists() && !store.isLocked(), "initial unlocked temp plist")
    expect(try store.readBytes() == original, "reads initial bytes")

    let (patchedUS, _) = try CountryCodePatcher.patch(data: original, to: "US")
    try store.writeBytes(patchedUS, lock: true)
    let readUS = try store.readBytes()
    expect(store.isLocked() && readUS == patchedUS, "locked with uchg and bytes updated")

    // Re-writing while locked should atomically replace and remain locked
    let (patchedJP, _) = try CountryCodePatcher.patch(data: patchedUS, to: "JP")
    try store.writeBytes(patchedJP, lock: true)
    let readJP = try store.readBytes()
    expect(store.isLocked() && readJP == patchedJP, "re-write over uchg file succeeds and stays locked")

    // Unlocking restore
    try store.writeBytes(original, lock: false)
    let readRestored = try store.readBytes()
    expect(!store.isLocked() && readRestored == original, "unlocked and restored cleanly")

    // Symlink target must be rejected on both read and write
    try FileManager.default.removeItem(atPath: filePath)
    let decoy = tempDir.appendingPathComponent("decoy.plist").path
    try original.write(to: URL(fileURLWithPath: decoy))
    try FileManager.default.createSymbolicLink(atPath: filePath, withDestinationPath: decoy)
    expectFailure { _ = try store.readBytes() }
    expectFailure { try store.writeBytes(patchedUS, lock: true) }
}

test("HelperCoordinator decouples location & countryd restore and honors keep/restore/apply directives") {
    let original = sampleCountryCacheData()

    // 1. Apply with .apply, then apply with .keep leaves locked countryd intact
    do {
        let (_, _, locEngine) = fixtures()
        let cStore = MockCountryStore(original)
        let cEngine = CountryCacheEngine(cStore, MockRawBackups())
        let r1 = try HelperCoordinator.runApply(
            lat: 37.33, lon: -122.01, countryDirective: .apply("US"), locationEngine: locEngine, countryEngine: cEngine
        )
        expect(r1 == "applied|country_applied:US" && cStore.locked, "apply with country lock")
        let writesBefore = cStore.writes
        let r2 = try HelperCoordinator.runApply(
            lat: 35.68, lon: 139.76, countryDirective: .keep, locationEngine: locEngine, countryEngine: cEngine
        )
        expect(r2 == "applied" && cStore.locked && cStore.writes == writesBefore, ".keep preserves existing countryd lock")
    }

    // 2. Apply with .restore surfaces countryd restore error instead of swallowing it (P0-3)
    do {
        let (_, _, locEngine) = fixtures()
        let cStore = MockCountryStore(original)
        let cEngine = CountryCacheEngine(cStore, MockRawBackups())
        _ = try HelperCoordinator.runApply(
            lat: 37.33, lon: -122.01, countryDirective: .apply("US"), locationEngine: locEngine, countryEngine: cEngine
        )
        cStore.failNextWrite = true
        let r = try HelperCoordinator.runApply(
            lat: 39.90, lon: 116.40, countryDirective: .restore, locationEngine: locEngine, countryEngine: cEngine
        )
        expect(r.hasPrefix("applied|country_error:"), "country restore failure surfaced on apply")
    }

    // 3. Restore when location fails (orphan journal) STILL unlocks & restores countryd (P0-2)
    do {
        let (p, b, locEngine) = fixtures()
        let cStore = MockCountryStore(original)
        let cEngine = CountryCacheEngine(cStore, MockRawBackups())
        _ = try cEngine.apply(countryCode: "US")
        b.files["pending.json"] = simulated(1, 2)
        p.data = simulated(8, 9)
        let res = try HelperCoordinator.runRestore(locationEngine: locEngine, countryEngine: cEngine)
        expect(res.hasPrefix("location_error:") && res.hasSuffix("|country_restored"), "countryd unlocked even when location restore fails")
        expect(!cStore.locked && cStore.bytes == original, "countryd genuinely unlocked and restored")
    }

    // 4. Restore when location succeeds and countryd fails reports partial outcome instead of losing location success (P0-2)
    do {
        let (_, _, locEngine) = fixtures()
        let cStore = MockCountryStore(original)
        let cEngine = CountryCacheEngine(cStore, MockRawBackups())
        _ = try HelperCoordinator.runApply(
            lat: 37.33, lon: -122.01, countryDirective: .apply("US"), locationEngine: locEngine, countryEngine: cEngine
        )
        cStore.failNextWrite = true
        let res = try HelperCoordinator.runRestore(locationEngine: locEngine, countryEngine: cEngine)
        expect(res.hasPrefix("restored|country_error:"), "partial restore reported cleanly")
    }

    // 5. Restore when both location and countryd fail throws error
    do {
        let (p, b, locEngine) = fixtures()
        let cStore = MockCountryStore(original)
        let cEngine = CountryCacheEngine(cStore, MockRawBackups())
        _ = try cEngine.apply(countryCode: "US")
        cStore.failNextWrite = true
        b.files["pending.json"] = simulated(1, 2)
        p.data = simulated(8, 9)
        expectFailure { _ = try HelperCoordinator.runRestore(locationEngine: locEngine, countryEngine: cEngine) }
    }
}

final class MockLocationService: LocationServiceControl {
    var ids: Set<String> = ["10"], next: Set<String> = ["20"]
    var steps: [String] = [], failing: String?
    var onRestart: () -> Void = {}
    private func step(_ name: String) throws {
        steps.append(name)
        if name == failing { throw AppError("injected | \(name)\nfailure") }
    }
    func processIDs() throws -> Set<String> { ids }
    func reloadSettingsCache() throws { try step("cache") }
    func terminate(_ old: Set<String>) throws { try step("restart"); ids = next; onRestart() }
    func announceChange() throws { try step("announce") }
}

test("The location service is refreshed in order and confirmed by a new process") {
    let p = MockPreferences(), service = MockLocationService()
    p.data = simulated(1, 2)
    expect(LocationServiceRefresh.run(service, preferences: p, wait: { _ in }) == "service_refreshed", "refreshed")
    expect(service.steps == ["cache", "restart", "announce"], "settings cache first, notice last")
    expect(p.writes == 0, "written settings are left alone")
}

test("A location service that cannot be refreshed asks for a restart and keeps the settings") {
    for failing in ["cache", "restart", "announce"] {
        let p = MockPreferences(), service = MockLocationService()
        p.data = simulated(1, 2)
        service.failing = failing
        let result = LocationServiceRefresh.run(service, preferences: p, wait: { _ in })
        expect(result.hasPrefix("service_pending:") && !result.dropFirst(16).contains("|") && !result.contains("\n"), "\(failing) reported on one line")
        expect(equivalent(p.data, simulated(1, 2)) && p.writes == 0, "settings kept")
    }
    let stopped = MockLocationService()
    stopped.ids = []
    expect(LocationServiceRefresh.run(stopped, preferences: MockPreferences(), wait: { _ in }).hasPrefix("service_pending:"), "not running")
    expect(stopped.steps.isEmpty, "nothing is stopped when there is no service")
}

test("An old, missing or half-replaced location process is not taken for a refresh") {
    for next: Set<String> in [["10"], [], ["10", "20"]] {
        let service = MockLocationService()
        service.next = next
        var waited: TimeInterval = 0
        let result = LocationServiceRefresh.run(service, preferences: MockPreferences(), timeout: 2, wait: { waited += $0 })
        expect(result.hasPrefix("service_pending:") && waited < 4, "times out")
    }
}

test("Settings that did not survive the refresh are not reported as active") {
    let p = MockPreferences(), service = MockLocationService()
    p.data = simulated(1, 2)
    service.onRestart = { p.data = emptySnapshot() }
    expect(LocationServiceRefresh.run(service, preferences: p, wait: { _ in }).hasPrefix("service_pending:"), "mismatch noticed")
}

test("An unreadable country file is reported instead of being replaced by the older backup") {
    let original = sampleCountryCacheData()
    let store = MockCountryStore(original), backups = MockRawBackups()
    let engine = CountryCacheEngine(store, backups)
    _ = try engine.apply(countryCode: "US")
    let newer = Data("a newer format".utf8), writes = store.writes
    store.bytes = newer
    expectFailure { _ = try engine.apply(countryCode: "JP") }
    expect(store.bytes == newer && store.writes == writes, "file untouched")
    expect(backups.files[CountryCacheEngine.backupName] == original, "backup kept")
}

test("Restoring only the country code does not claim the location was restored") {
    let (_, _, locEngine) = fixtures()
    let cEngine = CountryCacheEngine(MockCountryStore(sampleCountryCacheData()), MockRawBackups())
    _ = try cEngine.apply(countryCode: "US")
    expect(try HelperCoordinator.runRestore(locationEngine: locEngine, countryEngine: cEngine) == "nothing|country_restored", "says so")
}

test("Only the expected system program may be stopped") {
    let own = String(getpid())
    expectFailure { try SystemService(path: "/usr/libexec/locationd", user: "_locationd").terminate([own]) }
    expect(SystemService.executablePath(own)?.isEmpty == false && SystemService.executablePath("1") == nil && SystemService.executablePath("x") == nil, "paths")
}

test("Coordinates are written with every digit") {
    expect(try preferenceArguments(Pref(kind: "float", value: "139.7671234567")) == ["<real>139.7671234567</real>"], "full number")
    expect(try preferenceArguments(Pref(kind: "integer", value: "3")) == ["-int", "3"], "other kinds unchanged")
    for bad in ["1</real><string>x", "nan", ""] { expectFailure { _ = try preferenceArguments(Pref(kind: "float", value: bad)) } }
}

test("Country and location services are refreshed only when their settings changed") {
    func run(_ result: String, _ change: (MockLocationService, MockLocationService) -> Void = { _, _ in }) -> (String, [String], [String]) {
        let country = MockLocationService(), location = MockLocationService()
        change(country, location)
        let p = MockPreferences()
        p.data = result.hasPrefix("applied") ? simulated(1, 2) : emptySnapshot()
        let text = HelperCoordinator.refreshServices(after: result, target: p.data, country: country, location: location, preferences: p, wait: { _ in })
        return (text, country.steps, location.steps)
    }
    let both = run("applied|country_applied:US")
    expect(both.0 == "applied|country_applied:US|country_refreshed|service_refreshed" && both.1 == ["restart"], "both")
    let gps = run("applied")
    expect(gps.0 == "applied|service_refreshed" && gps.1.isEmpty, "location only")
    let country = run("nothing|country_restored")
    expect(country.0 == "nothing|country_restored|country_refreshed" && country.2.isEmpty, "country only")
    let none = run("nothing")
    expect(none.0 == "nothing" && none.1.isEmpty && none.2.isEmpty, "nothing changed")
    let failed = run("applied|country_error:x")
    expect(failed.0 == "applied|country_error:x|service_refreshed" && failed.1.isEmpty, "failed country change")
    expect(run("applied|country_applied:US") { c, _ in c.failing = "restart" }.0.contains("|country_pending:"), "refused")
    expect(run("applied|country_applied:US") { c, _ in c.next = c.ids }.0.contains("|country_pending:"), "still running")
    let idle = run("applied|country_applied:US") { c, _ in c.ids = [] }
    expect(idle.0.contains("|country_refreshed|") && idle.1.isEmpty, "not running")
}

test("Settings that the system puts back are written again, and never called successful") {
    func run(_ result: String, _ wanted: Snapshot, comesBack times: Int) -> (String, MockPreferences, MockBackups) {
        let p = MockPreferences(), b = MockBackups(), location = MockLocationService()
        p.data = wanted
        b.files["original.json"] = emptySnapshot()
        var left = times
        location.onRestart = {
            location.next = ["\(100 + left)"]
            if left > 0 { left -= 1; p.data = simulated(1, 2) }
        }
        let text = HelperCoordinator.refreshServices(
            after: result, target: wanted, country: MockLocationService(), location: location, preferences: p, backups: b, wait: { _ in }
        )
        return (text, p, b)
    }
    let normal = run("restored|country_restored", emptySnapshot(), comesBack: 0)
    expect(normal.0 == "restored|country_restored|country_refreshed|service_refreshed" && normal.2.files.isEmpty, "backup removed once confirmed")
    let once = run("restored", emptySnapshot(), comesBack: 1)
    expect(once.0 == "restored|service_refreshed" && equivalent(once.1.data, emptySnapshot()) && once.2.files.isEmpty, "written again")
    let always = run("restored|country_restored", emptySnapshot(), comesBack: 9)
    expect(always.0.hasPrefix("location_error:") && always.0.hasSuffix("|country_restored|country_refreshed"), "not called restored")
    expect(always.2.files["original.json"] != nil, "backup never left its place")
    expect(run("applied", simulated(3, 4), comesBack: 1).0 == "applied|service_refreshed", "applied again")
    let lost = run("applied|country_applied:US", simulated(3, 4), comesBack: 9)
    expect(lost.0 == "applied|country_applied:US|country_refreshed|service_lost" && lost.2.files["original.json"] != nil, "a restart would not help")
}

test("The original backup stays until the running service has accepted the restored values") {
    func restore(_ change: (MockLocationService) -> Void) -> (String, MockBackups) {
        let p = MockPreferences(), b = MockBackups(), location = MockLocationService()
        b.files["original.json"] = emptySnapshot()
        change(location)
        return (HelperCoordinator.refreshServices(
            after: "restored", target: emptySnapshot(), country: MockLocationService(), location: location, preferences: p, backups: b, wait: { _ in }
        ), b)
    }
    for failing in ["cache", "restart", "announce"] {
        let refused = restore { $0.failing = failing }
        expect(refused.0.hasPrefix("restored|service_pending:") && refused.1.files["original.json"] != nil, "\(failing) failed, backup kept")
    }
    let done = restore { _ in }
    expect(done.0 == "restored|service_refreshed" && done.1.files.isEmpty, "removed once accepted")
}

test("Settings changed before the refresh are compared with what was asked for") {
    for (result, wanted) in [("applied|country_applied:US", simulated(3, 4)), ("restored|country_restored", emptySnapshot())] {
        let p = MockPreferences(), b = MockBackups(), country = MockLocationService()
        p.data = wanted
        b.files["original.json"] = emptySnapshot()
        country.onRestart = { p.data = simulated(1, 2) } // older values come back while the country service is refreshed
        let text = HelperCoordinator.refreshServices(
            after: result, target: wanted, country: country, location: MockLocationService(), preferences: p, backups: b, wait: { _ in }
        )
        expect(equivalent(p.data, wanted) && text == result + "|country_refreshed|service_refreshed", "written again: \(result)")
    }
    let unknown = HelperCoordinator.refreshServices(
        after: "restored", target: nil, country: MockLocationService(), location: MockLocationService(), preferences: MockPreferences(), wait: { _ in }
    )
    expect(unknown.hasPrefix("location_error:"), "without the target nothing is confirmed")
}

test("The last digit that the system tool cannot print does not count as a difference") {
    // `defaults read` prints 16 significant digits, while a coordinate may need 17.
    expect(equivalent(simulated(89.123456789012345, 139.76712345678901), simulated(89.12345678901234, 139.767123456789)), "same place")
    expect(!equivalent(simulated(1, 2), simulated(1.000001, 2)), "the next visible digit is a difference")
}

test("A damaged location backup does not keep the country code locked") {
    let (_, b, locEngine) = fixtures()
    var broken = emptySnapshot()
    broken[domains[0]] = nil
    b.files["original.json"] = broken
    let original = sampleCountryCacheData(), store = MockCountryStore(original)
    let cEngine = CountryCacheEngine(store, MockRawBackups())
    _ = try cEngine.apply(countryCode: "US")
    let result = try HelperCoordinator.runRestore(locationEngine: locEngine, countryEngine: cEngine, keepLocationBackup: true)
    expect(result.hasPrefix("location_error:") && result.hasSuffix("|country_restored") && store.bytes == original, "restored on its own")
}

print(String(passed) + " tests passed. No system preferences were accessed.")
