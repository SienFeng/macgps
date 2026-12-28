import CoreGraphics
import Foundation
import ImageIO

var passed = 0
func expect(_ condition: Bool, _ message: String) {
    if !condition {
        fputs("FAIL: " + message + "\n", stderr)
        exit(1)
    }
}

func test(_ name: String, _ body: () -> Void) {
    body()
    passed += 1
    print("PASS: " + name)
}

test("Initial status reflects applied, restored, changed, and empty history") {
    let p = LocationPoint(lat: 10, lon: 20, name: "测试点")
    let applied = LocationUILogic.initialStatus(for: p, lastOperation: ["lat": 10.0, "lon": 20.0, "action": "applied"])
    expect(applied.title.hasPrefix("上次操作：已应用"), "applied status should describe history")

    let moved = LocationUILogic.initialStatus(for: LocationPoint(lat: 11, lon: 20, name: "其他"), lastOperation: ["lat": 10.0, "lon": 20.0, "action": "applied"])
    expect(moved.title == "尚未应用", "moved point should show unapplied")

    let restored = LocationUILogic.initialStatus(for: p, lastOperation: ["action": "restored"])
    expect(restored.title == "上次操作：已恢复定位", "restored status")

    let fresh = LocationUILogic.initialStatus(for: p, lastOperation: nil)
    expect(fresh.title == "尚未应用", "fresh status")
}

test("Coordinate field validation rejects invalid or empty fields") {
    let base = LocationPoint(lat: 10, lon: 20, name: "测试点")
    expect(LocationUILogic.validateFields(latText: "999", lonText: "20", currentSelection: base) == nil, "lat > 90 rejected")
    expect(LocationUILogic.validateFields(latText: "10", lonText: "", currentSelection: base) == nil, "empty lon rejected")
    expect(LocationUILogic.validateFields(latText: "abc", lonText: "20", currentSelection: base) == nil, "non-numeric rejected")
}

test("Coordinate field validation matches displayed 6-decimal rounding and naming") {
    let base = LocationPoint(lat: 10, lon: 20, name: "测试点")
    let edited = LocationUILogic.validateFields(latText: "-35.1234567", lonText: "+122.25", currentSelection: base)
    expect(edited?.lat == -35.123457 && edited?.lon == 122.25 && edited?.name == "坐标选点", "6-decimal rounding & rename")

    let unchanged = LocationUILogic.validateFields(latText: "10.000000", lonText: "20.000000", currentSelection: base)
    expect(unchanged?.name == "测试点", "unchanged coordinates preserve name")

    let unicodeMinus = LocationUILogic.validateFields(latText: "−31.2", lonText: "＋１２１．５", currentSelection: base)
    expect(unicodeMinus?.lat == -31.2 && unicodeMinus?.lon == 121.5, "unicode minus & fullwidth digits accepted")
}

test("Local coordinate queries parse locally without remote search") {
    for text in ["＋３１．２，－１２１．５", "+31.2 −121.5", "31.2; -121.5", "31.2, -121.5"] {
        expect(LocationUILogic.classifySearchQuery(text) == .localCoordinate(lat: 31.2, lon: -121.5), "local coord failed: \(text)")
    }
}

test("Out-of-range and coordinate-shaped queries never reach remote place search") {
    expect(LocationUILogic.classifySearchQuery("91,0") == .outOfRangeCoordinate, "out-of-range pair blocked")
    expect(LocationUILogic.classifySearchQuery("10 20 30") == .malformedCoordinate, "3-number sequence blocked")
    expect(LocationUILogic.classifySearchQuery("37° 25′ N, 122° 5′ W") == .malformedCoordinate, "DMS coordinate blocked")
}

test("Legitimate place names route cleanly to search") {
    expect(LocationUILogic.classifySearchQuery("  北京市朝阳区  ") == .placeName("北京市朝阳区"), "place name trimmed & routed")
}

test("GCJ-02 <-> WGS-84 transform round-trips accurately and exempts HK/Macau/Taiwan/overseas") {
    // Beijing Tiananmen WGS-84
    let wLat = 39.908722, wLon = 116.397499
    let gcj = ChinaCoordinateTransform.wgs84ToGcj02(lat: wLat, lon: wLon)
    expect(abs(gcj.lat - wLat) > 0.0005 && abs(gcj.lon - wLon) > 0.003, "mainland China shifts")
    let back = ChinaCoordinateTransform.gcj02ToWgs84(lat: gcj.lat, lon: gcj.lon)
    expect(abs(back.lat - wLat) < 1e-7 && abs(back.lon - wLon) < 1e-7, "iterative inverse accurate")

    // Exempt regions: Hong Kong, Macau, Taiwan, Cupertino
    for (lat, lon) in [(22.3193, 114.1694), (22.1987, 113.5439), (25.0330, 121.5654), (37.335556, -122.009167)] {
        let out = ChinaCoordinateTransform.gcj02ToWgs84(lat: lat, lon: lon)
        expect(out.lat == lat && out.lon == lon, "non-mainland coord unchanged: \(lat), \(lon)")
    }
}

test("Amap, Apple Maps, and Google Maps share links parse directly or request short-link resolution") {
    // 1. Direct Amap URI link (lon,lat GCJ-02 -> WGS-84)
    let amapURI = "https://uri.amap.com/marker?position=116.403874,39.914885&name=%E5%A4%A9%E5%AE%89%E9%97%A8"
    if case .mapLink(.parsed(let p, let converted, let source)) = LocationUILogic.classifySearchQuery(amapURI) {
        expect(converted && source == "高德地图" && p.name == "天安门", "Amap URI metadata")
        expect(abs(p.lat - 39.9134) < 0.002 && abs(p.lon - 116.3976) < 0.002, "Amap URI converted to WGS-84")
    } else {
        expect(false, "Amap URI should parse directly")
    }

    // 2. Amap wb redirect format p=poiid,lat,lon,name
    let amapWB = "https://wb.amap.com/?p=B00155L3N2,31.239703,121.499763,%E4%B8%9C%E6%96%B9%E6%98%8E%E7%8F%A0"
    if case .mapLink(.parsed(let p, let converted, _)) = LocationUILogic.classifySearchQuery(amapWB) {
        expect(converted && p.name == "东方明珠" && p.lat > 31.23 && p.lon < 121.50, "Amap wb format parsed")
    } else {
        expect(false, "Amap wb format should parse")
    }

    // 3. Pasted WeChat/Amap short link snippet extracts name and requests resolution
    let snippet = "我在高德地图上发现了这个地点：上海外滩 https://surl.amap.com/abc123XY"
    if case .mapLink(.needsRedirectResolution(let url, let fallbackName)) = LocationUILogic.classifySearchQuery(snippet) {
        expect(url.absoluteString == "https://surl.amap.com/abc123XY" && fallbackName == "上海外滩", "short link & prefix name extracted")
    } else {
        expect(false, "Amap short link should request redirect resolution")
    }

    // 4. HTML fallback extraction from Amap page
    let fakeHTML = #"{"name":"西湖景区","location":"120.155070,30.274085"}"#
    if case .parsed(let p, let converted, _) = MapShareLinkParser.parseResolvedAmap(
        finalURL: URL(string: "https://m.amap.com/detail/index/poiid=B001")!,
        htmlBody: fakeHTML,
        fallbackName: nil
    ) {
        expect(converted && p.name == "西湖景区" && p.lat > 30.2 && p.lon > 120.1, "HTML fallback parsed")
    } else {
        expect(false, "HTML fallback should parse")
    }

    // 5. Apple Maps & Google Maps direct links (no GCJ-02 shift)
    if case .mapLink(.parsed(let p, let converted, let source)) = LocationUILogic.classifySearchQuery("https://maps.apple.com/?ll=37.335556,-122.009167&q=Apple%20Park") {
        expect(!converted && source == "Apple 地图" && p.name == "Apple Park" && p.lat == 37.335556, "Apple Maps link parsed")
    } else {
        expect(false, "Apple Maps link should parse")
    }
    if case .mapLink(.parsed(let p, let converted, let source)) = LocationUILogic.classifySearchQuery("https://www.google.com/maps/@35.681236,139.767125,15z") {
        expect(!converted && source == "Google 地图" && p.lat == 35.681236 && p.lon == 139.767125, "Google Maps link parsed")
    } else {
        expect(false, "Google Maps link should parse")
    }
}

test("Google links in mainland China are moved from the shifted street map to the real place") {
    func parse(_ link: String) -> (point: LocationPoint, converted: Bool)? {
        guard case .mapLink(.parsed(let point, let converted, "Google 地图")) = LocationUILogic.classifySearchQuery(link) else { return nil }
        return (point, converted)
    }
    let tower = LocationPoint(lat: 31.2419464, lon: 121.4952604, name: "") // OpenStreetMap, WGS-84
    let place = parse("https://www.google.com/maps/place/x/@31.2396,121.4971,17z/data=!3m1!4b1!4m6!3m5!1s0x0!8m2!3d31.239752!4d121.499588")
    expect(place?.converted == true && PostRestartCheck.distance(tower, lat: place!.point.lat, lon: place!.point.lon) < 60, "a place was 480 metres off")
    expect(parse("https://www.google.com/maps/@31.239752,121.499588,17z")?.point == place?.point, "street map view")
    for unchanged in [
        "https://www.google.com/maps/@31.2419,121.4952,700m/data=!3m1!1e3", // satellite pictures are not shifted
        "https://maps.google.com/?q=31.2419,121.4952",                      // usually a GPS reading sent by another app
        "https://www.google.com/maps/place/x/data=!3d35.658581!4d139.745433", "https://www.google.com/maps/@22.2793,114.1628,15z",
    ] { expect(parse(unchanged)?.converted == false, unchanged) }
}

test("Restart status codes map cleanly to initiated, cancelled, permission guidance, and fallback") {
    expect(LocationUILogic.restartOutcome(for: 0) == .initiated, "noErr initiates restart")
    expect(LocationUILogic.restartOutcome(for: -128) == .cancelled, "user cancel handled")
    if case .failure(let msg) = LocationUILogic.restartOutcome(for: -1743) {
        expect(msg.contains("自动化") && msg.contains("重新启动"), "permission error provides manual fallback")
    } else {
        expect(false, "-1743 should report permission failure")
    }
    if case .failure(let msg) = LocationUILogic.restartOutcome(for: -600) {
        expect(msg.contains("-600") && msg.contains("重新启动"), "unknown error includes code and fallback")
    } else {
        expect(false, "-600 should report failure")
    }
}

test("Saved places support favorites, custom name on favorite, rename, map pin toggles, legacy migration, and never evict favorites") {
    let legacy = SavedPlace.fromDictionary(["lat": 31.2304, "lon": 121.4737, "name": "上海"])
    expect(legacy != nil && legacy?.isFavorite == false && legacy?.showPin == false, "legacy recent migrates cleanly")

    var places: [SavedPlace] = []
    let (afterFav, favItem) = LocationUILogic.toggleFavorite(in: places, for: LocationPoint(lat: 35.68, lon: 139.76, name: "地图选点"), customName: "东京")
    places = afterFav
    expect(places.count == 1 && favItem.isFavorite && favItem.showPin && favItem.name == "东京", "favoriting creates pinned named favorite")

    let (renamed, renamedItem) = LocationUILogic.renamePlace(in: places, id: favItem.id, newName: "  东京办公室  ")
    places = renamed
    expect(renamedItem?.name == "东京办公室", "rename trims whitespace")

    let (emptyRename, emptyItem) = LocationUILogic.renamePlace(in: places, id: favItem.id, newName: "   ")
    expect(emptyItem == nil && emptyRename.first?.name == "东京办公室", "blank rename rejected")

    places = LocationUILogic.togglePin(in: places, id: favItem.id)
    expect(places.first?.showPin == false && places.first?.isFavorite == true, "pin toggles independently")

    for i in 1...10 {
        places = LocationUILogic.mergeSavedPlace(places, inserting: LocationPoint(lat: Double(i), lon: Double(i), name: "临时点\(i)"))
    }
    expect(places.first?.name == "东京办公室" && places.first?.isFavorite == true, "favorite sorted first and never evicted")
    expect(places.filter { !$0.isFavorite && !$0.showPin }.count == 6, "ordinary recents capped at 6")

    places = LocationUILogic.removePlace(in: places, id: favItem.id)
    expect(!places.contains { $0.id == favItem.id }, "delete removes by id")
}

test("Map provider catalog resolves tiles, subdomains, dark variants, TMS {-y}, and WGS-84/GCJ-02 display coordinates") {
    expect(MapProviderCatalog.builtInProviders.count >= 8, "built-in catalog offers rich providers")
    expect(MapProviderCatalog.defaultProvider.id == .googleSatellite, "default map provider is Google satellite")
    expect(MapProviderCatalog.resolveStored(providerIDRaw: nil, customDict: nil).provider.id == .googleSatellite, "unset stored provider falls back to Google satellite")
    expect(MapProviderCatalog.resolveStored(providerIDRaw: "google_standard", customDict: nil).provider.id == .googleStandard, "an explicitly saved Google street choice is kept")
    expect(MapProviderCatalog.resolveStored(providerIDRaw: "amap_standard", customDict: nil).provider.id == .amapStandard, "an explicitly saved Amap choice is kept")
    let amap = MapProviderCatalog.provider(for: .amapStandard, customConfig: nil)
    expect(amap.usesTileOverlay && amap.coordinateSystem == .gcj02, "Amap uses GCJ-02 tile overlay")

    if case .tileOverlay(let spec) = amap.kind {
        let u = spec.resolvedURL(x: 13520, y: 6201, z: 14, isDark: false)
        expect(u != nil && u!.absoluteString.contains("webrd0") && u!.absoluteString.contains("x=13520&y=6201&z=14"), "Amap URL expanded")
    } else {
        expect(false, "Amap must be tileOverlay")
    }

    // Since 25 September 2026 CARTO only sends "API KEY REQUIRED" pictures to a client without a key.
    expect(MapProviderCatalog.resolveStored(providerIDRaw: "carto_voyager", customDict: nil).provider == MapProviderCatalog.defaultProvider, "a saved CARTO choice falls back to a map that works")
    expect(!MapProviderCatalog.builtInProviders.contains { if case .tileOverlay(let spec) = $0.kind { return spec.urlTemplate.contains("cartocdn") } else { return false } }, "CARTO is no longer offered")
    if case .success(let own) = CustomMapProviderConfig.validated(name: "CARTO", urlTemplate: "https://basemaps.cartocdn.com/rastertiles/voyager/{z}/{x}/{y}.png?key=aB3", subdomainsText: "", maxZoom: 19, coordinateSystem: .wgs84),
       case .tileOverlay(let spec) = MapProviderCatalog.customProvider(from: own).kind {
        expect(spec.resolvedURL(x: 1, y: 2, z: 3, isDark: true)?.absoluteString == "https://basemaps.cartocdn.com/rastertiles/voyager/3/1/2.png?key=aB3", "the address from its documentation, with an own key, is accepted as a custom source")
    } else {
        expect(false, "a template with a key is accepted")
    }

    let twoLooks = TileOverlaySpec(urlTemplate: "https://example.com/light/{z}/{x}/{y}.png", darkURLTemplate: "https://example.com/dark/{z}/{x}/{y}.png", subdomains: [], minZoom: 0, maxZoom: 18, coordinateSystem: .wgs84)
    expect(twoLooks.resolvedURL(x: 1, y: 2, z: 3, isDark: false)?.path == "/light/3/1/2.png" && twoLooks.resolvedURL(x: 1, y: 2, z: 3, isDark: true)?.path == "/dark/3/1/2.png", "light and dark tiles come from their own address")

    // GCJ-02 provider shifts Beijing display coord and round-trips back to WGS-84 accurately
    let wLat = 39.908722, wLon = 116.397499
    let display = amap.toDisplayCoordinate(lat: wLat, lon: wLon)
    expect(abs(display.lat - wLat) > 0.0005 && abs(display.lon - wLon) > 0.003, "GCJ-02 provider shifts mainland display coord")
    let back = amap.toWGS84Coordinate(lat: display.lat, lon: display.lon)
    expect(abs(back.lat - wLat) < 1e-7 && abs(back.lon - wLon) < 1e-7, "GCJ-02 provider inverse recovers WGS-84")

    // WGS-84 provider leaves coordinates untouched
    let osm = MapProviderCatalog.provider(for: .osmStandard, customConfig: nil)
    let osmDisp = osm.toDisplayCoordinate(lat: wLat, lon: wLon)
    expect(osmDisp.lat == wLat && osmDisp.lon == wLon, "OSM keeps WGS-84 untouched")

    // TMS {-y} placeholder math: at z=3, max index = 7, y=2 -> -y = 5
    let tmsSpec = TileOverlaySpec(urlTemplate: "https://example.com/{z}/{x}/{-y}.png", darkURLTemplate: nil, subdomains: [], minZoom: 0, maxZoom: 18, coordinateSystem: .wgs84)
    expect(tmsSpec.resolvedURL(x: 4, y: 2, z: 3, isDark: false)?.absoluteString == "https://example.com/3/4/5.png", "TMS {-y} flipped correctly")
}

test("Custom map provider config validates templates, subdomains, schemes, and persists cleanly") {
    if case .failure(let err) = CustomMapProviderConfig.validated(name: "", urlTemplate: "ftp://example.com/{z}/{x}/{y}.png", subdomainsText: "", maxZoom: 18, coordinateSystem: .wgs84) {
        expect(err == .invalidScheme, "non-http scheme rejected")
    } else { expect(false, "ftp should fail") }

    if case .failure(let err) = CustomMapProviderConfig.validated(name: "Test", urlTemplate: "https://example.com/{z}/{x}.png", subdomainsText: "", maxZoom: 18, coordinateSystem: .wgs84) {
        expect(err == .missingPlaceholders, "missing {y} rejected")
    } else { expect(false, "missing {y} should fail") }

    if case .failure(let err) = CustomMapProviderConfig.validated(name: "Test", urlTemplate: "https://{s}.example.com/{z}/{x}/{y}.png", subdomainsText: "  ", maxZoom: 18, coordinateSystem: .wgs84) {
        expect(err == .missingSubdomains, "missing subdomains for {s} rejected")
    } else { expect(false, "missing subdomains should fail") }

    if case .success(let cfg) = CustomMapProviderConfig.validated(name: "  我的瓦片  ", urlTemplate: "https://{s}.tiles.example.com/{z}/{x}/{y}.png", subdomainsText: "a, b，c", maxZoom: 99, coordinateSystem: .gcj02) {
        expect(cfg.name == "我的瓦片" && cfg.subdomains == ["a", "b", "c"] && cfg.maxZoom == 22 && cfg.coordinateSystem == .gcj02, "valid custom config normalized")
        let roundTrip = CustomMapProviderConfig.fromDictionary(cfg.toDictionary())
        expect(roundTrip == cfg, "custom config dictionary round-trip")
        let resolved = MapProviderCatalog.resolveStored(providerIDRaw: MapProviderID.custom.rawValue, customDict: cfg.toDictionary())
        expect(resolved.provider.id == .custom && resolved.provider.name == "我的瓦片" && resolved.provider.coordinateSystem == .gcj02, "stored custom provider resolved")
    } else {
        expect(false, "valid custom config should succeed")
    }
}

test("Suggestions match saved places without regard to case, accents or width") {
    func place(_ id: String, _ name: String) -> SavedPlace { SavedPlace(id: id, lat: 1, lon: 1, name: name, isFavorite: false, showPin: false) }
    let places = [place("1", "San José · California"), place("2", "圣何塞"), place("3", "东京")]
    expect(LocationUILogic.matchingPlaces(places, query: " san jose ").map(\.id) == ["1"], "accents and case")
    expect(LocationUILogic.matchingPlaces(places, query: "圣何").map(\.id) == ["2"], "part of a Chinese name")
    expect(LocationUILogic.matchingPlaces(places, query: "  ").isEmpty, "blank text matches nothing")
    expect(!LocationUILogic.nameMatches("无锡", query: "无锡学院"), "the city is not the school that was searched for")
    expect(LocationUILogic.nameMatches("江南大学（蠡湖校区）", query: " 江南大学 "), "a longer name still matches")
}

test("Nominatim parser and provider disclosure text work cleanly") {
    let json = #"[{"name":"天安门","display_name":"天安门, 东城区, 北京市, 中国","lat":"39.908722","lon":"116.397499"},{"name":"无效点","display_name":"Bad","lat":"999","lon":"0"}]"#
    let items = NominatimSearchParser.parse(data: Data(json.utf8), fallbackQuery: "天安门")
    expect(items.count == 1 && items[0].name == "天安门" && items[0].detail.contains("北京市") && abs(items[0].lat - 39.908722) < 1e-6, "Nominatim valid item parsed and invalid skipped")

    let appleText = LocationUILogic.disclosureText(mapProvider: MapProviderCatalog.provider(for: .appleStandard, customConfig: nil), searchEngine: .appleMaps)
    expect(appleText == LocationUILogic.privacyDisclosure, "Apple Maps keeps standard disclosure")

    let amapText = LocationUILogic.disclosureText(mapProvider: MapProviderCatalog.provider(for: .amapStandard, customConfig: nil), searchEngine: .nominatim)
    expect(amapText.contains("高德地图") && amapText.contains("已自动纠偏") && amapText.contains("OSM Nominatim"), "default Amap disclosure reflects active map & search")
}

test("v1.4 Beta country presets, coordinate fallback resolver, and helper response parser work accurately") {
    expect(CountryCodePreset.normalizedPreference(nil) == "AUTO", "nil defaults to AUTO")
    expect(CountryCodePreset.normalizedPreference(" jp ") == "JP", "lowercase trimmed")
    expect(CountryCodePreset.normalizedPreference("bad!") == "AUTO", "invalid falls back to AUTO")

    expect(CoordinateCountryResolver.resolve(preference: "JP", geocodedISO: "US", lat: 37.33, lon: -122.01) == "JP", "explicit preference wins")
    expect(CoordinateCountryResolver.resolve(preference: "AUTO", geocodedISO: "fr", lat: 37.33, lon: -122.01) == "FR", "geocoded ISO wins in AUTO")
    expect(CoordinateCountryResolver.resolve(preference: "AUTO", geocodedISO: nil, lat: 37.335556, lon: -122.009167) == "US", "Apple Park fallback -> US")
    expect(CoordinateCountryResolver.resolve(preference: "AUTO", geocodedISO: nil, lat: 35.6812, lon: 139.7671) == "JP", "Tokyo fallback -> JP")
    expect(CoordinateCountryResolver.resolve(preference: "AUTO", geocodedISO: nil, lat: 22.3193, lon: 114.1694) == "HK", "Hong Kong fallback -> HK")
    expect(CoordinateCountryResolver.resolve(preference: "AUTO", geocodedISO: nil, lat: 25.0330, lon: 121.5654) == "TW", "Taipei fallback -> TW")
    expect(CoordinateCountryResolver.resolve(preference: "AUTO", geocodedISO: nil, lat: 51.5074, lon: -0.1278) == "GB", "London fallback -> GB")
    expect(CoordinateCountryResolver.resolve(preference: "AUTO", geocodedISO: nil, lat: 39.9087, lon: 116.3975) == "CN", "Beijing fallback -> CN")

    expect(HelperResponseParser.parse("applied") == ParsedHelperOutcome(baseAction: "applied", country: .none), "plain applied")
    expect(HelperResponseParser.parse("applied|country_applied:US") == ParsedHelperOutcome(baseAction: "applied", country: .applied("US")), "applied with country")
    expect(HelperResponseParser.parse("applied|country_restored") == ParsedHelperOutcome(baseAction: "applied", country: .restored), "applied with country restored")
    expect(HelperResponseParser.parse("applied|country_skipped_missing") == ParsedHelperOutcome(baseAction: "applied", country: .skippedMissing), "applied skipped missing")
    expect(HelperResponseParser.parse("applied|country_error:权限受限") == ParsedHelperOutcome(baseAction: "applied", country: .error("权限受限")), "applied with country error")
    expect(HelperResponseParser.parse("restored|country_restored") == ParsedHelperOutcome(baseAction: "restored", country: .restored), "restored both")
    expect(HelperResponseParser.parse("nothing") == ParsedHelperOutcome(baseAction: "nothing", country: .none), "nothing")
    expect(HelperResponseParser.parse("unexpected") == nil, "invalid response rejected")
}

test("v1.4 Beta diagnostics parser and advice generator handle locales, GeoServices store, and Wi-Fi CN override") {
    expect(RegionDiagnosticsReader.extractRegionCode(from: "en_US") == "US", "en_US -> US")
    expect(RegionDiagnosticsReader.extractRegionCode(from: "zh_CN@rg=uszzzz") == "US", "region override -> US")
    expect(RegionDiagnosticsReader.extractRegionCode(from: "zh_CN") == "CN", "zh_CN -> CN")

    let geoPlist: [String: Any] = ["DeviceCountryCodeSourced": ["cc": "CN"]]
    let geoData = try! PropertyListSerialization.data(fromPropertyList: geoPlist, format: .binary, options: 0)
    expect(RegionDiagnosticsReader.parseGeoServicesDirectStore(geoData) == "CN", "GeoServices store parsed")

    let blockedSnap = RegionDiagnosticsSnapshot(
        localeIdentifier: "zh_CN",
        systemRegionCode: "CN",
        pepGcc: "CN",
        countrydCombined: ["CN"],
        countrydWiFi: ["CN"],
        countrydGeoIP: ["US"],
        countrydLocked: false,
        countrydPresent: true,
        geoServicesCountryCode: "CN"
    )
    let blockedAdvice = RegionDiagnosticsReader.adviceText(for: blockedSnap)
    expect(blockedAdvice.contains("Wi-Fi") && blockedAdvice.contains("pep/gcc") && blockedAdvice.contains("Apple News") && blockedAdvice.contains("高德"), "all 4 warnings surfaced")

    let readySnap = RegionDiagnosticsSnapshot(
        localeIdentifier: "en_US",
        systemRegionCode: "US",
        pepGcc: "US",
        countrydCombined: ["US"],
        countrydWiFi: ["US"],
        countrydGeoIP: ["US"],
        countrydLocked: true,
        countrydPresent: true,
        geoServicesCountryCode: "US",
        tileGroupStatus: .international,
        mapsTileReachable: true,
        siriReachable: true,
        proxyMode: .tunActive,
        osVersionString: "Version 26.2"
    )
    let readyAdvice = RegionDiagnosticsReader.adviceText(for: readySnap)
    expect(readyAdvice.contains("均已就绪"), "clean state reports ready")
}

test("v1.4.0-beta.2 pre-flight guard, proxy mode classifier, locale helper, tile group inspector, and report generator") {
    // AUTO skips locking CN when mainland China selected
    expect(CoordinateCountryResolver.effectiveSyncTarget(preference: "AUTO", geocodedISO: nil, lat: 39.9087, lon: 116.3975) == nil, "AUTO skips CN")
    expect(CoordinateCountryResolver.effectiveSyncTarget(preference: "AUTO", geocodedISO: nil, lat: 37.335556, lon: -122.009167) == "US", "AUTO syncs US")
    expect(CoordinateCountryResolver.effectiveSyncTarget(preference: "JP", geocodedISO: "CN", lat: 39.9087, lon: 116.3975) == "JP", "explicit override honored")

    // Proxy mode classification
    expect(ProxyModeClassifier.classify(httpEnabled: true, httpsEnabled: true, socksEnabled: false, pacEnabled: false, activeIPv4UtunCount: 0) == .systemProxyOnly, "HTTP without utun -> systemProxyOnly")
    expect(ProxyModeClassifier.classify(httpEnabled: false, httpsEnabled: false, socksEnabled: false, pacEnabled: false, activeIPv4UtunCount: 1) == .tunActive, "utun only -> tunActive")
    expect(ProxyModeClassifier.classify(httpEnabled: true, httpsEnabled: true, socksEnabled: false, pacEnabled: false, activeIPv4UtunCount: 1) == .tunAndSystemProxy, "HTTP + utun -> tunAndSystemProxy")
    expect(ProxyModeClassifier.classify(httpEnabled: false, httpsEnabled: false, socksEnabled: false, pacEnabled: false, activeIPv4UtunCount: 0) == .directOrRouter, "neither -> directOrRouter")

    // Locale helper preserves UI language while switching region
    expect(RegionLocaleHelper.targetLocale(currentLocale: "zh_CN", targetRegion: "US") == "zh-Hans_US", "zh_CN -> zh-Hans_US")
    expect(RegionLocaleHelper.targetLocale(currentLocale: "zh-Hans_CN", targetRegion: "US") == "zh-Hans_US", "zh-Hans_CN -> zh-Hans_US")
    expect(RegionLocaleHelper.targetLocale(currentLocale: "zh_TW", targetRegion: "US") == "zh-Hant_US", "zh_TW -> zh-Hant_US")
    expect(RegionLocaleHelper.targetLocale(currentLocale: "zh_CN@rg=jpzzzz", targetRegion: "US") == "zh-Hans_US", "strips @rg suffix")
    expect(RegionLocaleHelper.targetLocale(currentLocale: "en_CN", targetRegion: "gb") == "en_GB", "en_CN -> en_GB")
    expect(RegionLocaleHelper.proxyRulesSnippet.contains("ls.apple.com") && RegionLocaleHelper.proxyRulesSnippet.contains("guzzoni.apple.com"), "proxy rules include maps & Siri")

    // ActiveTileGroup inspection
    expect(RegionDiagnosticsReader.inspectActiveTileGroup(data: nil) == .missing, "nil -> missing")
    expect(RegionDiagnosticsReader.inspectActiveTileGroup(data: Data("https://gspe19-cn-ssl.ls.apple.com/tile".utf8)) == .chinaAutoNavi, "CN tile detected")
    expect(RegionDiagnosticsReader.inspectActiveTileGroup(data: Data("https://gspe19-ssl.ls.apple.com/tile.vf".utf8)) == .international, "International tile detected")
    // The international manifest also names autonavi as a reverse-geocoding provider; that alone is not the China map.
    expect(RegionDiagnosticsReader.inspectActiveTileGroup(data: Data("https://gspe19-ssl.ls.apple.com/tile.vf apple revgeo autonavi revgeo".utf8)) == .international, "autonavi provider name alone is not the CN map")
    expect(RegionDiagnosticsReader.inspectActiveTileGroup(data: Data("https://gspe19-ssl.ls.apple.com/a https://gspe21-cn-ssl.ls.apple.com/b".utf8)) == .chinaAutoNavi, "any CN tile host still wins")
    expect(RegionDiagnosticsReader.inspectActiveTileGroup(data: Data("autonavi".utf8)) == .chinaAutoNavi, "autonavi without international hosts stays CN")

    // Pre-flight guard prevents black-grid maps
    let safeProbes = NetworkProbeResults(pepGcc: "US", mapsTileReachable: true, siriReachable: true, proxyMode: .tunActive)
    expect(RegionDiagnosticsReader.assessPreflight(targetCountry: "US", probes: safeProbes) == .safe, "healthy probes pass preflight")

    let httpOnlyProbes = NetworkProbeResults(pepGcc: "US", mapsTileReachable: true, siriReachable: false, proxyMode: .systemProxyOnly)
    if case .risky(let reasons) = RegionDiagnosticsReader.assessPreflight(targetCountry: "US", probes: httpOnlyProbes) {
        expect(reasons.contains { $0.contains("TUN") }, "warns about HTTP-only proxy without TUN")
    } else {
        expect(false, "HTTP-only proxy should trigger preflight warning")
    }

    let blockedMapsProbes = NetworkProbeResults(pepGcc: "CN", mapsTileReachable: false, siriReachable: false, proxyMode: .directOrRouter)
    if case .risky(let reasons) = RegionDiagnosticsReader.assessPreflight(targetCountry: "US", probes: blockedMapsProbes) {
        expect(reasons.count >= 2 && reasons.contains { $0.contains("黑格") }, "warns about CN exit & unreachable international maps")
    } else {
        expect(false, "unreachable maps should trigger preflight warning")
    }

    // Diagnostic report formatting
    let report = RegionDiagnosticsReader.diagnosticReportText(
        for: RegionDiagnosticsSnapshot(
            localeIdentifier: "zh-Hans_US",
            systemRegionCode: "US",
            pepGcc: "US",
            countrydCombined: ["US"],
            countrydWiFi: ["US"],
            countrydGeoIP: ["US"],
            countrydLocked: true,
            countrydPresent: true,
            geoServicesCountryCode: "US",
            tileGroupStatus: .international,
            mapsTileReachable: true,
            siriReachable: true,
            pccRelayReachable: true,
            fakeIPDetected: false,
            proxyMode: .directOrRouter,
            osVersionString: "Version 26.2"
        ),
        appVersion: "1.4.0-beta.3",
        architecture: "Apple Silicon (arm64)"
    )
    expect(report.contains("1.4.0-beta.3") && report.contains("International") && report.contains("PCC Relay (apple-relay): OK"), "diagnostic report complete")
}

test("v1.4.0-beta.3 Fake-IP detection, PCC relay diagnostics, and complete Siri/PCC proxy rules") {
    expect(ProxyModeClassifier.isFakeIPv4("198.18.0.1"), "198.18.x.x is Fake-IP")
    expect(ProxyModeClassifier.isFakeIPv4("198.19.255.254"), "198.19.x.x is Fake-IP")
    expect(!ProxyModeClassifier.isFakeIPv4("198.20.0.1"), "198.20.x.x is not Fake-IP")
    expect(!ProxyModeClassifier.isFakeIPv4("17.248.171.55"), "Apple IP is not Fake-IP")
    expect(!ProxyModeClassifier.isFakeIPv4("invalid"), "malformed IP rejected")

    let rules = RegionLocaleHelper.proxyRulesSnippet
    expect(rules.contains("cp4.cloudflare.com") && rules.contains("mask.icloud.com") && rules.contains("apple-relay.mask.apple-dns.net"), "PCC & OHTTP domains included")
    expect(rules.contains("PROCESS-NAME,assistantd") && rules.contains("BlackPowderInferenceExtension") && rules.contains("fake-ip-filter"), "Clash process rules & fake-ip-filter included")

    let pccFailSnap = RegionDiagnosticsSnapshot(
        localeIdentifier: "en_US",
        systemRegionCode: "US",
        pepGcc: "US",
        countrydCombined: ["US"],
        countrydWiFi: ["US"],
        countrydGeoIP: ["US"],
        countrydLocked: true,
        countrydPresent: true,
        geoServicesCountryCode: "US",
        tileGroupStatus: .international,
        mapsTileReachable: true,
        siriReachable: true,
        pccRelayReachable: false,
        fakeIPDetected: true,
        proxyMode: .tunActive,
        osVersionString: "Version 26.2"
    )
    let pccAdvice = RegionDiagnosticsReader.adviceText(for: pccFailSnap)
    expect(pccAdvice.contains("apple-relay") && pccAdvice.contains("Fake-IP") && pccAdvice.contains("UDP"), "PCC failure and Fake-IP warnings surfaced")
}

test("v1.4.0-beta.4 polygon mainland China boundary excludes HK/Macau/TW/KR/JP/neighbors and keeps Shenzhen/Zhuhai in mainland") {
    let mainlandPoints: [(String, Double, Double)] = [
        ("Shenzhen Futian", 22.543, 114.058),
        ("Shenzhen Nanshan", 22.533, 113.930),
        ("Shenzhen Luohu", 22.548, 114.131),
        ("Shenzhen Baoan", 22.555, 113.883),
        ("Zhuhai Gongbei", 22.220, 113.550),
        ("Haikou Hainan", 20.044, 110.199),
        ("Beijing", 39.9087, 116.3975),
        ("Shanghai", 31.2304, 121.4737),
        ("Shenyang", 41.8057, 123.4315),
    ]
    for (label, lat, lon) in mainlandPoints {
        expect(ChinaCoordinateTransform.isInMainlandChina(lat: lat, lon: lon), "\(label) must be in mainland China")
        let shifted = ChinaCoordinateTransform.wgs84ToGcj02(lat: lat, lon: lon)
        expect(abs(shifted.lat - lat) > 0.0002 || abs(shifted.lon - lon) > 0.0002, "\(label) must apply GCJ-02 shift")
    }

    let nonMainlandPoints: [(String, Double, Double)] = [
        ("HK Tsim Sha Tsui", 22.297, 114.172),
        ("HK Central", 22.281, 114.158),
        ("Macau Peninsula", 22.1987, 113.5439),
        ("Taipei", 25.0330, 121.5654),
        ("Seoul", 37.5665, 126.9780),
        ("Busan", 35.1796, 129.0756),
        ("Fukuoka", 33.5902, 130.4017),
        ("Okinawa Naha", 26.2124, 127.6809),
        ("Tokyo", 35.6812, 139.7671),
        ("Pyongyang", 39.0392, 125.7625),
        ("Ulaanbaatar", 47.9184, 106.9177),
        ("Hanoi", 21.0285, 105.8542),
    ]
    for (label, lat, lon) in nonMainlandPoints {
        expect(!ChinaCoordinateTransform.isInMainlandChina(lat: lat, lon: lon), "\(label) must NOT be in mainland China")
        let unchanged = ChinaCoordinateTransform.wgs84ToGcj02(lat: lat, lon: lon)
        expect(unchanged.lat == lat && unchanged.lon == lon, "\(label) must NOT be GCJ-02 shifted")
    }
}

test("v1.4.0-beta.4 AUTO country fallback separates KR/JP/CN/HK/CA/US/GB/DE and returns nil/unknown for unmatched regions") {
    expect(CoordinateCountryResolver.fallbackCountryCode(lat: 37.5665, lon: 126.9780) == "KR", "Seoul -> KR (not JP)")
    expect(CoordinateCountryResolver.fallbackCountryCode(lat: 35.1796, lon: 129.0756) == "KR", "Busan -> KR")
    expect(CoordinateCountryResolver.fallbackCountryCode(lat: 35.6812, lon: 139.7671) == "JP", "Tokyo -> JP")
    expect(CoordinateCountryResolver.fallbackCountryCode(lat: 34.6937, lon: 135.5023) == "JP", "Osaka -> JP")
    expect(CoordinateCountryResolver.fallbackCountryCode(lat: 41.8057, lon: 123.4315) == "CN", "Shenyang -> CN (not JP)")
    expect(CoordinateCountryResolver.fallbackCountryCode(lat: 22.543, lon: 114.058) == "CN", "Shenzhen Futian -> CN (not HK)")
    expect(CoordinateCountryResolver.fallbackCountryCode(lat: 22.297, lon: 114.172) == "HK", "HK Tsim Sha Tsui -> HK")
    expect(CoordinateCountryResolver.fallbackCountryCode(lat: 43.6532, lon: -79.3832) == "CA", "Toronto -> CA (not US)")
    expect(CoordinateCountryResolver.fallbackCountryCode(lat: 45.5017, lon: -73.5673) == "CA", "Montreal -> CA (not US)")
    expect(CoordinateCountryResolver.fallbackCountryCode(lat: 49.2827, lon: -123.1207) == "CA", "Vancouver -> CA (not US)")
    expect(CoordinateCountryResolver.fallbackCountryCode(lat: 37.335556, lon: -122.009167) == "US", "Apple Park -> US")
    expect(CoordinateCountryResolver.fallbackCountryCode(lat: 40.7128, lon: -74.0060) == "US", "New York -> US")
    expect(CoordinateCountryResolver.fallbackCountryCode(lat: 51.5074, lon: -0.1278) == "GB", "London -> GB")
    expect(CoordinateCountryResolver.fallbackCountryCode(lat: 53.3498, lon: -6.2603) == nil, "Dublin -> nil (not GB)")
    expect(CoordinateCountryResolver.fallbackCountryCode(lat: 52.5200, lon: 13.4050) == "DE", "Berlin -> DE")
    expect(CoordinateCountryResolver.fallbackCountryCode(lat: 47.3769, lon: 8.5417) == nil, "Zurich -> nil (not DE)")
    expect(CoordinateCountryResolver.fallbackCountryCode(lat: 50.0755, lon: 14.4378) == nil, "Prague -> nil (not DE)")
    expect(CoordinateCountryResolver.fallbackCountryCode(lat: 0.0, lon: -30.0) == nil, "Atlantic Ocean -> nil (not US)")
    expect(CoordinateCountryResolver.fallbackCountryCode(lat: -23.5505, lon: -46.6333) == nil, "Sao Paulo -> nil (not US)")

    expect(CoordinateCountryResolver.evaluateSyncTarget(preference: "AUTO", geocodedISO: nil, lat: 22.543, lon: 114.058) == .skipMainlandChina, "Shenzhen skips country lock")
    expect(CoordinateCountryResolver.evaluateSyncTarget(preference: "AUTO", geocodedISO: nil, lat: 22.297, lon: 114.172) == .sync("HK"), "HK syncs HK")
    expect(CoordinateCountryResolver.evaluateSyncTarget(preference: "AUTO", geocodedISO: nil, lat: 0.0, lon: -30.0) == .unknown, "Ocean returns unknown")
    expect(CoordinateCountryResolver.evaluateSyncTarget(preference: "AUTO", geocodedISO: "BR", lat: -23.5505, lon: -46.6333) == .sync("BR"), "Geocoded ISO resolves Brazil")
}

test("v1.4.0-beta.4 helper partial-restore parsing, osascript error cleanup, and tightened proxy rules") {
    let partial = HelperResponseParser.parse("location_error:存在未管理的定位配置|country_restored")
    expect(partial == ParsedHelperOutcome(baseAction: "location_error", locationError: "存在未管理的定位配置", country: .restored), "parses location_error with country_restored")

    let nothingErr = HelperResponseParser.parse("nothing|country_error:解锁失败")
    expect(nothingErr == ParsedHelperOutcome(baseAction: "nothing", country: .error("解锁失败")), "parses nothing with country_error")

    let restoredErr = HelperResponseParser.parse("restored|country_error:权限不足")
    expect(restoredErr == ParsedHelperOutcome(baseAction: "restored", country: .error("权限不足")), "parses restored with country_error")

    let cleaned = LocationUILogic.cleanPrivilegedError("0:142: execution error: 定位组件完整性校验失败 (1)")
    expect(cleaned == "定位组件完整性校验失败", "strips osascript execution error prefix and exit code")

    let rules = RegionLocaleHelper.proxyRulesSnippet
    expect(!rules.contains("DOMAIN-KEYWORD,siri"), "removed overly broad DOMAIN-KEYWORD,siri")
    expect(rules.contains("DOMAIN-SUFFIX,siri.apple.com") && rules.contains("DOMAIN-SUFFIX,ls.apple.com"), "keeps targeted siri & ls.apple.com rules")
    expect(rules.contains("云上贵州"), "documents iCloud proxy caveat")
}

test("v1.4.0-beta.5 AI Agent troubleshooting prompt packages sanitized diagnostics, errors, preflight warnings, and safety boundaries") {
    let snap = RegionDiagnosticsSnapshot(
        localeIdentifier: "zh-Hans_US",
        systemRegionCode: "US",
        pepGcc: "US",
        countrydCombined: ["US"],
        countrydWiFi: ["US"],
        countrydGeoIP: ["US"],
        countrydLocked: true,
        countrydPresent: true,
        geoServicesCountryCode: "US",
        tileGroupStatus: .missing,
        mapsTileReachable: false,
        siriReachable: false,
        pccRelayReachable: false,
        fakeIPDetected: true,
        proxyMode: .systemProxyOnly,
        osVersionString: "Version 26.2"
    )
    let ctx = AITroubleshootingContext(
        appVersion: "1.4.0-beta.5",
        architecture: "Apple Silicon (arm64)",
        syncCountryEnabled: true,
        targetCountryPreference: "AUTO",
        resolvedTargetCountry: "US",
        lastOperationAction: "applied",
        recentErrorTitle: "定位已恢复 · 国家码解锁失败",
        recentErrorDetail: "无法解锁 countryCodeCache.plist",
        preflightWarnings: ["检测到仅开启了系统 HTTP/SOCKS 代理（未开 TUN / 增强模式）"]
    )
    let prompt = RegionDiagnosticsReader.aiAgentTroubleshootingPrompt(for: snap, context: ctx)
    expect(prompt.contains("1.4.0-beta.5") && prompt.contains("Apple Silicon (arm64)"), "includes version and arch")
    expect(prompt.contains("定位已恢复 · 国家码解锁失败") && prompt.contains("无法解锁 countryCodeCache.plist"), "includes recent error title & detail")
    expect(prompt.contains("未开 TUN / 增强模式"), "includes preflight warning")
    expect(prompt.contains("/var/db/mac-location-preferences-probe/") && prompt.contains("/private/var/db/com.apple.countryd/countryCodeCache.plist"), "includes MacGPS paths & backup safety rule")
    expect(prompt.contains("scutil --proxy") && prompt.contains("dig +short apple-relay.mask.apple-dns.net") && prompt.contains("ls -lO"), "includes safe read-only verification commands")
    expect(prompt.contains("严禁删除") && prompt.contains("With You"), "includes safety red lines")
    expect(prompt.contains("Fake-IP: detected") && prompt.contains("PCC Relay (apple-relay): FAIL"), "includes live probe snapshot")
    expect(prompt.contains("openai.com") && prompt.contains("SiriPreferenceExtension") && prompt.contains("发回给 MacGPS 开发者的环境汇总"), "includes ChatGPT extension checks & developer summary request")
}

test("v1.4.0-beta.6 Siri ChatGPT extension probe, advice, report, and OpenAI/SiriPreferenceExtension proxy rules") {
    let rules = RegionLocaleHelper.proxyRulesSnippet
    expect(rules.contains("DOMAIN-SUFFIX,openai.com,PROXY") && rules.contains("DOMAIN-SUFFIX,chatgpt.com,PROXY") && rules.contains("DOMAIN-SUFFIX,oaiusercontent.com,PROXY"), "includes ChatGPT extension OpenAI domains")
    expect(rules.contains("PROCESS-NAME,Siri,PROXY") && rules.contains("PROCESS-NAME,SiriPreferenceExtension,PROXY"), "includes Siri & SiriPreferenceExtension process rules")

    let gptBlockedSnap = RegionDiagnosticsSnapshot(
        localeIdentifier: "zh-Hans_US",
        systemRegionCode: "US",
        pepGcc: "US",
        countrydCombined: ["US"],
        countrydWiFi: ["US"],
        countrydGeoIP: ["US"],
        countrydLocked: true,
        countrydPresent: true,
        geoServicesCountryCode: "US",
        tileGroupStatus: .international,
        mapsTileReachable: true,
        siriReachable: true,
        pccRelayReachable: true,
        chatgptReachable: false,
        fakeIPDetected: false,
        proxyMode: .tunActive,
        osVersionString: "Version 26.2"
    )
    let advice = RegionDiagnosticsReader.adviceText(for: gptBlockedSnap)
    expect(advice.contains("ChatGPT") && advice.contains("api.openai.com") && advice.contains("SiriPreferenceExtension"), "surfaces ChatGPT extension advice")
    let report = RegionDiagnosticsReader.diagnosticReportText(for: gptBlockedSnap, appVersion: "1.4.0-beta.6", architecture: "Apple Silicon (arm64)")
    expect(report.contains("ChatGPT (openai): FAIL"), "diagnostic report prints ChatGPT probe status")
}

test("v1.4.0-beta.7 detects Surge dual TUN+SystemProxy, AMFI boot-args bypass, RegionSpoof language mismatch, and wloc/PCC prompt checks") {
    let dualProbes = NetworkProbeResults(pepGcc: "US", mapsTileReachable: true, siriReachable: true, pccRelayReachable: true, chatgptReachable: true, proxyMode: .tunAndSystemProxy)
    expect(RegionDiagnosticsReader.assessPreflight(targetCountry: "US", probes: dualProbes) == .safe, "TUN+SystemProxy does not block Maps preflight")

    let pccTrapSnap = RegionDiagnosticsSnapshot(
        localeIdentifier: "zh-Hans_US",
        systemRegionCode: "US",
        pepGcc: "US",
        countrydCombined: ["US"],
        countrydWiFi: ["US"],
        countrydGeoIP: ["US"],
        countrydLocked: true,
        countrydPresent: true,
        geoServicesCountryCode: "US",
        tileGroupStatus: .international,
        mapsTileReachable: true,
        siriReachable: false,
        pccRelayReachable: false,
        chatgptReachable: false,
        fakeIPDetected: false,
        proxyMode: .tunAndSystemProxy,
        osVersionString: "Version 27.3",
        amfiBypassDetected: true,
        hasRegionSpoofKext: true,
        primaryLanguage: "zh-Hans-CN"
    )
    let advice = RegionDiagnosticsReader.adviceText(for: pccTrapSnap)
    expect(advice.contains("amfi_get_out_of_my_way=1"), "warns on AMFI bypass boot-arg")
    expect(advice.contains("RegionSpoof.kext") && advice.contains("perapp-zh"), "warns on non-English global language with RegionSpoof")
    expect(advice.contains("Surge") && advice.contains("增强模式"), "warns on simultaneous TUN + System Proxy when PCC fails")
    expect(advice.contains("32001") && advice.contains("wloc"), "surfaces rate-limit and wloc MITM reminders")

    let report = RegionDiagnosticsReader.diagnosticReportText(for: pccTrapSnap, appVersion: "1.4.0-beta.7", architecture: "Apple Silicon (arm64)")
    expect(report.contains("RegionSpoof.kext (enableMacosAI): present") && report.contains("amfi_get_out_of_my_way=1"), "report includes RegionSpoof and AMFI warning")

    let prompt = RegionDiagnosticsReader.aiAgentTroubleshootingPrompt(
        for: pccTrapSnap,
        context: AITroubleshootingContext(appVersion: "1.4.0-beta.7", architecture: "Apple Silicon (arm64)", syncCountryEnabled: true, targetCountryPreference: "AUTO")
    )
    expect(prompt.contains("nvram boot-args") && prompt.contains("wloc") && prompt.contains("install.sh pcc") && prompt.contains("privatecloudcomputed"), "AI prompt covers video & enableMacosAI troubleshooting checklist")
}

test("IP location parser accepts complete results and rejects rate limits, errors, and malformed data") {
    func parse(_ status: Int?, _ json: String?) -> Result<IPLocationResult, IPLocationError> {
        IPLocationParser.parse(status: status, data: json.map { Data($0.utf8) })
    }
    let good = #"{"ip":"203.0.113.7","city":"Tokyo","region":"Tokyo","country_code":"jp","country_name":"Japan","latitude":35.6895,"longitude":139.6917,"timezone":"Asia/Tokyo"}"#
    guard case .success(let tokyo) = parse(200, good) else { return expect(false, "valid result parses") }
    expect(tokyo.timeZoneID == "Asia/Tokyo", "time zone is kept for the pre-apply reminder")
    expect(tokyo.countryCode == "JP" && tokyo.point.lat == 35.6895 && tokyo.point.lon == 139.6917, "country and coordinates are read")
    expect(tokyo.point.name == "Tokyo · Japan（出口 IP）", "city and region with the same name are shown once")
    expect(!String(describing: tokyo).contains("203.0.113.7"), "the IP address itself is never kept")

    expect(parse(429, good) == .failure(.rateLimited), "HTTP 429 is a rate limit")
    expect(parse(200, #"{"error":true,"reason":"RateLimited"}"#) == .failure(.rateLimited), "rate limit reported in the body")
    expect(parse(200, #"{"error":true,"reason":"Reserved IP Address"}"#) == .failure(.unavailable), "service error in the body")
    expect(parse(500, good) == .failure(.unavailable) && parse(nil, nil) == .failure(.unavailable), "server and network failures")
    for bad in [
        "<html>", "[]",
        #"{"country_code":"JP"}"#,
        #"{"country_code":"JP","latitude":null,"longitude":null}"#,
        #"{"country_code":"JP","latitude":95,"longitude":0}"#,
        #"{"country_code":"JPN","latitude":35,"longitude":139}"#,
        #"{"latitude":35,"longitude":139}"#,
    ] {
        expect(parse(200, bad) == .failure(.malformed), "malformed result rejected: \(bad)")
    }
    expect(parse(200, good + String(repeating: " ", count: 70_000)) == .failure(.malformed), "oversized response rejected")
    guard case .success(let bare) = parse(200, #"{"country_code":"US","latitude":37.7,"longitude":-97.8}"#) else { return expect(false, "city is optional") }
    expect(bare.point.name == "US（出口 IP）", "falls back to the country code as the name")
}

test("Follow-IP policy never trusts an unprotected or dropped connection and flags country conflicts") {
    expect(!IPFollowPolicy.isProtected(.directOrRouter), "a direct connection is unprotected")
    for mode in [ProxyModeKind.tunActive, .tunAndSystemProxy, .systemProxyOnly] {
        expect(IPFollowPolicy.isProtected(mode), "VPN or proxy counts as protected")
    }
    func assess(_ before: ProxyModeKind, _ after: ProxyModeKind, _ apple: String?) -> IPFollowPolicy.Assessment {
        IPFollowPolicy.assess(before: before, after: after, countryCode: "JP", appleCountryCode: apple)
    }
    expect(assess(.tunActive, .tunActive, "JP") == .ready(note: nil), "matching sources are ready")
    expect(assess(.tunActive, .directOrRouter, "JP") == .connectionDropped, "VPN dropping during the lookup discards the result")
    expect(assess(.tunActive, .systemProxyOnly, "JP") == .connectionDropped, "losing the VPN but keeping a proxy also discards the result")
    expect(assess(.tunActive, .tunActive, "US") == .countryConflict(apple: "US"), "different countries need confirmation")
    if case .ready(let note?) = assess(.tunActive, .tunActive, nil) {
        expect(note.contains("苹果"), "an unavailable Apple check is disclosed")
    } else { expect(false, "missing Apple check stays usable with a note") }
    if case .ready(let note?) = assess(.systemProxyOnly, .systemProxyOnly, "JP") {
        expect(note.contains("代理"), "proxy-only mode is disclosed")
    } else { expect(false, "proxy-only mode stays usable with a note") }
    expect(assess(.directOrRouter, .directOrRouter, "JP") == .ready(note: nil), "an explicitly confirmed direct lookup is allowed")
}

test("Zooming past a provider's deepest level enlarges the right part of its deepest tile") {
    let native = TileOverzoom.source(x: 9, y: 6, z: 4, maxZoom: 4)
    expect(native == .init(x: 9, y: 6, z: 4, divisions: 1, column: 0, row: 0), "native levels are requested unchanged")
    let deeper = TileOverzoom.source(x: 39, y: 26, z: 6, maxZoom: 4)
    expect(deeper == .init(x: 9, y: 6, z: 4, divisions: 4, column: 3, row: 2), "deeper levels map to a cell of the ancestor tile")

    // 8×8 tile: red top-left, green top-right, blue bottom-left, white bottom-right.
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let info = CGImageAlphaInfo.premultipliedLast.rawValue
    let canvas = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: info)!
    for (r, g, b, x, y) in [(1.0, 0.0, 0.0, 0, 4), (0.0, 1.0, 0.0, 4, 4), (0.0, 0.0, 1.0, 0, 0), (1.0, 1.0, 1.0, 4, 0)] {
        canvas.setFillColor(CGColor(srgbRed: r, green: g, blue: b, alpha: 1))
        canvas.fill(CGRect(x: x, y: y, width: 4, height: 4))
    }
    let png = NSMutableData()
    let encoder = CGImageDestinationCreateWithData(png, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(encoder, canvas.makeImage()!, nil)
    CGImageDestinationFinalize(encoder)

    // Samples the far corner of each quadrant, away from the blended edges.
    func corner(column: Int, row: Int) -> [UInt8] {
        let source = TileOverzoom.Source(x: 0, y: 0, z: 0, divisions: 2, column: column, row: row)
        guard let data = TileOverzoom.enlarge(png as Data, source: source),
              let decoder = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(decoder, 0, nil), image.width == 8, image.height == 8 else { return [] }
        let out = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32, space: space, bitmapInfo: info)!
        out.draw(image, in: CGRect(x: 0, y: 0, width: 8, height: 8))
        let pixels = out.data!.bindMemory(to: UInt8.self, capacity: 256)
        let offset = (row == 0 ? 0 : 7) * 32 + (column == 0 ? 0 : 7) * 4
        return (0..<3).map { pixels[offset + $0] > 127 ? 1 : 0 }
    }
    expect(corner(column: 0, row: 0) == [1, 0, 0], "top-left cell")
    expect(corner(column: 1, row: 0) == [0, 1, 0], "top-right cell")
    expect(corner(column: 0, row: 1) == [0, 0, 1], "bottom-left cell")
    expect(corner(column: 1, row: 1) == [1, 1, 1], "bottom-right cell")
    expect(TileOverzoom.enlarge(Data("not an image".utf8), source: deeper) == nil, "undecodable data is a failure")

    // Satellite sources answer uncovered areas with an all-black tile instead of an error.
    expect(!TileOverzoom.isBlack(png as Data), "a real tile is not a placeholder")
    expect(!TileOverzoom.isBlack(Data("not an image".utf8)), "undecodable data is not a placeholder")
    canvas.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
    canvas.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
    let black = NSMutableData()
    let blackEncoder = CGImageDestinationCreateWithData(black, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(blackEncoder, canvas.makeImage()!, nil)
    CGImageDestinationFinalize(blackEncoder)
    expect(TileOverzoom.isBlack(black as Data), "an all-black tile is a placeholder")
}

test("Google satellite is selectable, keeps labels aligned in China, and marks black tiles as missing") {
    let google = MapProviderCatalog.resolveStored(providerIDRaw: "google_satellite", customDict: nil).provider
    expect(google.id == .googleSatellite && google.attribution == "© Google", "saved Google satellite choice is restored")
    expect(MapProviderCatalog.builtInProviders.contains { $0.id == .googleSatellite }, "Google satellite is offered in the menu")
    guard case .tileOverlay(let spec) = google.kind else { return expect(false, "Google satellite uses tiles") }
    let url = spec.resolvedURL(x: 1, y: 2, z: 3, isDark: false)?.absoluteString ?? ""
    expect(url.contains("lyrs=y") && url.contains("gl=cn") && spec.coordinateSystem == .gcj02, "gl=cn imagery is paired with GCJ-02")
    expect(spec.blackMeansMissing, "satellite falls back when imagery is missing")
    if case .tileOverlay(let street) = MapProviderCatalog.provider(for: .googleStandard, customConfig: nil).kind {
        expect(!street.blackMeansMissing, "street maps never fall back")
    }
}

test("Country cache reader finds the Wi-Fi country under both field layouts") {
    func uid(_ n: Int) -> [String: Any] { ["CF$UID": n] }
    func cache(_ root: [String: Any]) -> Data {
        let archive: [String: Any] = [
            "$archiver": "NSKeyedArchiver", "$version": 100000, "$top": ["root": uid(1)],
            "$objects": ["$null", root, ["NS.objects": [uid(3)]], "CN", ["NS.objects": [uid(5)]], ["CountryCode": uid(3)]] as [Any],
        ]
        return try! PropertyListSerialization.data(fromPropertyList: archive, format: .xml, options: 0)
    }
    // macOS 15 stores plain codes; the location and cell lists point at $null when empty.
    let current = RegionDiagnosticsReader.parseCountrydData(cache([
        "CombinedEstimate": uid(4), "LocalCountryCodesWiFiAPs": uid(2), "LocalCountryCodesLocation": uid(0),
    ]))
    expect(current?.combined == ["CN"] && current?.wifi == ["CN"], "plain Wi-Fi codes are read")
    let older = RegionDiagnosticsReader.parseCountrydData(cache(["CombinedEstimate": uid(4), "LocalCountryEstimatesWiFiAPs": uid(4)]))
    expect(older?.wifi == ["CN"], "estimate-style Wi-Fi entries still work")
    let none = RegionDiagnosticsReader.parseCountrydData(cache(["CombinedEstimate": uid(4), "LocalCountryCodesWiFiAPs": uid(0)]))
    expect(none?.combined == ["CN"] && none?.wifi == [], "no Wi-Fi evidence stays empty")
}

test("Preflight flags an exit country that differs from the target") {
    func probes(_ pep: String?) -> NetworkProbeResults {
        NetworkProbeResults(pepGcc: pep, mapsTileReachable: true, siriReachable: true, proxyMode: .tunActive)
    }
    guard case .risky(let reasons) = RegionDiagnosticsReader.assessPreflight(targetCountry: "JP", probes: probes("US")) else {
        return expect(false, "a US exit is not a pass for Japan")
    }
    expect(reasons.count == 1 && reasons[0].contains("US") && reasons[0].contains("JP"), "names both countries")
    expect(RegionDiagnosticsReader.isExitMismatchOnly(targetCountry: "JP", probes: probes("US")), "maps are fine, only the exit differs")
    expect(!RegionDiagnosticsReader.isExitMismatchOnly(targetCountry: "JP", probes: probes("CN")), "a CN exit stays a map risk")
    expect(!RegionDiagnosticsReader.isExitMismatchOnly(targetCountry: "JP", probes: probes(nil)), "an unknown exit is not a mismatch")
    expect(RegionDiagnosticsReader.assessPreflight(targetCountry: "jp", probes: probes("JP")) == .safe, "matching exit passes")
}

test("Manual countries that contradict the point and offline guesses both need confirmation") {
    let r = CoordinateCountryResolver.self
    expect(r.manualConflict(preference: "JP", geocodedISO: "US", lat: 39.7, lon: -105.0) == "US", "JP with a point in the US conflicts")
    expect(r.manualConflict(preference: "JP", geocodedISO: nil, lat: 40.7, lon: -74.0) == "US", "offline estimate still catches it")
    expect(r.manualConflict(preference: "JP", geocodedISO: "JP", lat: 35.6, lon: 139.7) == nil, "matching choice is silent")
    expect(r.manualConflict(preference: "AUTO", geocodedISO: "US", lat: 40.7, lon: -74.0) == nil, "automatic never conflicts")
    expect(r.manualConflict(preference: "JP", geocodedISO: nil, lat: 47.9, lon: 106.9) == nil, "an unknown country cannot conflict")
    expect(r.isUnconfirmedGuess(preference: "AUTO", geocodedISO: nil, lat: 32.51, lon: -117.03), "Tijuana offline is only a guess")
    expect(r.isUnconfirmedGuess(preference: "AUTO", geocodedISO: nil, lat: 43.12, lon: 131.89), "Vladivostok offline is only a guess")
    expect(!r.isUnconfirmedGuess(preference: "AUTO", geocodedISO: "MX", lat: 32.51, lon: -117.03), "a geocoded country is confirmed")
    expect(!r.isUnconfirmedGuess(preference: "US", geocodedISO: nil, lat: 40.7, lon: -74.0), "a manual choice is confirmed")
    expect(!r.isUnconfirmedGuess(preference: "AUTO", geocodedISO: nil, lat: 22.3, lon: 114.17), "Hong Kong uses an accurate border")
    expect(!r.isUnconfirmedGuess(preference: "AUTO", geocodedISO: nil, lat: 47.9, lon: 106.9), "no guess was made")
}

test("Time zone reminder compares clocks all year round") {
    let ny = TimeZone(identifier: "America/New_York")!
    let january = Date(timeIntervalSince1970: 1_768_000_000)
    expect(TimeZoneAdvice.reminder(system: ny, targetID: "America/New_York", now: january, automatic: false) == nil, "same zone")
    expect(TimeZoneAdvice.reminder(system: ny, targetID: "America/Toronto", now: january, automatic: false) == nil, "same clock under another name")
    expect(TimeZoneAdvice.reminder(system: ny, targetID: "America/Bogota", now: january, automatic: false) != nil, "same offset in winter but not in summer")
    let tokyo = TimeZoneAdvice.reminder(system: ny, targetID: "Asia/Tokyo", now: january, automatic: false)
    expect(tokyo?.contains("America/New_York") == true && tokyo?.contains("Asia/Tokyo") == true, "names both zones")
    expect(TimeZoneAdvice.reminder(system: ny, targetID: nil, now: january, automatic: false) == nil, "unknown target stays quiet")
    expect(TimeZoneAdvice.reminder(system: ny, targetID: "Not/AZone", now: january, automatic: false) == nil, "invalid target stays quiet")
    let automatic = TimeZoneAdvice.reminder(system: ny, targetID: "Asia/Tokyo", now: january, automatic: true)
    expect(automatic?.contains("自动时区") == true && automatic?.contains("中调整") == false, "automatic zone needs no manual change")
    let on = try! PropertyListSerialization.data(fromPropertyList: ["Active": 1], format: .binary, options: 0)
    let off = try! PropertyListSerialization.data(fromPropertyList: ["Active": 0], format: .binary, options: 0)
    expect(TimeZoneAdvice.isAutomatic(settings: on) && !TimeZoneAdvice.isAutomatic(settings: off) && !TimeZoneAdvice.isAutomatic(settings: nil), "automatic zone switch")
}

test("Region setting is restored whenever the country code is, but not after a failure") {
    let p = RegionRestorePolicy.self
    expect(p.shouldRestoreRegion(action: "restore", baseAction: "restored", countryRestoreRequested: true, country: .restored), "restore")
    expect(p.shouldRestoreRegion(action: "restore", baseAction: "location_error", countryRestoreRequested: true, country: .restored), "restore keeps its independent region step")
    expect(p.shouldRestoreRegion(action: "apply", baseAction: "applied", countryRestoreRequested: true, country: .restored), "sync turned off or mainland target")
    expect(p.shouldRestoreRegion(action: "apply", baseAction: "applied", countryRestoreRequested: true, country: .none), "no country backup left")
    expect(!p.shouldRestoreRegion(action: "apply", baseAction: "applied", countryRestoreRequested: true, country: .error("x")), "country restore failed")
    expect(!p.shouldRestoreRegion(action: "apply", baseAction: "applied", countryRestoreRequested: false, country: .applied("US")), "syncing")
    expect(!p.shouldRestoreRegion(action: "apply", baseAction: "applied", countryRestoreRequested: false, country: .none), "GPS only keeps the region")
}

test("Post-restart check runs once per applied location and judges country and distance") {
    let applied = Date(timeIntervalSince1970: 1_000_000)
    let stamp = ISO8601DateFormatter().string(from: applied)
    var last: [String: Any] = ["action": "applied", "lat": 39.73915, "lon": -104.9847, "name": "Denver", "date": stamp, "countryCode": "US"]
    let c = PostRestartCheck.self
    guard let op = c.appliedBeforeRestart(lastOperation: last, bootTime: applied.addingTimeInterval(60)) else { return expect(false, "restart detected") }
    expect(op.countryCode == "US" && op.stamp == stamp && op.point.lat == 39.73915, "operation is read back")
    expect(c.appliedBeforeRestart(lastOperation: last, bootTime: applied.addingTimeInterval(-60)) == nil, "not restarted yet")
    last["action"] = "restored"
    expect(c.appliedBeforeRestart(lastOperation: last, bootTime: applied.addingTimeInterval(60)) == nil, "restored needs no check")
    expect(c.appliedBeforeRestart(lastOperation: nil, bootTime: applied) == nil, "no history")

    expect(c.countryProblem(expected: "US", present: true, locked: true, combined: ["US"], wifi: ["US"]) == nil, "intact")
    expect(c.countryProblem(expected: nil, present: true, locked: false, combined: ["CN"], wifi: ["CN"]) == nil, "country was never synced")
    expect(c.countryProblem(expected: "US", present: true, locked: false, combined: ["CN"], wifi: ["CN"])?.contains("CN") == true, "overwritten")
    expect(c.countryProblem(expected: "US", present: true, locked: false, combined: ["US"], wifi: []) != nil, "unlocked")
    expect(c.countryProblem(expected: "US", present: true, locked: true, combined: [], wifi: []) != nil, "unreadable is not a pass")
    expect(c.countryProblem(expected: "US", present: false, locked: false, combined: [], wifi: []) != nil, "missing")

    expect(c.isNear(op.point, lat: 39.7392, lon: -104.985), "single-precision rounding is accepted")
    expect(!c.isNear(op.point, lat: 39.83, lon: -104.9847), "ten kilometres away fails")
    expect(c.isNear(LocationPoint(lat: 0, lon: 179.9999, name: ""), lat: 0, lon: -179.9999), "date line")
}

test("Diagnostics warn about Wi-Fi CN, hide absent GeoIP, and offer a region action that matches its title") {
    func snap(_ combined: [String], _ wifi: [String], geoIP: [String] = []) -> RegionDiagnosticsSnapshot {
        RegionDiagnosticsSnapshot(
            localeIdentifier: "zh-Hans_US", systemRegionCode: "US", pepGcc: "US", countrydCombined: combined, countrydWiFi: wifi,
            countrydGeoIP: geoIP, countrydLocked: false, countrydPresent: true, geoServicesCountryCode: "US", tileGroupStatus: .international
        )
    }
    let r = RegionDiagnosticsReader.self
    expect(r.countrydReportsChina(snap(["US"], ["US", "CN"])), "Wi-Fi alone counts")
    expect(!r.countrydReportsChina(snap(["US"], ["US"])), "clean")
    expect(r.localIssueCount(for: snap(["US"], ["CN"])) == r.localIssueCount(for: snap(["US"], ["US"])) + 1, "counted as an issue")
    expect(r.adviceText(for: snap(["US"], ["CN"])).contains("仍在广播 CN"), "explained")
    expect(!r.countrydSummary(snap(["US"], [])).contains("GeoIP"), "absent GeoIP is hidden")
    expect(r.countrydSummary(snap(["US"], [], geoIP: ["DE"])).contains("GeoIP：DE"), "present GeoIP is shown")
    expect(r.regionAction(region: "JP", hasBackup: true) == .restore, "a backup is always restored")
    expect(r.regionAction(region: "US", hasBackup: true) == .restore, "restore from a supported region")
    expect(r.regionAction(region: "US", hasBackup: false) == .openSettings, "nothing to change")
    expect(r.regionAction(region: "CN", hasBackup: false) == .switchRegion, "switch")
}

test("App versions follow semantic ordering") {
    let ordered = ["1.3", "1.4.0-alpha", "1.4.0-beta.2", "1.4.0-beta.7", "v1.4.0-beta.10", "1.4.0-beta.10.1", "1.4.0-rc.1", "1.4.0", "1.4.1-beta.1", "1.10.0"]
    for (a, b) in zip(ordered, ordered.dropFirst()) { expect(AppVersion(a)! < AppVersion(b)! && !(AppVersion(b)! < AppVersion(a)!), "\(a) < \(b)") }
    expect(!(AppVersion("v1.4")! < AppVersion("1.4.0+5")!) && !(AppVersion("1.4.0+5")! < AppVersion("v1.4")!), "same version")
    for bad in ["", "v", "latest", "1.x", "1.4.0-", "1..2", "1.2.3.4", "-1"] { expect(AppVersion(bad) == nil, "rejects \(bad)") }
}

test("Release feed offers only newer, verifiable packages from this repository") {
    let hash = String(repeating: "a", count: 64)
    func asset(name: String = "MacGPS.zip", digest: String? = nil, url: String? = nil, size: Int = 10) -> [String: Any] {
        ["name": name, "state": "uploaded", "size": size, "digest": digest ?? "sha256:\(hash)",
         "browser_download_url": url ?? "https://github.com/SienFeng/macgps/releases/download/x/\(name)"]
    }
    func release(_ tag: String, test: Bool = false, draft: Bool = false, assets: [[String: Any]]) -> [String: Any] {
        ["tag_name": tag, "draft": draft, "prerelease": test, "html_url": "https://github.com/SienFeng/macgps/releases/tag/\(tag)", "assets": assets]
    }
    func check(_ releases: [[String: Any]], current: String = "1.4.0-beta.7") -> ReleaseFeed.Outcome {
        ReleaseFeed.evaluate(data: try! JSONSerialization.data(withJSONObject: releases), status: 200, current: current)
    }
    func package(_ assets: [[String: Any]]) -> AppRelease.Package? {
        guard case .available(let found) = check([release("v2.0.0", assets: assets)]) else { return nil }
        return found.package
    }
    expect(check([]) == .noRelease, "empty repository")
    expect(check([release("v1.4.0-beta.7", test: true, assets: [asset()])]) == .upToDate, "same version")
    expect(check([release("v9.0.0", draft: true, assets: [asset()])]) == .noRelease, "drafts are ignored")
    if case .available(let found) = check([release("v1.4.0-beta.9", test: true, assets: [asset()]), release("v1.4.0-beta.10", test: true, assets: [asset(), asset(name: "SHA256.txt")])]) {
        expect(found.version == "1.4.0-beta.10" && found.package?.sha256 == hash && found.package?.size == 10, "newest wins with its package")
    } else { expect(false, "newer test version is offered") }
    expect(check([release("v1.5.0-beta.1", test: true, assets: [asset()])], current: "1.4.0") == .noRelease, "stable users are not moved to test versions")

    expect(package([asset()]) != nil, "good package")
    expect(package([asset(url: "https://github.com/someone/else/releases/download/x/MacGPS.zip")]) == nil, "foreign repository")
    expect(package([asset(url: "https://example.com/SienFeng/macgps/releases/download/x/MacGPS.zip")]) == nil, "foreign host")
    expect(package([asset(url: "http://github.com/SienFeng/macgps/releases/download/x/MacGPS.zip")]) == nil, "no TLS")
    expect(package([asset(digest: "")]) == nil, "no checksum")
    expect(package([asset(size: 900_000_000)]) == nil, "oversized")
    expect(package([asset(), asset(name: "Other.zip")]) == nil, "ambiguous")

    expect(ReleaseFeed.evaluate(data: nil, status: nil, current: "1.0") == .failed("无法连接 GitHub，请检查网络或 VPN。"), "offline")
    if case .failed(let text) = ReleaseFeed.evaluate(data: Data(), status: 403, current: "1.0") { expect(text.contains("限制"), "rate limit") } else { expect(false, "rate limit") }
    if case .failed = ReleaseFeed.evaluate(data: Data("{}".utf8), status: 200, current: "1.0") {} else { expect(false, "malformed") }
}

test("Ignored preflight warnings are not shown as a passed check") {
    func probes(_ exit: String) -> NetworkProbeResults {
        NetworkProbeResults(pepGcc: exit, mapsTileReachable: true, siriReachable: true, proxyMode: .tunActive)
    }
    expect(RegionDiagnosticsReader.preflightSummary(targetCountry: "US", probes: probes("US")).hasPrefix("✓"), "matching exit passes")
    expect(RegionDiagnosticsReader.preflightSummary(targetCountry: "JP", probes: probes("US")).hasPrefix("⚠"), "mismatch stays a warning")
}

test("A failed country sync is still known after the restart") {
    var last = LocationPoint(lat: 1, lon: 2, name: "x").toDictionary()
    last["action"] = "applied"
    last["date"] = "2026-01-01T00:00:00Z"
    last["countryFailure"] = "failed"
    expect(PostRestartCheck.appliedBeforeRestart(lastOperation: last, bootTime: Date())?.countryFailure == "failed", "failure kept")
}

test("Helper replies tell whether the location service was refreshed") {
    let p = HelperResponseParser.self
    expect(p.parse("applied|country_applied:US|service_refreshed") == ParsedHelperOutcome(baseAction: "applied", country: .applied("US"), service: .refreshed), "with country")
    expect(p.parse("restored|service_pending:系统不允许") == ParsedHelperOutcome(baseAction: "restored", country: .none, service: .pending("系统不允许")), "without country")
    expect(p.parse("applied|country_error:x|service_refreshed") == ParsedHelperOutcome(baseAction: "applied", country: .error("x"), service: .refreshed), "after a country failure")
    expect(p.parse("applied|country_restored|extra|service_refreshed") == nil && p.parse("applied|unknown") == nil, "unknown parts are not a success")
}

test("A restart is asked for only when something still needs it") {
    func run(_ reply: String, _ notes: OperationResult.Notes = .init()) -> (status: StatusMessage, needsRestart: Bool) {
        OperationResult.summary(HelperResponseParser.parse(reply)!, notes: notes)
    }
    let gps = run("applied|service_refreshed")
    expect(!gps.needsRestart && gps.status.title == "定位已更新" && !gps.status.detail.contains("重启"), "location only")
    expect(!run("restored|service_refreshed").needsRestart, "restored location only")
    let refused = run("applied|service_pending:系统不允许刷新定位服务")
    expect(refused.needsRestart && refused.status.title.contains("请重启") && refused.status.detail.contains("系统不允许刷新定位服务"), "falls back to a restart with the reason")
    expect(run("applied").needsRestart, "an unknown service state is not called active")
    let country = run("applied|country_applied:US|service_refreshed")
    expect(country.needsRestart && country.status.title.contains("国家码待重启") && country.status.detail.contains("US"), "country code still needs one")
    let failed = run("applied|country_error:权限受限|service_refreshed")
    expect(!failed.needsRestart && failed.status.tone == .error && failed.status.detail.contains("权限受限"), "country failure stays an error")
    var region = OperationResult.Notes()
    region.region = "，系统地区已还原"
    region.regionChanged = true
    expect(run("restored|service_refreshed", region).needsRestart, "region needs one")
    expect(run("nothing").status.title == "没有可恢复的备份" && !run("nothing").needsRestart, "nothing to restore")
    expect(run("nothing|country_restored").status.detail.contains("定位没有改动"), "does not claim the location was restored")
    expect(run("location_error:x|country_restored").status.tone == .error, "failed location restore")
}

test("A country code that could not be put back is remembered until it is") {
    func record(_ reply: String, _ request: OperationResult.CountryRequest, locked: Bool = false, previous: [String: Any]? = nil) -> [String: Any]? {
        OperationResult.record(HelperResponseParser.parse(reply)!, request: request, lockedWithoutBackup: locked, previous: previous)
    }
    let point = LocationPoint(lat: 1, lon: 2, name: "x").toDictionary().merging(["date": "2026-01-01T00:00:00Z"]) { $1 }
    // Sync turned off, but the old country stays locked: the check after the restart must not pass.
    let off = record("applied|country_error:写入失败|service_refreshed", .restore)!
    let check = PostRestartCheck.appliedBeforeRestart(lastOperation: point.merging(off) { $1 }, bootTime: Date())
    expect(check?.countryFailure?.contains("写入失败") == true && check?.countryCode == nil, "failure reaches the check")
    expect(record("applied|service_refreshed", .restore, locked: true)?["countryRestoreFailed"] as? Bool == true, "foreign lock")
    // The location was restored, the country code was not.
    let restored = record("restored|country_error:写入失败|service_refreshed", .restore)!
    let status = LocationUILogic.initialStatus(for: LocationPoint(lat: 1, lon: 2, name: "x"), lastOperation: restored)
    expect(status.tone == .error && status.detail.contains("写入失败"), "shown at the next launch")
    expect(record("applied|service_refreshed", .keep, previous: off)?["countryRestoreFailed"] as? Bool == true, "GPS only does not clear it")
    expect(record("nothing|country_error:x", .restore)?["countryFailure"] != nil, "kept without a location backup")
    expect(record("nothing|country_restored", .restore, previous: restored) == nil, "cleared once it worked")
    // Ordinary results.
    expect(record("applied|country_applied:US|service_refreshed", .apply("US"))?["countryCode"] as? String == "US", "synced")
    expect(record("applied|country_error:x|service_refreshed", .apply("US"))?["countryFailure"] != nil, "sync failed")
    expect(record("applied|service_refreshed", .keep, previous: ["countryCode": "US"])?["countryCode"] as? String == "US", "earlier lock still expected")
    expect(record("restored|country_restored|service_refreshed", .restore)?["countryFailure"] == nil, "clean restore")
}

test("A locked country file is not enough when Apple Maps still uses China") {
    let c = PostRestartCheck.self
    expect(c.countryProblem(expected: "US", present: true, locked: true, combined: ["US"], wifi: ["US"], mapsUseChina: true)?.contains("苹果地图") == true, "reported")
    expect(c.countryProblem(expected: "CN", present: true, locked: true, combined: ["CN"], wifi: ["CN"], mapsUseChina: true) == nil, "China was the target")
}

test("A result found by its address is not called a different place") {
    let m = LocationUILogic.resultMatches
    expect(m("外滩", "中国 · 上海", "上海外滩") && m("外滩", "中国 · 上海", "上海 外滩") && m("江南大学", "", "江南大学"), "matches")
    expect(!m("无锡", "中国 · 江苏 · 无锡", "无锡 学院") && !m("无锡", "中国 · 江苏", "无锡学院"), "the city is not the school")
}

test("A refreshed country code needs no restart") {
    func run(_ reply: String, _ notes: OperationResult.Notes = .init()) -> (status: StatusMessage, needsRestart: Bool) {
        OperationResult.summary(HelperResponseParser.parse(reply)!, notes: notes)
    }
    expect(HelperResponseParser.parse("applied|country_applied:US|country_pending:x|service_refreshed")
        == ParsedHelperOutcome(baseAction: "applied", country: .applied("US"), service: .refreshed, countryService: .pending("x")), "both services are read")
    let applied = run("applied|country_applied:US|country_refreshed|service_refreshed")
    expect(!applied.needsRestart && applied.status.title == "定位与国家码已更新" && !applied.status.detail.contains("重启"), "applied")
    let restored = run("restored|country_restored|country_refreshed|service_refreshed")
    expect(!restored.needsRestart && !restored.status.detail.contains("重启"), "restored")
    expect(!run("nothing|country_restored|country_refreshed").needsRestart, "country only")
    let refused = run("applied|country_applied:US|country_pending:系统不允许|service_refreshed")
    expect(refused.needsRestart && refused.status.detail.contains("系统不允许"), "refused refresh falls back")
    expect(run("applied|country_applied:US|country_refreshed|service_pending:x").needsRestart, "location still waits")
    var region = OperationResult.Notes()
    region.regionChanged = true
    let withRegion = run("applied|country_applied:US|country_refreshed|service_refreshed", region)
    expect(withRegion.needsRestart && withRegion.status.title.contains("系统地区待重启"), "region still waits")
}

test("Only a location that should be in effect is checked") {
    let boot = Date(timeIntervalSince1970: 1_000_000)
    func active(_ action: String, after: TimeInterval, refreshed: Bool) -> Bool {
        var last = LocationPoint(lat: 1, lon: 2, name: "x").toDictionary()
        last["action"] = action
        last["date"] = ISO8601DateFormatter().string(from: boot.addingTimeInterval(after))
        if refreshed { last["serviceRefreshed"] = true }
        return PostRestartCheck.activeOperation(lastOperation: last, bootTime: boot) != nil
    }
    expect(active("applied", after: 60, refreshed: true), "refreshed at once")
    expect(!active("applied", after: 60, refreshed: false), "waiting for a restart")
    expect(active("applied", after: -60, refreshed: false), "restarted since")
    expect(!active("restored", after: 60, refreshed: true), "a real location is never read")
    let record = OperationResult.record(HelperResponseParser.parse("applied|service_refreshed")!, request: .keep, lockedWithoutBackup: false, previous: nil)
    expect(record?["serviceRefreshed"] as? Bool == true, "remembered")
}

test("Drift is reported once, and an unreadable location is not called safe") {
    let s = DriftState.self
    func notice(_ from: DriftState, _ near: Bool?) -> StatusMessage? { s.notice(from: from, to: s.next(after: from, isNear: near), place: "x") }
    expect(notice(.matching, true) == nil, "quiet while fine")
    expect(notice(.matching, false)?.tone == .error, "drift")
    expect(notice(.drifted, false) == nil && notice(.drifted, nil) == nil && s.next(after: .drifted, isNear: nil) == .drifted, "not repeated, not cleared")
    expect(notice(.drifted, true)?.tone == .success, "recovered")
    expect(notice(.matching, nil) == nil && notice(.unreadable(1), nil)?.tone == .error && notice(.unreadable(2), nil) == nil, "second miss is reported once")
    let p = LocationPoint(lat: 35, lon: 139, name: "x")
    expect(PostRestartCheck.isNear(p, lat: 35.0005, lon: 139) && !PostRestartCheck.isNear(p, lat: 35.005, lon: 139), "half a kilometre is not near")
}

test("A deleted place can be put back") {
    let a = SavedPlace(id: "a", lat: 1, lon: 1, name: "a", isFavorite: true, showPin: true)
    let b = SavedPlace(id: "b", lat: 2, lon: 2, name: "b", isFavorite: true, showPin: false)
    let c = SavedPlace(id: "c", lat: 3, lon: 3, name: "c", isFavorite: false, showPin: false)
    let l = LocationUILogic.self
    expect(l.restorePlace(b, at: 1, in: [a, c]) == [a, b, c], "same position")
    expect(l.restorePlace(c, at: 9, in: [a]) == [a, c], "list became shorter")
    let again = SavedPlace(id: "new", lat: 2, lon: 2, name: "b2", isFavorite: false, showPin: false)
    expect(l.restorePlace(b, at: 0, in: [again]) == [again] && l.restorePlace(a, at: 0, in: [a]) == [a], "no duplicates")
}

test("A restart that is still needed survives later changes and relaunches") {
    let p = PendingRestart.self
    func after(_ previous: Set<PendingRestart>, _ reply: String, region: Bool = false) -> Set<PendingRestart> {
        p.update(previous, after: HelperResponseParser.parse(reply)!, regionChanged: region)
    }
    let country = after([], "applied|country_applied:US|country_pending:x|service_refreshed")
    expect(country == [.country], "country waits")
    expect(after(country, "applied|service_refreshed") == [.country], "GPS only does not finish it")
    expect(after(country, "applied|country_applied:JP|country_refreshed|service_refreshed").isEmpty, "a later refresh does")
    expect(after([], "restored|service_pending:x") == [.location] && after([.location], "applied|service_refreshed").isEmpty, "location")
    expect(after([], "applied|service_refreshed", region: true) == [.region] && after([.region], "restored|country_restored|country_refreshed|service_refreshed") == [.region], "region")
    expect(after([], "nothing").isEmpty && after([], "applied|country_error:x|service_refreshed").isEmpty, "unchanged parts")
    let now = Date(timeIntervalSince1970: 1_000_000), stored = p.stored(country, date: now)
    expect(p.load(stored, bootTime: now.addingTimeInterval(-9)) == [.country] && p.load(stored, bootTime: now.addingTimeInterval(9)).isEmpty && p.load(nil, bootTime: now).isEmpty, "until the restart")
    expect(p.note([.region, .country]).contains("国家码和系统地区") && p.note([]).isEmpty, "note")
}

test("Country problems are shown at launch for an applied location too") {
    let point = LocationPoint(lat: 1, lon: 2, name: "x")
    func status(_ record: [String: Any]?) -> StatusMessage { LocationUILogic.initialStatus(for: point, lastOperation: point.toDictionary().merging(record ?? [:]) { $1 }) }
    func record(_ reply: String, _ request: OperationResult.CountryRequest, locked: Bool = false, previous: [String: Any]? = nil) -> [String: Any]? {
        OperationResult.record(HelperResponseParser.parse(reply)!, request: request, lockedWithoutBackup: locked, previous: previous)
    }
    let off = status(record("applied|country_error:写入失败|service_refreshed", .restore))
    expect(off.tone == .error && off.detail.contains("写入失败") && off.detail.contains("恢复定位"), "restore failed")
    let sync = record("applied|country_error:失败|service_refreshed", .apply("JP"), previous: ["countryCode": "US"])
    expect(status(sync).detail.contains("JP"), "sync failed")
    expect(record("applied|service_refreshed", .keep, previous: sync)?["countryFailure"] != nil, "GPS only does not hide it")
    let foreign = status(record("applied|service_refreshed", .restore, locked: true))
    expect(foreign.tone == .neutral && !foreign.detail.contains("重试"), "a lock of another tool is not a retry loop")
    let failed = OperationResult.summary(HelperResponseParser.parse("location_error:x|service_refreshed")!, notes: .init())
    expect(failed.status.tone == .error && !failed.status.detail.contains("国家码"), "nothing is claimed about the country")
}

test("Every IP service is read, and an answer without a city is marked") {
    func parse(_ source: IPLocationSource, _ json: String) -> IPLocationResult? { try? IPLocationParser.parse(source, status: 200, data: Data(json.utf8)).get() }
    let who = parse(.ipwho, #"{"ip":"203.0.113.7","success":true,"country":"Japan","country_code":"JP","region":"Tokyo","city":"Tokyo","latitude":35.68,"longitude":139.69,"timezone":{"id":"Asia/Tokyo"}}"#)
    let info = parse(.ipinfo, #"{"ip":"203.0.113.7","city":"Tokyo","region":"Tokyo","country":"JP","loc":"35.6895,139.6917","timezone":"Asia/Tokyo"}"#)
    expect(who?.countryCode == "JP" && who?.timeZoneID == "Asia/Tokyo" && who?.hasCity == true, "ipwho.is")
    expect(info?.point.lat == 35.6895 && info?.point.lon == 139.6917 && info?.place == "Tokyo · Japan", "ipinfo.io")
    expect(who?.exitTag != nil && who?.exitTag == info?.exitTag && !String(describing: info).contains("203.0.113.7"), "same exit, address not kept")
    expect(IPLocationParser.parse(.ipwho, status: 200, data: Data(#"{"success":false,"message":"You've hit the monthly limit"}"#.utf8)) == .failure(.rateLimited), "limit")
    expect(parse(.ipinfo, #"{"country":"JP","loc":"35.6"}"#) == nil && parse(.ipinfo, #"{"country":"JP","loc":"a,b"}"#) == nil, "broken pair")
    expect(parse(.ipapi, #"{"country_code":"US","latitude":37.751,"longitude":-97.822}"#)?.hasCity == false, "middle of the country")
}

test("The exit location is the one the other sources support") {
    func at(_ country: String, _ lat: Double, _ lon: Double, city: Bool = true, exit: Int? = 1) -> Result<IPLocationResult, IPLocationError> {
        .success(IPLocationResult(point: LocationPoint(lat: lat, lon: lon, name: "x"), countryCode: country, place: "x", timeZoneID: nil, hasCity: city, exitTag: exit))
    }
    func choose(_ r: [Result<IPLocationResult, IPLocationError>], _ apple: String? = "US") -> IPLocationConsensus.Choice? { try? IPLocationConsensus.choose(r, appleCountry: apple).get() }
    let denver = at("US", 39.73915, -104.9847), near = at("US", 39.7392, -104.985), la = at("US", 34.05, -118.24)
    let two = choose([la, denver, near])
    expect(two?.location.point.lon ?? 0 < -104 && two?.location.point.lat ?? 0 > 39 && two?.warning == nil && two?.summary.contains("3 个来源中有 2 个") == true, "majority wins over the first source")
    expect(choose([denver, near, near])?.summary.contains("都指向") == true, "all agree")
    expect(choose([at("US", 37.751, -97.822, city: false), denver])?.location.point.lat == 39.73915, "the middle of a country never wins")
    expect(choose([at("US", 37.751, -97.822, city: false)])?.warning?.contains("大致中心") == true, "only a country")
    expect(choose([denver, la])?.warning?.contains("不一致") == true, "no agreement is disclosed")
    expect(choose([denver, .failure(.unavailable), .failure(.rateLimited)])?.warning?.contains("没有其他来源") == true, "single source")
    let jp = at("JP", 35.68, 139.69)
    expect(choose([jp, denver], "US")?.location.countryCode == "US" && choose([jp, denver], "JP")?.location.countryCode == "JP", "Apple decides a tie")
    expect(choose([jp, jp, denver], "US")?.location.countryCode == "JP", "but never overrules a majority, which then needs confirmation")
    expect(choose([denver, at("US", 39.7392, -104.985, exit: 2)])?.warning?.contains("不同线路") == true, "split routes")
    expect(choose([at("US", 37.751, -97.822, city: false), jp], nil)?.location.countryCode == "JP", "without Apple's answer a tie goes to the country with a city")
    // Two exits in different places can mean that one of them is the real address, so the user has to decide.
    let london = at("GB", 51.5, -0.12, exit: 2)
    expect(choose([denver, near, london])?.others == ["GB（x）"] && choose([denver, at("US", 34.05, -118.24, exit: 2)])?.others.count == 1, "different exits, different places")
    expect(choose([at("US", 39.73915, -104.9847, exit: nil), london])?.others.count == 1, "unknown exit")
    expect(choose([denver, near, at("GB", 51.5, -0.12)])?.others.isEmpty == true && choose([denver, la])?.others.isEmpty == true, "one exit, only the databases differ")
    expect(choose([denver, at("US", 39.7392, -104.985, exit: 2)])?.others.isEmpty == true && choose([denver])?.others.isEmpty == true, "same place")
    expect(IPLocationConsensus.choose([.failure(.unavailable), .failure(.rateLimited)], appleCountry: nil) == .failure(.rateLimited), "all failed")
}

test("Points near the border of mainland China keep their position through the conversion") {
    let t = ChinaCoordinateTransform.self
    func drift(_ lat: Double, _ lon: Double) -> Double {
        let g = t.wgs84ToGcj02(lat: lat, lon: lon), w = t.gcj02ToWgs84(lat: g.lat, lon: g.lon)
        return PostRestartCheck.distance(LocationPoint(lat: lat, lon: lon, name: ""), lat: w.lat, lon: w.lon)
    }
    expect(drift(47.6, 134.4) < 0.01, "was 656 metres off")
    var worst = 0.0
    for i in 0..<330 { for j in 0..<610 {
        let lat = 20.5 + Double(i) * 0.1, lon = 73.6 + Double(j) * 0.1
        // Beside Hong Kong and Macau two places share one shifted coordinate.
        if t.isInMainlandChina(lat: lat, lon: lon), !((21.9...22.7).contains(lat) && (113.4...114.6).contains(lon)) { worst = max(worst, drift(lat, lon)) }
    } }
    expect(worst < 0.01, "whole mainland, worst \(worst)")
    for (lat, lon) in [(22.30, 114.17), (25.03, 121.56), (35.68, 139.69), (51.51, -0.13)] { expect(drift(lat, lon) == 0, "outside stays unchanged") }
}

test("A lost location is an error, and an unfinished restore is never read") {
    let lost = HelperResponseParser.parse("applied|country_applied:US|country_refreshed|service_lost")!
    let shown = OperationResult.summary(lost, notes: .init())
    expect(shown.status.tone == .error && !shown.needsRestart && shown.status.title == "定位没有生效", "shown as failure")
    expect(PendingRestart.update([.location], after: lost, regionChanged: false).isEmpty, "no pointless restart")
    let point = LocationPoint(lat: 1, lon: 2, name: "x")
    var last = point.toDictionary().merging(OperationResult.record(lost, request: .apply("US"), lockedWithoutBackup: false, previous: nil)!) { $1 }
    last["date"] = "2026-01-01T00:00:00Z"
    expect(PostRestartCheck.activeOperation(lastOperation: last, bootTime: Date()) == nil, "not treated as protected")
    expect(LocationUILogic.initialStatus(for: point, lastOperation: last).tone == .error, "still shown at launch")
    last["locationLost"] = nil
    expect(PostRestartCheck.activeOperation(lastOperation: last, bootTime: Date()) != nil, "in effect")
    last["restoring"] = true
    expect(PostRestartCheck.activeOperation(lastOperation: last, bootTime: Date()) == nil, "restore was interrupted")
    expect(LocationUILogic.initialStatus(for: point, lastOperation: last).detail.contains("恢复定位"), "asks to finish it")
    let foreign = HelperResponseParser.parse("applied|country_error:检测到系统国家码缓存已被其他工具锁定（uchg）|service_refreshed")!
    expect(OperationResult.record(foreign, request: .apply("US"), lockedWithoutBackup: false, previous: nil)?["countryForeignLock"] as? Bool == true, "foreign lock is recognised")
}

test("A record only changes as far as the helper got") {
    let point = LocationPoint(lat: 1, lon: 2, name: "x")
    let clean: [String: Any] = point.toDictionary().merging(["action": "applied", "date": "2026-01-01T00:00:00Z", "countryCode": "US"]) { $1 }
    let stale = clean.merging(["restoring": true]) { $1 }
    func same(_ a: [String: Any]?, _ b: [String: Any]?) -> Bool { (a as NSDictionary?) == (b as NSDictionary?) }
    func read(_ record: [String: Any]?) -> Bool { PostRestartCheck.activeOperation(lastOperation: record, bootTime: Date()) != nil }
    func after(_ status: Int32, _ text: String, _ action: String, _ before: [String: Any]?) -> [String: Any]? {
        OperationResult.stopped(HelperRun(status: status, text: text), action: action, previous: before)
    }
    expect(same(OperationResult.started("apply", previous: stale), stale) && !read(OperationResult.started("restore", previous: clean)), "a forced quit during a restore")
    expect(OperationResult.started("restore", previous: nil)?["restoring"] != nil, "also without an earlier record")
    let cancel = "0:214: execution error: 用户已取消。 (-128)"
    expect(HelperRun(status: 1, text: cancel) == .notStarted(nil), "cancelled")
    for before in [clean, stale, nil] {
        for action in ["apply", "restore"] {
            expect(same(after(1, cancel, action, before), before), "cancelling \(action) changes nothing")
            expect(same(after(1, "0:1: execution error: The administrator user name or password was incorrect. (-60007)", action, before), before), "neither does a wrong password")
            expect(same(OperationResult.stopped(.notStarted("缺少定位组件"), action: action, previous: before), before), "nor a missing helper")
        }
    }
    expect(!read(after(1, "0:1: execution error: 写入失败 (1)", "restore", clean)), "the helper may have stopped partway")
    expect(!read(after(0, "unexpected", "restore", clean)) && read(after(0, "unexpected", "apply", clean)), "unreadable answer")
    expect(HelperRun(status: 1, text: "0:1: execution error: 写入失败 (1)") == .failed("写入失败"), "message")
    let both = after(1, "0:1: execution error: 定位恢复失败：a；国家码恢复失败：b (1)", "restore", clean)
    expect(both?["countryRestoreFailed"] as? Bool == true && !read(both), "both parts failed")
}

test("A restore that could not be confirmed stays unfinished, and its country part is remembered") {
    let point = LocationPoint(lat: 1, lon: 2, name: "x")
    let before: [String: Any] = point.toDictionary().merging([
        "action": "applied", "date": "2026-01-01T00:00:00Z", "osVersion": "old", "serviceRefreshed": true, "countryCode": "US",
    ]) { $1 }
    func record(_ reply: String, locked: Bool = false, previous: [String: Any]?) -> [String: Any] {
        OperationResult.record(HelperResponseParser.parse(reply)!, request: .restore, lockedWithoutBackup: locked, previous: previous)!
    }
    let restored = record("location_error:x|country_restored|country_refreshed", previous: before)
    expect(PostRestartCheck.activeOperation(lastOperation: restored, bootTime: Date()) == nil, "the real location may be back")
    expect(restored["countryCode"] == nil && restored["date"] as? String == "2026-01-01T00:00:00Z" && restored["osVersion"] as? String == "old", "place and date stay, the country is done")
    let failed = record("location_error:x|country_error:写入失败|service_refreshed", previous: before)
    expect(failed["countryRestoreFailed"] as? Bool == true && (failed["countryFailure"] as? String)?.contains("写入失败") == true, "country failure")
    expect(record("location_error:x", locked: true, previous: before)["countryForeignLock"] as? Bool == true, "a lock of another tool")
    let unknown = record("location_error:x", previous: nil)
    expect(LocationUILogic.initialStatus(for: point, lastOperation: unknown).title == "上次恢复没有完成", "asks to finish it after the history was cleared")
}

test("Notes are added to a message without doubled punctuation") {
    let region = "，系统地区已还原为 zh_CN"
    expect(OperationResult.adding(region, to: "操作失败，请重试。") == "操作失败，请重试，系统地区已还原为 zh_CN。" && OperationResult.adding("", to: "a。") == "a。", "joined")
    var notes = OperationResult.Notes()
    notes.region = region
    for reply in ["location_error:x。|country_error:y。", "location_error:x。", "nothing|country_error:y。", "location_error:x。|country_restored|country_refreshed"] {
        let detail = OperationResult.summary(HelperResponseParser.parse(reply)!, notes: notes).status.detail
        expect(!detail.contains("。，") && !detail.contains("。。") && detail.contains(region) && detail.hasSuffix("。"), "\(reply): \(detail)")
    }
    expect(HelperRun(status: 0, text: "") == .failed("未收到完整成功结果，请检查后重试。"), "empty answer")
}

test("An alert that is switched on but cannot work says so") {
    let boot = Date(timeIntervalSince1970: 1_000_000)
    func reason(_ changes: [String: Any], after: TimeInterval = 60) -> String? {
        let last = LocationPoint(lat: 1, lon: 2, name: "x").toDictionary()
            .merging(["action": "applied", "date": ISO8601DateFormatter().string(from: boot.addingTimeInterval(after))]) { $1 }
            .merging(changes) { $1 }
        return PostRestartCheck.pausedReason(lastOperation: last, bootTime: boot)
    }
    expect(reason(["serviceRefreshed": true]) == nil && reason([:], after: -60) == nil, "working")
    expect(reason(["serviceRefreshed": true, "restoring": true])?.contains("已暂停") == true && reason(["locationLost": true])?.contains("已暂停") == true, "unknown state")
    expect(reason([:])?.contains("重启") == true, "waits for the restart")
    expect(reason(["action": "restored"]) == nil && PostRestartCheck.pausedReason(lastOperation: nil, bootTime: boot) == nil, "nothing to watch")
}

test("Place names split into a headline and region") {
    let full = PlaceTitle("Denver · Colorado · United States")
    expect(full.main == "Denver" && full.detail == "Colorado, United States", "three parts")
    expect(PlaceTitle("丹佛 · 科罗拉多州 · 美国").detail == "科罗拉多州，美国", "Chinese separator")
    expect(PlaceTitle("东京").main == "东京" && PlaceTitle("东京").detail == nil, "single part")
    expect(PlaceTitle("").main == "" && PlaceTitle(" · ").detail == nil, "empty parts")
}

print("\(passed) UI logic tests passed.")
