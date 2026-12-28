import CoreGraphics
import Darwin
import Foundation
import ImageIO

struct LocationPoint: Equatable {
    var lat: Double
    var lon: Double
    var name: String

    static let defaultApplePark = LocationPoint(lat: 37.335556, lon: -122.009167, name: "Apple Park")

    var isValid: Bool {
        LocationUILogic.isValidCoordinate(lat: lat, lon: lon)
    }

    var formattedLat: String {
        String(format: "%.6f", lat == 0 ? 0 : lat)
    }

    var formattedLon: String {
        String(format: "%.6f", lon == 0 ? 0 : lon)
    }

    var formattedPair: String {
        "\(formattedLat), \(formattedLon)"
    }

    var shortPair: String {
        String(format: "%.4f / %.4f", lat == 0 ? 0 : lat, lon == 0 ? 0 : lon)
    }

    func toDictionary() -> [String: Any] {
        ["lat": lat, "lon": lon, "name": String(name.prefix(160))]
    }

    static func fromDictionary(_ dict: [String: Any]) -> LocationPoint? {
        guard let lat = (dict["lat"] as? NSNumber)?.doubleValue,
              let lon = (dict["lon"] as? NSNumber)?.doubleValue,
              LocationUILogic.isValidCoordinate(lat: lat, lon: lon) else { return nil }
        let rawName = dict["name"] as? String ?? "地图选点"
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = trimmed.isEmpty ? "地图选点" : String(trimmed.prefix(160))
        return LocationPoint(lat: lat, lon: lon, name: name)
    }
}

struct SavedPlace: Equatable {
    let id: String
    var lat: Double
    var lon: Double
    var name: String
    var isFavorite: Bool
    var showPin: Bool

    var point: LocationPoint {
        LocationPoint(lat: lat, lon: lon, name: name)
    }

    var shortPair: String {
        point.shortPair
    }

    func matchesCoordinate(_ other: LocationPoint) -> Bool {
        abs(lat - other.lat) < 1e-6 && abs(lon - other.lon) < 1e-6
    }

    func toDictionary() -> [String: Any] {
        [
            "id": id,
            "lat": lat,
            "lon": lon,
            "name": String(name.prefix(160)),
            "isFavorite": isFavorite,
            "showPin": showPin,
        ]
    }

    static func fromDictionary(_ dict: [String: Any]) -> SavedPlace? {
        guard let point = LocationPoint.fromDictionary(dict) else { return nil }
        let rawId = (dict["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = (rawId?.isEmpty == false) ? rawId! : UUID().uuidString
        let isFavorite = dict["isFavorite"] as? Bool ?? false
        let showPin = dict["showPin"] as? Bool ?? false
        return SavedPlace(
            id: id,
            lat: point.lat,
            lon: point.lon,
            name: point.name,
            isFavorite: isFavorite,
            showPin: showPin
        )
    }
}

/// Splits "Denver · Colorado · United States" into a headline and the region below it.
struct PlaceTitle: Equatable {
    let main: String
    let detail: String?

    init(_ name: String) {
        let parts = name.components(separatedBy: " · ").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        main = parts.first ?? name
        let separator = name.unicodeScalars.contains { (0x3040...0x9FFF).contains($0.value) } ? "，" : ", "
        let rest = parts.dropFirst().joined(separator: separator)
        detail = rest.isEmpty ? nil : rest
    }
}

struct SearchResultItem: Equatable {
    let name: String
    let detail: String
    let lat: Double
    let lon: Double
}

enum ShareLinkParseResult: Equatable {
    case parsed(point: LocationPoint, convertedFromGCJ02: Bool, source: String)
    case needsRedirectResolution(url: URL, fallbackName: String?)
    case unsupportedLink
}

enum SearchQueryIntent: Equatable {
    case empty
    case mapLink(ShareLinkParseResult)
    case localCoordinate(lat: Double, lon: Double)
    case outOfRangeCoordinate
    case malformedCoordinate
    case placeName(String)
}

enum StatusTone: Equatable {
    case neutral
    case busy
    case success
    case error
}

struct StatusMessage: Equatable {
    let title: String
    let detail: String
    let tone: StatusTone
}

enum RestartOutcome: Equatable {
    case initiated
    case cancelled
    case failure(String)
}

// MARK: - Replaceable Map & Search Providers

enum MapCoordinateSystem: String, Equatable {
    case wgs84
    case gcj02

    var displayName: String {
        switch self {
        case .wgs84: return "WGS-84（标准 GPS）"
        case .gcj02: return "GCJ-02（中国大陆自动纠偏）"
        }
    }
}

enum MapSearchEngine: String, Equatable, CaseIterable {
    case appleMaps = "apple_maps"
    case nominatim = "nominatim"

    var displayName: String {
        switch self {
        case .appleMaps: return "Apple 地图"
        case .nominatim: return "OpenStreetMap (Nominatim)"
        }
    }

    var shortName: String {
        switch self {
        case .appleMaps: return "Apple 地图"
        case .nominatim: return "OSM Nominatim"
        }
    }

    var subtitle: String {
        switch self {
        case .appleMaps: return "系统内置 · 国内与海外直连"
        case .nominatim: return "开源全球地址搜索 · WGS-84"
        }
    }
}

struct TileOverlaySpec: Equatable {
    let urlTemplate: String
    let darkURLTemplate: String?
    let subdomains: [String]
    let minZoom: Int
    let maxZoom: Int
    let coordinateSystem: MapCoordinateSystem
    /// The provider answers areas without imagery at a level with an all-black tile rather than an error.
    var blackMeansMissing = false

    func resolvedURL(x: Int, y: Int, z: Int, isDark: Bool) -> URL? {
        let template = (isDark ? darkURLTemplate : nil) ?? urlTemplate
        var out = template
        if out.contains("{s}") {
            guard !subdomains.isEmpty else { return nil }
            let idx = abs(x + y) % subdomains.count
            out = out.replacingOccurrences(of: "{s}", with: subdomains[idx])
        }
        let maxIndex = (z >= 0 && z < 30) ? ((1 << z) - 1) : 0
        let flippedY = max(0, maxIndex - y)
        out = out
            .replacingOccurrences(of: "{z}", with: String(z))
            .replacingOccurrences(of: "{x}", with: String(x))
            .replacingOccurrences(of: "{-y}", with: String(flippedY))
            .replacingOccurrences(of: "{y}", with: String(y))
        return URL(string: out)
    }
}

/// Keeps a tile map visible past the provider's deepest level by enlarging part of the deepest available tile.
enum TileOverzoom {
    static let maximumZoom = 24

    struct Source: Equatable {
        let x: Int
        let y: Int
        let z: Int
        /// The requested tile is cell (column, row) of a `divisions` × `divisions` grid on the source, from its top-left.
        let divisions: Int
        let column: Int
        let row: Int
    }

    static func source(x: Int, y: Int, z: Int, maxZoom: Int) -> Source {
        let levels = max(0, z - maxZoom)
        let divisions = 1 << levels
        return Source(x: x >> levels, y: y >> levels, z: z - levels, divisions: divisions,
                      column: x & (divisions - 1), row: y & (divisions - 1))
    }

    static func isBlack(_ data: Data) -> Bool {
        let side = 16
        guard let decoder = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(decoder, 0, nil),
              let context = CGContext(
                data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return false }
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        guard let pixels = context.data?.bindMemory(to: UInt8.self, capacity: side * side * 4) else { return false }
        return (0..<side * side).allSatisfy { i in (0..<3).allSatisfy { pixels[i * 4 + $0] <= 2 } }
    }

    static func enlarge(_ data: Data, source: Source) -> Data? {
        guard source.divisions > 1 else { return data }
        guard let decoder = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(decoder, 0, nil) else { return nil }
        let cell = CGSize(width: CGFloat(image.width) / CGFloat(source.divisions),
                          height: CGFloat(image.height) / CGFloat(source.divisions))
        guard let context = CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        // Draw the whole tile scaled up and shifted, so edges blend with neighbouring pixels. CGContext's origin is bottom-left.
        let scale = CGFloat(source.divisions)
        context.draw(image, in: CGRect(
            x: -CGFloat(source.column) * cell.width * scale,
            y: -CGFloat(source.divisions - 1 - source.row) * cell.height * scale,
            width: CGFloat(image.width) * scale,
            height: CGFloat(image.height) * scale
        ))
        guard let output = context.makeImage() else { return nil }
        let encoded = NSMutableData()
        guard let encoder = CGImageDestinationCreateWithData(encoded, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(encoder, output, nil)
        return CGImageDestinationFinalize(encoder) ? encoded as Data : nil
    }
}

enum MapProviderKind: Equatable {
    case appleStandard
    case appleHybrid
    case tileOverlay(TileOverlaySpec)
}

enum MapProviderID: String, Equatable, CaseIterable {
    case appleStandard = "apple_standard"
    case appleHybrid = "apple_hybrid"
    case amapStandard = "amap_standard"
    case amapSatellite = "amap_satellite"
    case osmStandard = "osm_standard"
    case googleStandard = "google_standard"
    case googleSatellite = "google_satellite"
    case esriImagery = "esri_imagery"
    case custom = "custom"
}

struct CustomMapProviderConfig: Equatable {
    var name: String
    var urlTemplate: String
    var subdomains: [String]
    var maxZoom: Int
    var coordinateSystem: MapCoordinateSystem

    static func parseSubdomains(_ raw: String) -> [String] {
        raw.split { $0 == "," || $0 == "，" || $0.isWhitespace }
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    static func validated(
        name: String,
        urlTemplate: String,
        subdomainsText: String,
        maxZoom: Int,
        coordinateSystem: MapCoordinateSystem
    ) -> Result<CustomMapProviderConfig, CustomMapConfigError> {
        let trimmedURL = urlTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty else { return .failure(.emptyURL) }
        let lower = trimmedURL.lowercased()
        guard lower.hasPrefix("https://") || lower.hasPrefix("http://") else {
            return .failure(.invalidScheme)
        }
        guard trimmedURL.contains("{z}"),
              trimmedURL.contains("{x}"),
              (trimmedURL.contains("{y}") || trimmedURL.contains("{-y}")) else {
            return .failure(.missingPlaceholders)
        }
        let parsedSubs = parseSubdomains(subdomainsText)
        if trimmedURL.contains("{s}") && parsedSubs.isEmpty {
            return .failure(.missingSubdomains)
        }
        let clampedZoom = min(max(maxZoom, 1), 22)
        let testSpec = TileOverlaySpec(
            urlTemplate: trimmedURL,
            darkURLTemplate: nil,
            subdomains: parsedSubs,
            minZoom: 0,
            maxZoom: clampedZoom,
            coordinateSystem: coordinateSystem
        )
        guard let sampleURL = testSpec.resolvedURL(x: 1, y: 1, z: 2, isDark: false),
              let host = sampleURL.host, !host.isEmpty else {
            return .failure(.invalidURL)
        }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmedName.isEmpty ? "自定义地图" : String(trimmedName.prefix(40))
        return .success(CustomMapProviderConfig(
            name: finalName,
            urlTemplate: trimmedURL,
            subdomains: parsedSubs,
            maxZoom: clampedZoom,
            coordinateSystem: coordinateSystem
        ))
    }

    func toDictionary() -> [String: Any] {
        [
            "name": name,
            "urlTemplate": urlTemplate,
            "subdomains": subdomains.joined(separator: ","),
            "maxZoom": maxZoom,
            "coordinateSystem": coordinateSystem.rawValue,
        ]
    }

    static func fromDictionary(_ dict: [String: Any]) -> CustomMapProviderConfig? {
        guard let urlTemplate = dict["urlTemplate"] as? String else { return nil }
        let name = dict["name"] as? String ?? "自定义地图"
        let subdomainsText = dict["subdomains"] as? String ?? ""
        let maxZoom = (dict["maxZoom"] as? NSNumber)?.intValue ?? 18
        let coordRaw = dict["coordinateSystem"] as? String ?? MapCoordinateSystem.wgs84.rawValue
        let coordSys = MapCoordinateSystem(rawValue: coordRaw) ?? .wgs84
        if case .success(let config) = validated(
            name: name,
            urlTemplate: urlTemplate,
            subdomainsText: subdomainsText,
            maxZoom: maxZoom,
            coordinateSystem: coordSys
        ) {
            return config
        }
        return nil
    }
}

enum CustomMapConfigError: Error, Equatable {
    case emptyURL
    case invalidScheme
    case missingPlaceholders
    case missingSubdomains
    case invalidURL

    var message: String {
        switch self {
        case .emptyURL:
            return "请输入瓦片 URL 模板。"
        case .invalidScheme:
            return "瓦片 URL 必须以 https:// 或 http:// 开头。"
        case .missingPlaceholders:
            return "瓦片 URL 模板必须包含 {z}、{x} 和 {y}（或 {-y}）占位符。"
        case .missingSubdomains:
            return "模板包含 {s} 占位符，请填写至少一个子域（例如 a,b,c 或 1,2,3,4）。"
        case .invalidURL:
            return "瓦片 URL 格式无效，请检查域名和路径。"
        }
    }
}

struct MapProvider: Equatable {
    let id: MapProviderID
    let name: String
    let shortName: String
    let subtitle: String
    let attribution: String
    let symbolName: String
    let kind: MapProviderKind

    var coordinateSystem: MapCoordinateSystem {
        switch kind {
        case .appleStandard, .appleHybrid:
            return .wgs84
        case .tileOverlay(let spec):
            return spec.coordinateSystem
        }
    }

    var usesTileOverlay: Bool {
        if case .tileOverlay = kind { return true }
        return false
    }

    var supportsDarkTileVariant: Bool {
        if case .tileOverlay(let spec) = kind {
            return spec.darkURLTemplate != nil
        }
        return false
    }

    /// Converts canonical WGS-84 GPS coordinates to the coordinate space expected by the map view/tiles.
    func toDisplayCoordinate(lat: Double, lon: Double) -> (lat: Double, lon: Double) {
        switch coordinateSystem {
        case .wgs84:
            return (lat, lon)
        case .gcj02:
            return ChinaCoordinateTransform.wgs84ToGcj02(lat: lat, lon: lon)
        }
    }

    /// Converts a coordinate tapped/dragged on the map view back to canonical WGS-84 GPS coordinates.
    func toWGS84Coordinate(lat: Double, lon: Double) -> (lat: Double, lon: Double) {
        switch coordinateSystem {
        case .wgs84:
            return (lat, lon)
        case .gcj02:
            return ChinaCoordinateTransform.gcj02ToWgs84(lat: lat, lon: lon)
        }
    }
}

enum MapProviderCatalog {
    static let systemProviders: [MapProvider] = [
        MapProvider(
            id: .appleStandard,
            name: "Apple 地图（标准）",
            shortName: "Apple 地图",
            subtitle: "系统原生矢量 · 深色自适应",
            attribution: "",
            symbolName: "map",
            kind: .appleStandard
        ),
        MapProvider(
            id: .appleHybrid,
            name: "Apple 地图（卫星混合）",
            shortName: "Apple 卫星",
            subtitle: "系统原生卫星影像与路网标注",
            attribution: "",
            symbolName: "globe.asia.australia.fill",
            kind: .appleHybrid
        ),
    ]

    static let thirdPartyProviders: [MapProvider] = [
        MapProvider(
            id: .amapStandard,
            name: "高德地图（街道）",
            shortName: "高德地图",
            subtitle: "国内高速高清 · 自动 GCJ-02 纠偏",
            attribution: "© 高德地图",
            symbolName: "map.fill",
            kind: .tileOverlay(TileOverlaySpec(
                urlTemplate: "https://webrd0{s}.is.autonavi.com/appmaptile?lang=zh_cn&size=1&scale=2&style=8&x={x}&y={y}&z={z}",
                darkURLTemplate: nil,
                subdomains: ["1", "2", "3", "4"],
                minZoom: 1,
                maxZoom: 18,
                coordinateSystem: .gcj02
            ))
        ),
        MapProvider(
            id: .amapSatellite,
            name: "高德地图（卫星）",
            shortName: "高德卫星",
            subtitle: "国内高清卫星 · 自动 GCJ-02 纠偏",
            attribution: "© 高德地图",
            symbolName: "globe.asia.australia",
            kind: .tileOverlay(TileOverlaySpec(
                urlTemplate: "https://webst0{s}.is.autonavi.com/appmaptile?style=6&x={x}&y={y}&z={z}",
                darkURLTemplate: nil,
                subdomains: ["1", "2", "3", "4"],
                minZoom: 1,
                maxZoom: 18,
                coordinateSystem: .gcj02
            ))
        ),
        MapProvider(
            id: .osmStandard,
            name: "OpenStreetMap",
            shortName: "OpenStreetMap",
            subtitle: "开源全球街道 · WGS-84 无偏移",
            attribution: "© OpenStreetMap contributors",
            symbolName: "globe",
            kind: .tileOverlay(TileOverlaySpec(
                urlTemplate: "https://tile.openstreetmap.org/{z}/{x}/{y}.png",
                darkURLTemplate: nil,
                subdomains: [],
                minZoom: 0,
                maxZoom: 19,
                coordinateSystem: .wgs84
            ))
        ),
        MapProvider(
            id: .googleStandard,
            name: "Google 地图",
            shortName: "Google 地图",
            subtitle: "全球街道地标 · 需可访问 Google",
            attribution: "© Google",
            symbolName: "map.circle",
            kind: .tileOverlay(TileOverlaySpec(
                urlTemplate: "https://mt{s}.google.com/vt/lyrs=m&hl=zh-CN&x={x}&y={y}&z={z}&scale=2",
                darkURLTemplate: nil,
                subdomains: ["0", "1", "2", "3"],
                minZoom: 0,
                maxZoom: 22,
                coordinateSystem: .gcj02
            ))
        ),
        MapProvider(
            id: .googleSatellite,
            name: "Google 地图（卫星）",
            shortName: "Google 卫星",
            subtitle: "全球高清卫星与路网标注 · 需可访问 Google",
            attribution: "© Google",
            symbolName: "globe.americas.fill",
            kind: .tileOverlay(TileOverlaySpec(
                // Without gl=cn, imagery in mainland China is WGS-84 while its labels are GCJ-02, so they do not line up.
                urlTemplate: "https://mt{s}.google.com/vt/lyrs=y&hl=zh-CN&gl=cn&x={x}&y={y}&z={z}&scale=2",
                darkURLTemplate: nil,
                subdomains: ["0", "1", "2", "3"],
                minZoom: 0,
                maxZoom: 22,
                coordinateSystem: .gcj02,
                blackMeansMissing: true
            ))
        ),
        MapProvider(
            id: .esriImagery,
            name: "Esri 卫星影像",
            shortName: "Esri 卫星",
            subtitle: "全球高清卫星 · WGS-84 免 Key",
            attribution: "© Esri · Maxar",
            symbolName: "camera.aperture",
            kind: .tileOverlay(TileOverlaySpec(
                urlTemplate: "https://server.arcgisonline.com/ArcGIS/rest/services/World_Imagery/MapServer/tile/{z}/{y}/{x}",
                darkURLTemplate: nil,
                subdomains: [],
                minZoom: 0,
                maxZoom: 18,
                coordinateSystem: .wgs84
            ))
        ),
    ]

    static let builtInProviders: [MapProvider] = systemProviders + thirdPartyProviders
    static let defaultProvider: MapProvider = thirdPartyProviders.first { $0.id == .googleSatellite }!

    static func customProvider(from config: CustomMapProviderConfig) -> MapProvider {
        MapProvider(
            id: .custom,
            name: config.name,
            shortName: config.name,
            subtitle: config.coordinateSystem == .gcj02 ? "自定义瓦片 · GCJ-02 纠偏" : "自定义瓦片 · WGS-84",
            attribution: "自定义地图源 · \(config.name)",
            symbolName: "slider.horizontal.3",
            kind: .tileOverlay(TileOverlaySpec(
                urlTemplate: config.urlTemplate,
                darkURLTemplate: nil,
                subdomains: config.subdomains,
                minZoom: 0,
                maxZoom: config.maxZoom,
                coordinateSystem: config.coordinateSystem
            ))
        )
    }

    static func provider(for id: MapProviderID, customConfig: CustomMapProviderConfig?) -> MapProvider {
        if id == .custom, let customConfig {
            return customProvider(from: customConfig)
        }
        return builtInProviders.first { $0.id == id } ?? defaultProvider
    }

    static func resolveStored(providerIDRaw: String?, customDict: [String: Any]?) -> (provider: MapProvider, customConfig: CustomMapProviderConfig?) {
        let custom = customDict.flatMap(CustomMapProviderConfig.fromDictionary)
        let id = providerIDRaw.flatMap(MapProviderID.init(rawValue:)) ?? defaultProvider.id
        return (provider(for: id, customConfig: custom), custom)
    }
}

enum NominatimSearchParser {
    static func parse(data: Data, fallbackQuery: String) -> [SearchResultItem] {
        guard let raw = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return []
        }
        return raw.prefix(6).compactMap { entry in
            guard let latStr = entry["lat"] as? String,
                  let lonStr = entry["lon"] as? String,
                  let lat = Double(latStr),
                  let lon = Double(lonStr),
                  LocationUILogic.isValidCoordinate(lat: lat, lon: lon) else {
                return nil
            }
            let displayName = (entry["display_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let rawName = (entry["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let parts = displayName.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            let name = !rawName.isEmpty ? rawName : (parts.first ?? fallbackQuery)
            let detail: String
            if parts.count > 1 {
                let tail = (parts.first == name) ? Array(parts.dropFirst()) : parts
                detail = tail.prefix(4).joined(separator: " · ")
            } else {
                detail = ""
            }
            return SearchResultItem(
                name: String(name.prefix(160)),
                detail: String(detail.prefix(200)),
                lat: lat,
                lon: lon
            )
        }
    }
}

/// Converts between GCJ-02 (used by Amap/Gaode in mainland China) and WGS-84 (standard GPS / locationd).
enum ChinaCoordinateTransform {
    private static let a = 6378245.0
    private static let ee = 0.00669342162296594323

    /// Ray-casting point-in-polygon check (vertices as (lat, lon)).
    static func pointInPolygon(lat: Double, lon: Double, polygon: [(Double, Double)]) -> Bool {
        guard polygon.count >= 3 else { return false }
        var inside = false
        var j = polygon.count - 1
        for i in 0..<polygon.count {
            let yi = polygon[i].0, xi = polygon[i].1
            let yj = polygon[j].0, xj = polygon[j].1
            let intersects = ((yi > lat) != (yj > lat))
                && (lon < (xj - xi) * (lat - yi) / (yj - yi) + xi)
            if intersects { inside.toggle() }
            j = i
        }
        return inside
    }

    // Simplified Hong Kong SAR polygon tracing Deep Bay / Shenzhen River / Mirs Bay (keeps Shenzhen Futian/Nanshan/Luohu in Mainland China).
    static let hongKongPolygon: [(Double, Double)] = [
        (22.460, 113.970), (22.505, 114.070), (22.525, 114.115), (22.540, 114.225),
        (22.500, 114.440), (22.140, 114.320), (22.150, 113.900), (22.250, 113.830),
        (22.420, 113.920),
    ]

    // Simplified Macau SAR polygon (keeps Zhuhai Gongbei & Hengqin in Mainland China).
    static let macauPolygon: [(Double, Double)] = [
        (22.214, 113.540), (22.214, 113.560), (22.185, 113.565), (22.165, 113.596),
        (22.110, 113.592), (22.112, 113.550), (22.148, 113.547), (22.165, 113.545),
        (22.185, 113.532),
    ]

    // Simplified Taiwan + Penghu polygon.
    static let taiwanPolygon: [(Double, Double)] = [
        (25.320, 121.550), (25.050, 122.050), (22.700, 121.550), (21.850, 120.850),
        (22.550, 120.150), (23.550, 119.350), (24.450, 120.550), (25.150, 121.250),
    ]

    // Simplified Hainan Island polygon.
    static let hainanPolygon: [(Double, Double)] = [
        (20.150, 110.950), (18.100, 110.600), (18.100, 108.600), (19.950, 109.000),
    ]

    // Simplified Mainland China polygon excluding neighboring countries (Korea, Japan/Okinawa, Mongolia, Vietnam, etc.).
    static let mainlandChinaPolygon: [(Double, Double)] = [
        (53.56, 123.30), (51.50, 126.90), (48.40, 134.80), (45.05, 133.15),
        (42.45, 130.65), (41.95, 128.10), (41.40, 126.50), (39.80, 124.20),
        (38.65, 121.15), (37.55, 122.75), (35.50, 120.30), (31.20, 122.40),
        (27.50, 121.20), (24.30, 118.40), (22.50, 115.20), (21.70, 112.80),
        (20.20, 110.50), (20.20, 109.75), (21.45, 108.15), (22.60, 106.75),
        (22.45, 103.95), (21.15, 101.60), (21.95, 99.95),  (24.00, 97.55),
        (28.20, 97.35),  (27.70, 92.00),  (27.95, 86.90),  (30.20, 81.00),
        (34.50, 78.20),  (36.90, 74.80),  (39.50, 73.50),  (42.20, 80.20),
        (45.20, 82.00),  (49.20, 87.30),  (45.00, 91.00),  (42.60, 96.40),
        (41.60, 105.00), (43.50, 111.90), (45.00, 116.50), (46.80, 119.90),
        (48.00, 115.60), (49.90, 116.70), (52.50, 120.20),
    ]

    static func isInHongKong(lat: Double, lon: Double) -> Bool {
        (22.13...22.55).contains(lat) && (113.82...114.45).contains(lon)
            && pointInPolygon(lat: lat, lon: lon, polygon: hongKongPolygon)
    }

    static func isInMacau(lat: Double, lon: Double) -> Bool {
        (22.10...22.22).contains(lat) && (113.52...113.60).contains(lon)
            && pointInPolygon(lat: lat, lon: lon, polygon: macauPolygon)
    }

    static func isInTaiwan(lat: Double, lon: Double) -> Bool {
        (21.80...25.35).contains(lat) && (119.30...122.10).contains(lon)
            && pointInPolygon(lat: lat, lon: lon, polygon: taiwanPolygon)
    }

    /// Returns true for mainland China, accurately excluding Hong Kong, Macau, Taiwan, and neighboring countries.
    static func isInMainlandChina(lat: Double, lon: Double) -> Bool {
        guard (18.0...53.6).contains(lat), (73.4...135.1).contains(lon) else { return false }
        if isInHongKong(lat: lat, lon: lon) || isInMacau(lat: lat, lon: lon) || isInTaiwan(lat: lat, lon: lon) {
            return false
        }
        if pointInPolygon(lat: lat, lon: lon, polygon: hainanPolygon) { return true }
        return pointInPolygon(lat: lat, lon: lon, polygon: mainlandChinaPolygon)
    }

    static func wgs84ToGcj02(lat: Double, lon: Double) -> (lat: Double, lon: Double) {
        guard isInMainlandChina(lat: lat, lon: lon) else { return (lat, lon) }
        let d = delta(lat: lat, lon: lon)
        return (lat + d.lat, lon + d.lon)
    }

    /// Iterative inverse of wgs84ToGcj02 (sub-centimeter round-trip accuracy).
    /// Which side of the border a point is on is decided after undoing the shift: the shift itself can carry a
    /// point several hundred metres across it.
    static func gcj02ToWgs84(lat: Double, lon: Double) -> (lat: Double, lon: Double) {
        // Near Shenzhen and Zhuhai both readings are possible; a point inside these regions is taken as it is.
        if isInHongKong(lat: lat, lon: lon) || isInMacau(lat: lat, lon: lon) || isInTaiwan(lat: lat, lon: lon) { return (lat, lon) }
        guard (17.9...53.7).contains(lat), (73.3...135.2).contains(lon) else { return (lat, lon) }
        var wLat = lat
        var wLon = lon
        for _ in 0..<8 {
            let d = delta(lat: wLat, lon: wLon)
            let dLat = wLat + d.lat - lat
            let dLon = wLon + d.lon - lon
            wLat -= dLat
            wLon -= dLon
            if abs(dLat) < 1e-10 && abs(dLon) < 1e-10 { break }
        }
        // Rounding must not decide for a point exactly on the border line, so its immediate surroundings count too.
        let step = 1e-7
        let isShifted = isInMainlandChina(lat: lat, lon: lon) || [(0, 0), (step, step), (step, -step), (-step, step), (-step, -step)].contains {
            isInMainlandChina(lat: wLat + $0.0, lon: wLon + $0.1)
        }
        guard isShifted else { return (lat, lon) }
        return (wLat, wLon)
    }

    private static func delta(lat: Double, lon: Double) -> (lat: Double, lon: Double) {
        let dLatRaw = transformLat(x: lon - 105.0, y: lat - 35.0)
        let dLonRaw = transformLon(x: lon - 105.0, y: lat - 35.0)
        let radLat = lat / 180.0 * Double.pi
        var magic = sin(radLat)
        magic = 1.0 - ee * magic * magic
        let sqrtMagic = sqrt(magic)
        let dLat = (dLatRaw * 180.0) / ((a * (1.0 - ee)) / (magic * sqrtMagic) * Double.pi)
        let dLon = (dLonRaw * 180.0) / (a / sqrtMagic * cos(radLat) * Double.pi)
        return (dLat, dLon)
    }

    private static func transformLat(x: Double, y: Double) -> Double {
        var ret = -100.0 + 2.0 * x + 3.0 * y + 0.2 * y * y + 0.1 * x * y + 0.2 * sqrt(abs(x))
        ret += (20.0 * sin(6.0 * x * Double.pi) + 20.0 * sin(2.0 * x * Double.pi)) * 2.0 / 3.0
        ret += (20.0 * sin(y * Double.pi) + 40.0 * sin(y / 3.0 * Double.pi)) * 2.0 / 3.0
        ret += (160.0 * sin(y / 12.0 * Double.pi) + 320.0 * sin(y * Double.pi / 30.0)) * 2.0 / 3.0
        return ret
    }

    private static func transformLon(x: Double, y: Double) -> Double {
        var ret = 300.0 + x + 2.0 * y + 0.1 * x * x + 0.1 * x * y + 0.1 * sqrt(abs(x))
        ret += (20.0 * sin(6.0 * x * Double.pi) + 20.0 * sin(2.0 * x * Double.pi)) * 2.0 / 3.0
        ret += (20.0 * sin(x * Double.pi) + 40.0 * sin(x / 3.0 * Double.pi)) * 2.0 / 3.0
        ret += (150.0 * sin(x / 12.0 * Double.pi) + 300.0 * sin(x / 30.0 * Double.pi)) * 2.0 / 3.0
        return ret
    }
}

/// Parses Amap (高德), Apple Maps, and Google Maps share links or pasted share snippets.
enum MapShareLinkParser {
    private static let urlRegex = try! NSRegularExpression(pattern: #"https?://[^\s\u3000<>"'）)】」』》]+"#)
    private static let atCoordRegex = try! NSRegularExpression(pattern: #"@([+-]?\d+(?:\.\d+)?),([+-]?\d+(?:\.\d+)?)"#)
    private static let googleBangRegex = try! NSRegularExpression(pattern: #"!3d([+-]?\d+(?:\.\d+)?)!4d([+-]?\d+(?:\.\d+)?)"#)
    private static let htmlLatLonRegex = try! NSRegularExpression(pattern: #""lat"\s*:\s*"?([+-]?\d+\.\d+)"?[^\}]{0,120}"lo?ng?"\s*:\s*"?([+-]?\d+\.\d+)"?"#)
    private static let htmlLonLatRegex = try! NSRegularExpression(pattern: #""lo?ng?"\s*:\s*"?([+-]?\d+\.\d+)"?[^\}]{0,120}"lat"\s*:\s*"?([+-]?\d+\.\d+)"?"#)
    private static let htmlLocationRegex = try! NSRegularExpression(pattern: #""location"\s*:\s*"([+-]?\d+\.\d+),([+-]?\d+\.\d+)""#)
    private static let htmlNameRegex = try! NSRegularExpression(pattern: #""(?:name|poiname|title)"\s*:\s*"([^"\\]{1,120})""#)

    static let allowedAmapHosts: Set<String> = [
        "surl.amap.com", "uri.amap.com", "ditu.amap.com",
        "m.amap.com", "www.amap.com", "amap.com", "wb.amap.com",
    ]

    static func isAllowedAmapHost(_ host: String) -> Bool {
        let lower = host.lowercased()
        return allowedAmapHosts.contains(lower) || lower.hasSuffix(".amap.com")
    }

    static func extractFirstURL(from text: String) -> (url: URL, surroundingName: String?)? {
        let ns = text as NSString
        guard let match = urlRegex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        var raw = ns.substring(with: match.range)
        while let last = raw.last, ".,;!?。，；！？".contains(last) {
            raw.removeLast()
        }
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", url.host != nil else {
            return nil
        }
        let prefix = ns.substring(to: match.range.location)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let extractedName = extractNameFromSharePrefix(prefix)
        return (url, extractedName)
    }

    private static func extractNameFromSharePrefix(_ prefix: String) -> String? {
        guard !prefix.isEmpty else { return nil }
        var cleaned = prefix
        for marker in ["发现了这个地点：", "发现了这个地点:", "分享的位置：", "分享的位置:", "【", "「"] {
            if let range = cleaned.range(of: marker) {
                cleaned = String(cleaned[range.upperBound...])
            }
        }
        cleaned = cleaned
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "】」』：:,-—")))
        if cleaned.isEmpty || cleaned.count > 80 { return nil }
        return cleaned
    }

    static func parseShareText(_ text: String) -> ShareLinkParseResult? {
        guard let (url, fallbackName) = extractFirstURL(from: text) else { return nil }
        return parseURL(url, fallbackName: fallbackName)
    }

    static func parseURL(_ url: URL, fallbackName: String? = nil) -> ShareLinkParseResult {
        guard let host = url.host?.lowercased() else { return .unsupportedLink }

        if isAllowedAmapHost(host) {
            if let parsed = parseAmapURL(url, fallbackName: fallbackName) {
                return parsed
            }
            var httpsURL = url
            if var comps = URLComponents(url: url, resolvingAgainstBaseURL: false), comps.scheme?.lowercased() == "http" {
                comps.scheme = "https"
                if let upgraded = comps.url { httpsURL = upgraded }
            }
            return .needsRedirectResolution(url: httpsURL, fallbackName: fallbackName)
        }

        if host == "maps.apple.com" {
            if let parsed = parseAppleMapsURL(url, fallbackName: fallbackName) {
                return parsed
            }
            return .unsupportedLink
        }

        if (host == "maps.google.com" || host == "www.google.com" || host == "google.com"),
           (host == "maps.google.com" || url.path.hasPrefix("/maps")) {
            if let parsed = parseGoogleMapsURL(url, fallbackName: fallbackName) {
                return parsed
            }
            return .unsupportedLink
        }

        return .unsupportedLink
    }

    static func parseResolvedAmap(finalURL: URL, htmlBody: String?, fallbackName: String?) -> ShareLinkParseResult? {
        if let direct = parseAmapURL(finalURL, fallbackName: fallbackName) {
            return direct
        }
        guard let htmlBody, !htmlBody.isEmpty else { return nil }
        let ns = htmlBody as NSString
        let range = NSRange(location: 0, length: min(ns.length, 250_000))

        var foundLat: Double?
        var foundLon: Double?

        if let m = htmlLocationRegex.firstMatch(in: htmlBody, range: range),
           let lon = Double(ns.substring(with: m.range(at: 1))),
           let lat = Double(ns.substring(with: m.range(at: 2))),
           LocationUILogic.isValidCoordinate(lat: lat, lon: lon) {
            foundLat = lat
            foundLon = lon
        } else if let m = htmlLatLonRegex.firstMatch(in: htmlBody, range: range),
                  let lat = Double(ns.substring(with: m.range(at: 1))),
                  let lon = Double(ns.substring(with: m.range(at: 2))),
                  LocationUILogic.isValidCoordinate(lat: lat, lon: lon) {
            foundLat = lat
            foundLon = lon
        } else if let m = htmlLonLatRegex.firstMatch(in: htmlBody, range: range),
                  let lon = Double(ns.substring(with: m.range(at: 1))),
                  let lat = Double(ns.substring(with: m.range(at: 2))),
                  LocationUILogic.isValidCoordinate(lat: lat, lon: lon) {
            foundLat = lat
            foundLon = lon
        }

        guard let lat = foundLat, let lon = foundLon else { return nil }
        var name = fallbackName
        if name == nil, let m = htmlNameRegex.firstMatch(in: htmlBody, range: range) {
            let candidate = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !candidate.isEmpty { name = candidate }
        }
        return makeAmapResult(gcjLat: lat, gcjLon: lon, name: name)
    }

    private static func parseAmapURL(_ url: URL, fallbackName: String?) -> ShareLinkParseResult? {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let items = comps.queryItems ?? []
        func param(_ keys: [String]) -> String? {
            for k in keys {
                if let v = items.first(where: { $0.name.lowercased() == k })?.value, !v.isEmpty {
                    return v.removingPercentEncoding ?? v
                }
            }
            return nil
        }

        var name = param(["name", "poiname", "title", "addr"]) ?? fallbackName

        // 1. Explicit lat & lon / lng params
        if let latStr = param(["lat", "latitude"]), let lonStr = param(["lon", "lng", "longitude"]),
           let lat = Double(latStr), let lon = Double(lonStr),
           LocationUILogic.isValidCoordinate(lat: lat, lon: lon) {
            return makeAmapResult(gcjLat: lat, gcjLon: lon, name: name)
        }

        // 2. position=lon,lat or location=lon,lat (Amap URI standard: longitude first)
        if let pos = param(["position", "location", "center"]) {
            let parts = pos.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
            if parts.count >= 2, let lon = Double(parts[0]), let lat = Double(parts[1]),
               LocationUILogic.isValidCoordinate(lat: lat, lon: lon) {
                return makeAmapResult(gcjLat: lat, gcjLon: lon, name: name)
            }
        }

        // 3. p=poiid,lat,lon,name (wb.amap.com redirect format)
        if let pVal = param(["p"]) {
            let parts = pVal.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
            if parts.count >= 3, let first = Double(parts[1]), let second = Double(parts[2]) {
                let (lat, lon) = resolveLatLonOrder(first, second)
                if LocationUILogic.isValidCoordinate(lat: lat, lon: lon) {
                    if name == nil, parts.count >= 4, !parts[3].isEmpty { name = parts[3] }
                    return makeAmapResult(gcjLat: lat, gcjLon: lon, name: name)
                }
            }
        }

        // 4. q=lat,lon or q=lat,lon,name (wb.amap.com/?q=lat,lon,name)
        if let qVal = param(["q"]) {
            let parts = qVal.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
            if parts.count >= 2, let first = Double(parts[0]), let second = Double(parts[1]) {
                let (lat, lon) = resolveLatLonOrder(first, second)
                if LocationUILogic.isValidCoordinate(lat: lat, lon: lon) {
                    if name == nil, parts.count >= 3, !parts[2].isEmpty { name = parts[2] }
                    return makeAmapResult(gcjLat: lat, gcjLon: lon, name: name)
                }
            }
        }

        // 5. Path @lon,lat or @lat,lon
        let fullStr = url.absoluteString
        let ns = fullStr as NSString
        if let m = atCoordRegex.firstMatch(in: fullStr, range: NSRange(location: 0, length: ns.length)),
           let a = Double(ns.substring(with: m.range(at: 1))),
           let b = Double(ns.substring(with: m.range(at: 2))) {
            let (lat, lon) = resolveLatLonOrder(a, b)
            if LocationUILogic.isValidCoordinate(lat: lat, lon: lon) {
                return makeAmapResult(gcjLat: lat, gcjLon: lon, name: name)
            }
        }

        return nil
    }

    private static func resolveLatLonOrder(_ a: Double, _ b: Double) -> (Double, Double) {
        // If first number exceeds latitude bounds (e.g. 116.39, 39.90), it is lon,lat.
        if abs(a) > 90 && abs(b) <= 90 { return (b, a) }
        // Inside China, lon is ~73..135 while lat is ~18..54.
        if a > 60 && b >= 0 && b <= 60 { return (b, a) }
        return (a, b)
    }

    private static func makeAmapResult(gcjLat: Double, gcjLon: Double, name: String?) -> ShareLinkParseResult {
        let title = (name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? String(name!.trimmingCharacters(in: .whitespacesAndNewlines).prefix(160))
            : "高德分享位置"
        return makeGCJ02Result(lat: gcjLat, lon: gcjLon, name: title, source: "高德地图")
    }

    /// Only places in mainland China are moved; everywhere else both systems are the same.
    private static func makeGCJ02Result(lat: Double, lon: Double, name: String, source: String) -> ShareLinkParseResult {
        let final = ChinaCoordinateTransform.gcj02ToWgs84(lat: lat, lon: lon)
        return .parsed(
            point: LocationPoint(
                lat: Double(String(format: "%.6f", final.lat)) ?? final.lat,
                lon: Double(String(format: "%.6f", final.lon)) ?? final.lon,
                name: name
            ),
            convertedFromGCJ02: final.lat != lat || final.lon != lon,
            source: source
        )
    }

    private static func parseAppleMapsURL(_ url: URL, fallbackName: String?) -> ShareLinkParseResult? {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let items = comps.queryItems ?? []
        func param(_ keys: [String]) -> String? {
            for k in keys {
                if let v = items.first(where: { $0.name.lowercased() == k })?.value, !v.isEmpty {
                    return v.removingPercentEncoding ?? v
                }
            }
            return nil
        }
        guard let ll = param(["ll", "coordinate", "sll"]) else { return nil }
        let parts = ll.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, let lat = Double(parts[0]), let lon = Double(parts[1]),
              LocationUILogic.isValidCoordinate(lat: lat, lon: lon) else { return nil }
        let name = param(["q", "name", "address"]) ?? fallbackName ?? "Apple 地图位置"
        return .parsed(
            point: LocationPoint(lat: lat, lon: lon, name: String(name.prefix(160))),
            convertedFromGCJ02: false,
            source: "Apple 地图"
        )
    }

    private static func parseGoogleMapsURL(_ url: URL, fallbackName: String?) -> ShareLinkParseResult? {
        let str = url.absoluteString
        let ns = str as NSString
        let range = NSRange(location: 0, length: ns.length)

        var coords: (Double, Double)?
        // In mainland China, Google's places and street map are in GCJ-02, the satellite pictures are not.
        // A plain q= or ll= pair mostly comes from another app that sends a GPS reading, so it stays as it is.
        var isGCJ02 = false
        if let m = googleBangRegex.firstMatch(in: str, range: range),
           let lat = Double(ns.substring(with: m.range(at: 1))),
           let lon = Double(ns.substring(with: m.range(at: 2))),
           LocationUILogic.isValidCoordinate(lat: lat, lon: lon) {
            coords = (lat, lon)
            isGCJ02 = true
        } else if let m = atCoordRegex.firstMatch(in: str, range: range),
                  let lat = Double(ns.substring(with: m.range(at: 1))),
                  let lon = Double(ns.substring(with: m.range(at: 2))),
                  LocationUILogic.isValidCoordinate(lat: lat, lon: lon) {
            coords = (lat, lon)
            isGCJ02 = !str.contains("!1e3") // satellite view
        } else if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  let q = comps.queryItems?.first(where: { $0.name == "q" || $0.name == "ll" })?.value {
            let parts = q.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
            if parts.count == 2, let lat = Double(parts[0]), let lon = Double(parts[1]),
               LocationUILogic.isValidCoordinate(lat: lat, lon: lon) {
                coords = (lat, lon)
            }
        }
        guard let (lat, lon) = coords else { return nil }
        let title = String((fallbackName ?? "Google 地图位置").prefix(160)), source = "Google 地图"
        if isGCJ02 { return makeGCJ02Result(lat: lat, lon: lon, name: title, source: source) }
        return .parsed(point: LocationPoint(lat: lat, lon: lon, name: title), convertedFromGCJ02: false, source: source)
    }
}

enum LocationUILogic {
    static let privacyDisclosure = "地图与搜索由系统 Apple 地图提供；支持直接粘贴高德 / 苹果 / Google 分享链接。"
    static let invalidCoordinateError = "请输入有效坐标：纬度 −90～90，经度 −180～180。"

    /// Saved places whose name contains the text, ignoring case, accents and character width.
    static func matchingPlaces(_ places: [SavedPlace], query: String) -> [SavedPlace] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        return places.filter { nameMatches($0.name, query: text) }
    }

    static func nameMatches(_ name: String, query: String) -> Bool {
        name.range(of: query.trimmingCharacters(in: .whitespacesAndNewlines), options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) != nil
    }

    /// Like `nameMatches`, but "上海 外滩" also finds 外滩 when its address is in 上海.
    static func resultMatches(name: String, detail: String, query: String) -> Bool {
        if nameMatches(name, query: query) { return true }
        // "上海外滩" written without a space: what is left after the name must be part of the address.
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]
        if !name.isEmpty, let found = query.range(of: name, options: options) {
            let rest = query.replacingCharacters(in: found, with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !rest.isEmpty, nameMatches(detail, query: rest) { return true }
        }
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        return words.contains { nameMatches(name, query: $0) } && words.allSatisfy { nameMatches(name + " " + detail, query: $0) }
    }

    static func disclosureText(mapProvider: MapProvider, searchEngine: MapSearchEngine) -> String {
        if !mapProvider.usesTileOverlay && searchEngine == .appleMaps {
            return privacyDisclosure
        }
        let coordHint = mapProvider.coordinateSystem == .gcj02 ? "（已自动纠偏）" : ""
        return "底图：\(mapProvider.shortName)\(coordHint) · 搜索：\(searchEngine.shortName)；支持粘贴高德 / 苹果 / Google 分享链接。"
    }

    private static let decimalRegex = try! NSRegularExpression(pattern: #"^[+-]?(?:\d+(?:\.\d*)?|\.\d+)$"#)
    private static let splitRegex = try! NSRegularExpression(pattern: #"\s*[,;]\s*|\s+"#)
    private static let degreeRegex = try! NSRegularExpression(pattern: #"[°′″]"#)
    private static let digitRegex = try! NSRegularExpression(pattern: #"\d"#)
    private static let coordLikeRegex = try! NSRegularExpression(
        pattern: #"^[\d.,;\s+\-()\[\]°'"′″NSEW]+$"#,
        options: [.caseInsensitive]
    )

    static func isValidCoordinate(lat: Double, lon: Double) -> Bool {
        lat.isFinite && lon.isFinite && (-90...90).contains(lat) && (-180...180).contains(lon)
    }

    static func normalizeCoord(_ text: String) -> String {
        text.precomposedStringWithCompatibilityMapping
            .replacingOccurrences(of: "−", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func isDecimal(_ text: String) -> Bool {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return decimalRegex.firstMatch(in: text, range: range) != nil
    }

    static func validateFields(latText: String, lonText: String, currentSelection: LocationPoint) -> LocationPoint? {
        let latNorm = normalizeCoord(latText)
        let lonNorm = normalizeCoord(lonText)
        guard isDecimal(latNorm), isDecimal(lonNorm),
              let rawLat = Double(latNorm), let rawLon = Double(lonNorm),
              isValidCoordinate(lat: rawLat, lon: rawLon) else {
            return nil
        }
        let latFormatted = String(format: "%.6f", rawLat)
        let lonFormatted = String(format: "%.6f", rawLon)
        let same = latFormatted == currentSelection.formattedLat && lonFormatted == currentSelection.formattedLon
        guard var roundedLat = Double(latFormatted), var roundedLon = Double(lonFormatted) else { return nil }
        if roundedLat == 0 { roundedLat = 0 }
        if roundedLon == 0 { roundedLon = 0 }
        return LocationPoint(lat: roundedLat, lon: roundedLon, name: same ? currentSelection.name : "坐标选点")
    }

    static func classifySearchQuery(_ rawQuery: String) -> SearchQueryIntent {
        let query = String(rawQuery.trimmingCharacters(in: .whitespacesAndNewlines).prefix(500))
        if query.isEmpty { return .empty }

        // 1. Check pasted map share link (Amap / Apple Maps / Google Maps) first
        if let linkResult = MapShareLinkParser.parseShareText(query) {
            return .mapLink(linkResult)
        }

        // 2. Local coordinate parsing
        let normalized = normalizeCoord(query)
        let ns = normalized as NSString
        let fullRange = NSRange(location: 0, length: ns.length)

        var parts: [String] = []
        var cursor = 0
        for match in splitRegex.matches(in: normalized, range: fullRange) {
            parts.append(ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor)))
            cursor = match.range.location + match.range.length
        }
        parts.append(ns.substring(from: cursor))

        if parts.count == 2 && parts.allSatisfy(isDecimal) {
            if let lat = Double(parts[0]), let lon = Double(parts[1]), isValidCoordinate(lat: lat, lon: lon) {
                return .localCoordinate(lat: lat, lon: lon)
            }
            return .outOfRangeCoordinate
        }

        let hasDegree = degreeRegex.firstMatch(in: normalized, range: fullRange) != nil
        let hasDigit = digitRegex.firstMatch(in: normalized, range: fullRange) != nil
        let onlyCoordChars = coordLikeRegex.firstMatch(in: normalized, range: fullRange) != nil
        if (parts.count > 1 || hasDegree) && hasDigit && onlyCoordChars {
            return .malformedCoordinate
        }

        return .placeName(String(query.prefix(200)))
    }

    static func initialStatus(for selection: LocationPoint, lastOperation: [String: Any]?) -> StatusMessage {
        guard let last = lastOperation else {
            return StatusMessage(title: "尚未应用", detail: "选点不会立即更改系统定位。", tone: .neutral)
        }
        let action = last["action"] as? String
        let lat = (last["lat"] as? NSNumber)?.doubleValue
        let lon = (last["lon"] as? NSNumber)?.doubleValue
        if last["locationLost"] as? Bool == true {
            return StatusMessage(title: "上次应用没有生效", detail: "系统改回了别的定位设置。请先点「恢复定位」，再重新应用。", tone: .error)
        }
        if last["restoring"] as? Bool == true {
            return StatusMessage(title: "上次恢复没有完成", detail: "不能确认定位是否已经恢复，请再点一次「恢复定位」。", tone: .error)
        }
        if last["countryForeignLock"] as? Bool == true, let failure = last["countryFailure"] as? String {
            return StatusMessage(title: action == "restored" ? "上次操作：已恢复定位" : "上次操作：已应用位置", detail: failure, tone: .neutral)
        }
        if let failure = last["countryFailure"] as? String {
            let restoring = last["countryRestoreFailed"] as? Bool == true
            return StatusMessage(title: restoring ? "国家码还没有还原" : "国家码没有同步成功",
                                 detail: "\(failure)可点「\(restoring ? "恢复定位" : "应用位置")」重试。", tone: .error)
        }
        if action == "applied", let lat, let lon,
           abs(lat - selection.lat) < 1e-6 && abs(lon - selection.lon) < 1e-6 {
            return StatusMessage(title: "上次操作：已应用此位置", detail: "可在苹果「地图」中核对实际定位。", tone: .neutral)
        }
        if action == "restored" {
            return StatusMessage(title: "上次操作：已恢复定位", detail: "当前选点尚未应用。", tone: .neutral)
        }
        return StatusMessage(title: "尚未应用", detail: "当前选点尚未写入系统。", tone: .neutral)
    }

    static func sortSavedPlaces(_ places: [SavedPlace]) -> [SavedPlace] {
        let favorites = places.filter { $0.isFavorite }
        let others = places.filter { !$0.isFavorite }
        return favorites + others
    }

    static func mergeSavedPlace(_ places: [SavedPlace], inserting point: LocationPoint, recentLimit: Int = 6) -> [SavedPlace] {
        var remaining = places
        let existingIndex = remaining.firstIndex { $0.matchesCoordinate(point) }
        let updated: SavedPlace
        if let idx = existingIndex {
            var old = remaining.remove(at: idx)
            let isGeneric = (point.name == "地图选点" || point.name == "坐标选点")
            if !(isGeneric && (old.isFavorite || old.showPin)) {
                old.name = String(point.name.prefix(160))
            }
            old.lat = point.lat
            old.lon = point.lon
            updated = old
        } else {
            updated = SavedPlace(
                id: UUID().uuidString,
                lat: point.lat,
                lon: point.lon,
                name: String(point.name.prefix(160)),
                isFavorite: false,
                showPin: false
            )
        }
        remaining.insert(updated, at: 0)
        return pruneSavedPlaces(remaining, recentLimit: recentLimit)
    }

    static func toggleFavorite(in places: [SavedPlace], for point: LocationPoint, customName: String? = nil, recentLimit: Int = 6) -> ([SavedPlace], SavedPlace) {
        var next = places
        if let idx = next.firstIndex(where: { $0.matchesCoordinate(point) }) {
            next[idx].isFavorite.toggle()
            if next[idx].isFavorite {
                next[idx].showPin = true
                if let customName, !customName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    next[idx].name = String(customName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(160))
                }
            }
            let item = next.remove(at: idx)
            next.insert(item, at: 0)
            return (pruneSavedPlaces(next, recentLimit: recentLimit), item)
        }
        let finalName: String
        if let customName, !customName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            finalName = String(customName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(160))
        } else {
            finalName = String(point.name.prefix(160))
        }
        let created = SavedPlace(
            id: UUID().uuidString,
            lat: point.lat,
            lon: point.lon,
            name: finalName,
            isFavorite: true,
            showPin: true
        )
        next.insert(created, at: 0)
        return (pruneSavedPlaces(next, recentLimit: recentLimit), created)
    }

    static func toggleFavorite(in places: [SavedPlace], id: String, recentLimit: Int = 6) -> [SavedPlace] {
        var next = places
        guard let idx = next.firstIndex(where: { $0.id == id }) else { return places }
        next[idx].isFavorite.toggle()
        if next[idx].isFavorite {
            next[idx].showPin = true
        }
        return pruneSavedPlaces(next, recentLimit: recentLimit)
    }

    static func togglePin(in places: [SavedPlace], id: String, recentLimit: Int = 6) -> [SavedPlace] {
        var next = places
        guard let idx = next.firstIndex(where: { $0.id == id }) else { return places }
        next[idx].showPin.toggle()
        return pruneSavedPlaces(next, recentLimit: recentLimit)
    }

    static func renamePlace(in places: [SavedPlace], id: String, newName: String) -> ([SavedPlace], SavedPlace?) {
        let trimmed = String(newName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(160))
        guard !trimmed.isEmpty else { return (places, nil) }
        var next = places
        guard let idx = next.firstIndex(where: { $0.id == id }) else { return (places, nil) }
        next[idx].name = trimmed
        return (next, next[idx])
    }

    static func removePlace(in places: [SavedPlace], id: String) -> [SavedPlace] {
        places.filter { $0.id != id }
    }

    /// Puts a deleted place back where it was, unless the same place was saved again meanwhile.
    static func restorePlace(_ place: SavedPlace, at index: Int, in places: [SavedPlace]) -> [SavedPlace] {
        guard !places.contains(where: { $0.id == place.id || $0.matchesCoordinate(place.point) }) else { return places }
        var next = places
        next.insert(place, at: min(max(index, 0), next.count))
        return sortSavedPlaces(next)
    }

    private static func pruneSavedPlaces(_ places: [SavedPlace], recentLimit: Int) -> [SavedPlace] {
        let kept = places.filter { $0.isFavorite || $0.showPin }
        let ordinary = Array(places.filter { !$0.isFavorite && !$0.showPin }.prefix(recentLimit))
        return sortSavedPlaces(kept + ordinary)
    }

    static func restartOutcome(for status: Int32) -> RestartOutcome {
        switch status {
        case 0:
            return .initiated
        case -128:
            return .cancelled
        case -1743, -1744:
            return .failure("系统未允许自动重启。请点击屏幕左上角  →「重新启动…」，或在「系统设置 → 隐私与安全性 → 自动化」中允许「Mac位置修改」后重试。")
        default:
            return .failure("无法自动发起重启（错误码 \(status)）。请点击屏幕左上角  →「重新启动…」手动重启。")
        }
    }

    /// Strips osascript wrapper prefixes such as "0:123: execution error: ... (1)" before displaying errors to users.
    static func cleanPrivilegedError(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = s.range(of: #"^\d+:\d+:\s*execution error:\s*"#, options: .regularExpression) {
            s.removeSubrange(range)
        }
        if let tail = s.range(of: #"\s*\(\d+\)$"#, options: .regularExpression) {
            s.removeSubrange(tail)
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - v1.4 Beta: Country Code Sync, Helper Response Parsing & Environment Diagnostics

struct CountryCodePreset: Equatable {
    let code: String // "AUTO" or ISO-3166-1 alpha-2 uppercase
    let label: String
    let shortLabel: String

    static let autoCode = "AUTO"

    static let presets: [CountryCodePreset] = [
        CountryCodePreset(code: "AUTO", label: "自动识别（按所选位置）", shortLabel: "自动"),
        CountryCodePreset(code: "US", label: "US · 美国", shortLabel: "US"),
        CountryCodePreset(code: "JP", label: "JP · 日本", shortLabel: "JP"),
        CountryCodePreset(code: "GB", label: "GB · 英国", shortLabel: "GB"),
        CountryCodePreset(code: "CA", label: "CA · 加拿大", shortLabel: "CA"),
        CountryCodePreset(code: "AU", label: "AU · 澳大利亚", shortLabel: "AU"),
        CountryCodePreset(code: "SG", label: "SG · 新加坡", shortLabel: "SG"),
        CountryCodePreset(code: "HK", label: "HK · 香港", shortLabel: "HK"),
        CountryCodePreset(code: "TW", label: "TW · 台湾", shortLabel: "TW"),
        CountryCodePreset(code: "DE", label: "DE · 德国", shortLabel: "DE"),
        CountryCodePreset(code: "KR", label: "KR · 韩国", shortLabel: "KR"),
    ]

    static func normalizedPreference(_ raw: String?) -> String {
        let trimmed = (raw ?? autoCode).trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if trimmed == autoCode { return autoCode }
        if presets.contains(where: { $0.code == trimmed }) { return trimmed }
        if trimmed.count == 2 && trimmed.unicodeScalars.allSatisfy({ $0.value >= 65 && $0.value <= 90 }) {
            return trimmed
        }
        return autoCode
    }
}

enum CoordinateCountryResolver {
    /// Conservative offline fallback for common preset destinations when CLGeocoder is unavailable.
    /// Returns nil for unrecognized/ambiguous locations instead of guessing "US".
    static func fallbackCountryCode(lat: Double, lon: Double) -> String? {
        // 1. Hong Kong, Macau, Taiwan, Mainland China (polygon-accurate so Shenzhen/Shenyang stay CN)
        if ChinaCoordinateTransform.isInHongKong(lat: lat, lon: lon) { return "HK" }
        if ChinaCoordinateTransform.isInMacau(lat: lat, lon: lon) { return "MO" }
        if ChinaCoordinateTransform.isInTaiwan(lat: lat, lon: lon) { return "TW" }
        if ChinaCoordinateTransform.isInMainlandChina(lat: lat, lon: lon) { return "CN" }

        // 2. Singapore
        if (1.15...1.48).contains(lat) && (103.60...104.08).contains(lon) { return "SG" }
        // 3. South Korea (checked strictly BEFORE Japan to avoid overlap)
        if (33.1...38.6).contains(lat) && (124.6...129.6).contains(lon) { return "KR" }
        // 4. Japan (main archipelago east of Korea + Ryukyu/Okinawa)
        if ((30.0...45.6).contains(lat) && (129.65...146.0).contains(lon))
            || ((24.0...29.9).contains(lat) && (122.9...131.5).contains(lon)) {
            return "JP"
        }
        // 5. United Kingdom (excludes Ireland / Dublin west of -5.8 unless Northern Ireland)
        if ((49.9...60.9).contains(lat) && (-5.75...1.8).contains(lon))
            || ((54.05...55.35).contains(lat) && (-8.2...(-5.4)).contains(lon)) {
            return "GB"
        }
        // 6. Germany (trimmed to avoid Zurich / Prague / Luxembourg)
        if (47.55...54.9).contains(lat) && (6.25...14.2).contains(lon) { return "DE" }
        // 7. Australia
        if (-43.8...(-10.5)).contains(lat) && (113.0...153.8).contains(lon) { return "AU" }
        // 8. Canada (north of 49th parallel + Southern Ontario / Quebec corridor)
        if ((49.02...83.2).contains(lat) && (-141.0...(-52.5)).contains(lon))
            || ((43.2...49.02).contains(lat) && (-82.5...(-76.2)).contains(lon))
            || ((45.02...49.02).contains(lat) && (-76.2...(-67.0)).contains(lon)) {
            return "CA"
        }
        // 9. United States (contiguous + Alaska + Hawaii, avoiding Mexico/Canada overlap)
        if ((24.5...49.0).contains(lat) && (-124.8...(-66.9)).contains(lon)
            && !((24.5...32.5).contains(lat) && (-117.5...(-105.0)).contains(lon))
            && !((24.5...25.8).contains(lat) && (-105.0...(-97.2)).contains(lon)))
            || ((51.2...71.5).contains(lat) && (-179.2...(-141.0)).contains(lon))
            || ((18.9...22.3).contains(lat) && (-160.3...(-154.7)).contains(lon)) {
            return "US"
        }
        return nil
    }

    static func resolve(preference: String, geocodedISO: String?, lat: Double, lon: Double) -> String? {
        let pref = CountryCodePreset.normalizedPreference(preference)
        if pref != CountryCodePreset.autoCode { return pref }
        return confirmedISO(geocodedISO) ?? fallbackCountryCode(lat: lat, lon: lon)
    }

    private static func confirmedISO(_ geocodedISO: String?) -> String? {
        guard let iso = geocodedISO?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
              iso.count == 2, iso.unicodeScalars.allSatisfy({ $0.value >= 65 && $0.value <= 90 }) else { return nil }
        return iso
    }

    enum SyncTargetDecision: Equatable {
        case sync(String)
        case skipMainlandChina
        case unknown
    }

    /// Evaluates what overseas country sync should do for a given point & preference.
    static func evaluateSyncTarget(preference: String, geocodedISO: String?, lat: Double, lon: Double) -> SyncTargetDecision {
        let pref = CountryCodePreset.normalizedPreference(preference)
        guard let resolved = resolve(preference: pref, geocodedISO: geocodedISO, lat: lat, lon: lon) else {
            return .unknown
        }
        if pref == CountryCodePreset.autoCode && resolved == "CN" {
            return .skipMainlandChina
        }
        return .sync(resolved)
    }

    /// The country the point lies in when it contradicts a manually chosen target.
    static func manualConflict(preference: String, geocodedISO: String?, lat: Double, lon: Double) -> String? {
        let pref = CountryCodePreset.normalizedPreference(preference)
        guard pref != CountryCodePreset.autoCode,
              let actual = resolve(preference: CountryCodePreset.autoCode, geocodedISO: geocodedISO, lat: lat, lon: lon),
              actual != pref else { return nil }
        return actual
    }

    /// The offline fallback uses rough boxes that cross borders, except for China, Hong Kong, Macau and Taiwan.
    static func isUnconfirmedGuess(preference: String, geocodedISO: String?, lat: Double, lon: Double) -> Bool {
        guard CountryCodePreset.normalizedPreference(preference) == CountryCodePreset.autoCode,
              confirmedISO(geocodedISO) == nil,
              let guess = fallbackCountryCode(lat: lat, lon: lon) else { return false }
        return !["CN", "HK", "MO", "TW"].contains(guess)
    }

    static func effectiveSyncTarget(preference: String, geocodedISO: String?, lat: Double, lon: Double) -> String? {
        if case .sync(let cc) = evaluateSyncTarget(preference: preference, geocodedISO: geocodedISO, lat: lat, lon: lon) {
            return cc
        }
        return nil
    }
}

struct GeoCacheCleanup {
    var removed = 0
    var failed = 0
    var closedMaps = false
    var serviceRefreshed = true

    /// Appended to status texts, so it starts with a comma.
    var note: String {
        var text = removed > 0 ? "，已清理 \(removed) 项地图缓存" : ""
        if failed > 0 { text += "，另有 \(failed) 项地图缓存未能清理" }
        if !serviceRefreshed { text += "，地图后台服务未能刷新（重启 Mac 后会更新）" }
        return text
    }
}

enum TimeZoneAdvice {
    /// Compares the clocks now and half a year later, so zones that only differ in summer are caught.
    static func reminder(system: TimeZone, targetID: String?, now: Date, automatic: Bool) -> String? {
        guard let targetID, let target = TimeZone(identifier: targetID) else { return nil }
        let same = [now, now.addingTimeInterval(182 * 86_400)].allSatisfy {
            system.secondsFromGMT(for: $0) == target.secondsFromGMT(for: $0)
        }
        guard !same else { return nil }
        let mismatch = "系统为 \(system.identifier)，目标位置为 \(target.identifier)。"
        return automatic
            ? "时区暂不一致：\(mismatch)你已开启自动时区，定位生效后系统应会自行更新。"
            : "⚠ 时区不一致：\(mismatch)App 不会修改时区，请在「系统设置 → 通用 → 日期与时间」中调整。"
    }

    /// The switch "使用你的当前位置自动设定时区"; anyone may read this file.
    static func isAutomatic(settings data: Data?) -> Bool {
        guard let data, let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else { return false }
        return plist["Active"] as? Bool == true
    }
}

enum RegionRestorePolicy {
    /// The region setting was changed together with the country code, so it is undone together with it.
    static func shouldRestoreRegion(action: String, baseAction: String, countryRestoreRequested: Bool, country: CountrySyncOutcome) -> Bool {
        if action == "restore" { return true }
        guard baseAction == "applied", countryRestoreRequested else { return false }
        if case .error = country { return false }
        return true
    }
}

/// Checks, after the restart that activates it, whether the last applied location is still in place.
enum PostRestartCheck {
    struct Operation: Equatable {
        let date: Date
        let point: LocationPoint
        let countryCode: String?
        var countryFailure: String? = nil
        let stamp: String
    }

    static func appliedBeforeRestart(lastOperation: [String: Any]?, bootTime: Date) -> Operation? {
        guard let operation = activeOperation(lastOperation: lastOperation, bootTime: bootTime),
              operation.date < bootTime else { return nil }
        return operation
    }

    /// The applied location that the system should be returning right now: refreshed at once, or restarted since.
    static func activeOperation(lastOperation: [String: Any]?, bootTime: Date) -> Operation? {
        guard let last = lastOperation, last["action"] as? String == "applied",
              // An unfinished restore may already have brought the real location back.
              last["locationLost"] == nil, last["restoring"] == nil,
              let point = LocationPoint.fromDictionary(last),
              let stamp = last["date"] as? String,
              let date = ISO8601DateFormatter().date(from: stamp),
              date < bootTime || last["serviceRefreshed"] as? Bool == true else { return nil }
        return Operation(date: date, point: point, countryCode: last["countryCode"] as? String,
                         countryFailure: last["countryFailure"] as? String, stamp: stamp)
    }

    /// Why nothing is checked although a location was applied. An alert that is only switched on would look like protection.
    static func pausedReason(lastOperation: [String: Any]?, bootTime: Date) -> String? {
        guard let last = lastOperation, activeOperation(lastOperation: last, bootTime: bootTime) == nil else { return nil }
        if last["restoring"] != nil || last["locationLost"] != nil { return "偏离提醒已暂停，重新应用成功后才会继续。" }
        return last["action"] as? String == "applied" ? "偏离提醒会在重启 Mac 后开始工作。" : nil
    }

    /// `mapsUseChina` is what Apple Maps itself concluded. The locked file only shows what this app wrote into it.
    static func countryProblem(expected: String?, present: Bool, locked: Bool, combined: [String], wifi: [String], mapsUseChina: Bool = false) -> String? {
        guard let expected else { return nil }
        guard present else { return "系统国家码文件已不存在，\(expected) 不再生效。" }
        let others = Set(combined + wifi).subtracting([expected]).sorted()
        if !others.isEmpty { return "系统国家码中出现了 \(others.joined(separator: "、"))，不再是 \(expected)。" }
        if combined.isEmpty { return "无法读取系统国家码，不能确认 \(expected) 是否仍然有效。" }
        guard locked else { return "系统国家码仍是 \(expected)，但文件已被解锁，可能会被附近 Wi-Fi 改掉。" }
        return mapsUseChina && expected != "CN" ? "国家码文件仍锁定为 \(expected)，但苹果地图仍按中国大陆工作，说明系统没有完全采用它。" : nil
    }

    static func distance(_ point: LocationPoint, lat: Double, lon: Double) -> Double {
        let radians = Double.pi / 180
        let a = pow(sin((lat - point.lat) * radians / 2), 2)
            + cos(point.lat * radians) * cos(lat * radians) * pow(sin((lon - point.lon) * radians / 2), 2)
        return 2 * 6_371_000 * asin(min(1, sqrt(a)))
    }

    static func isNear(_ point: LocationPoint, lat: Double, lon: Double) -> Bool {
        distance(point, lat: lat, lon: lon) <= 100
    }
}

/// What a series of location checks has shown. Only changes are worth interrupting the user for.
enum DriftState: Equatable {
    case matching
    case drifted
    case unreadable(Int)

    static func next(after previous: DriftState, isNear: Bool?) -> DriftState {
        guard let isNear else {
            // An alarm stays until a reading clears it.
            if previous == .drifted { return .drifted }
            if case .unreadable(let count) = previous { return .unreadable(count + 1) }
            return .unreadable(1)
        }
        return isNear ? .matching : .drifted
    }

    static func notice(from previous: DriftState, to next: DriftState, place: String) -> StatusMessage? {
        guard previous != next else { return nil }
        switch next {
        case .drifted:
            return StatusMessage(title: "系统定位已偏离", detail: "系统现在返回的位置不在「\(place)」附近，可能正在暴露真实位置。请重新应用，或先关闭定位服务。", tone: .error)
        case .unreadable(2):
            return StatusMessage(title: "偏离提醒暂时无法工作", detail: "连续两次没有读到系统位置，不能确认是否偏离。请检查本 App 的定位权限和定位服务是否开启。", tone: .error)
        case .matching where previous == .drifted:
            return StatusMessage(title: "系统定位已回到所选位置", detail: "系统现在返回的位置就在「\(place)」附近。", tone: .success)
        default:
            return nil
        }
    }
}

enum CountrySyncOutcome: Equatable {
    case none
    case applied(String)
    case restored
    case skippedMissing
    case error(String)
}

/// Whether the running location service already uses the new settings.
enum LocationServiceOutcome: Equatable {
    case unchanged
    case refreshed
    case pending(String)
    case lost // the system put older settings back
}

struct ParsedHelperOutcome: Equatable {
    let baseAction: String // "applied", "restored", "nothing", "location_error"
    let locationError: String?
    let country: CountrySyncOutcome
    let service: LocationServiceOutcome
    let countryService: LocationServiceOutcome

    init(baseAction: String, locationError: String? = nil, country: CountrySyncOutcome, service: LocationServiceOutcome = .unchanged, countryService: LocationServiceOutcome = .unchanged) {
        self.countryService = countryService
        self.service = service
        self.baseAction = baseAction
        self.locationError = locationError
        self.country = country
    }
}

enum HelperResponseParser {
    static func parse(_ raw: String) -> ParsedHelperOutcome? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // The helper never puts "|" inside a message.
        var parts = trimmed.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        func takeService(_ name: String) -> LocationServiceOutcome {
            guard parts.count > 1, let last = parts.last else { return .unchanged }
            if last == "\(name)_refreshed" {
                parts.removeLast()
                return .refreshed
            }
            if last == "\(name)_lost" {
                parts.removeLast()
                return .lost
            }
            if last.hasPrefix("\(name)_pending:") {
                parts.removeLast()
                return .pending(String(last.dropFirst("\(name)_pending:".count)))
            }
            return .unchanged
        }
        let service = takeService("service")
        let countryService = takeService("country")
        guard parts.count <= 2 else { return nil }
        let first = parts[0]

        let base: String
        let locErr: String?
        if first.hasPrefix("location_error:") {
            base = "location_error"
            locErr = String(first.dropFirst("location_error:".count))
        } else if ["applied", "restored", "nothing"].contains(first) {
            base = first
            locErr = nil
        } else {
            return nil
        }

        guard parts.count == 2 else {
            return ParsedHelperOutcome(baseAction: base, locationError: locErr, country: .none, service: service, countryService: countryService)
        }
        let suffix = parts[1]
        if suffix.hasPrefix("country_applied:") {
            let code = String(suffix.dropFirst("country_applied:".count))
            return ParsedHelperOutcome(baseAction: base, locationError: locErr, country: .applied(code), service: service, countryService: countryService)
        }
        if suffix == "country_restored" {
            return ParsedHelperOutcome(baseAction: base, locationError: locErr, country: .restored, service: service, countryService: countryService)
        }
        if suffix == "country_skipped_missing" {
            return ParsedHelperOutcome(baseAction: base, locationError: locErr, country: .skippedMissing, service: service, countryService: countryService)
        }
        if suffix.hasPrefix("country_error:") {
            let err = String(suffix.dropFirst("country_error:".count))
            return ParsedHelperOutcome(baseAction: base, locationError: locErr, country: .error(err), service: service, countryService: countryService)
        }
        return nil
    }
}

/// How one run of the helper ended.
enum HelperRun: Equatable {
    case notStarted(String?) // nothing ran as root; there is no message when the user cancelled
    case failed(String)      // no result: the helper may have stopped partway
    case finished(ParsedHelperOutcome)

    init(status: Int32, text: String) {
        let message = LocationUILogic.cleanPrivilegedError(text)
        if status == 0, let outcome = HelperResponseParser.parse(text) {
            self = .finished(outcome)
        } else if status == 0 {
            self = .failed("未收到完整成功结果，请检查后重试。" + (message.isEmpty ? "" : "\n" + message))
        } else if text.contains("(-128)") {
            self = .notStarted(nil)
        } else if ["(-60005)", "(-60006)", "(-60007)"].contains(where: text.contains) {
            self = .notStarted(message) // errAuthorizationDenied and its neighbours, such as a wrong password
        } else {
            self = .failed(message.isEmpty ? "操作失败，请重试。" : message)
        }
    }
}

/// What the panel says after the helper finished, and whether a restart is still needed.
enum OperationResult {
    /// Adds a note such as "，系统地区已还原为 …" to a message that may already end with "。".
    static func adding(_ note: String, to message: String) -> String {
        guard !note.isEmpty else { return message }
        var text = message
        while text.hasSuffix("。") || text.hasSuffix("\n") { text.removeLast() }
        return text + note + "。"
    }

    struct Notes {
        var region = ""        // system region switched or put back
        var regionChanged = false
        var cache = ""
        var locked = ""        // a lock this app has no backup for
    }

    static func summary(_ outcome: ParsedHelperOutcome, notes: Notes) -> (status: StatusMessage, needsRestart: Bool) {
        let live = outcome.service == .refreshed
        let place: String
        switch outcome.service {
        case .refreshed: place = "定位服务已刷新，可打开苹果「地图」核对"
        case .pending(let reason): place = "定位服务没有自动刷新（\(reason)），定位要重启 Mac 后才生效"
        case .unchanged, .lost: place = "定位要重启 Mac 后才生效"
        }
        let countryLive = outcome.countryService == .refreshed
        let countryWhen: String
        switch outcome.countryService {
        case .refreshed: countryWhen = "国家码已生效，已打开的 App 重新打开后会读到新值" + (notes.regionChanged ? "；系统地区要重启 Mac 后才完全生效" : "")
        case .pending(let reason): countryWhen = "国家码服务没有自动刷新（\(reason)），重启 Mac 后完全生效"
        case .unchanged, .lost: countryWhen = "重启 Mac 后生效"
        }
        let countryRestart = !countryLive || notes.regionChanged
        let countryWaits = countryLive ? "系统地区待重启" : "国家码待重启"
        let extra = notes.region + notes.cache + notes.locked
        func result(_ title: String, _ detail: String, _ tone: StatusTone, restart: Bool) -> (status: StatusMessage, needsRestart: Bool) {
            (StatusMessage(title: title, detail: detail, tone: tone), restart)
        }

        switch outcome.baseAction {
        case "location_error":
            let error = outcome.locationError ?? "定位恢复失败"
            switch outcome.country {
            case .restored:
                return result("定位恢复失败", "\(error)\n国家码已解锁并还原\(extra)。\(countryWhen)。", .error, restart: countryRestart)
            case .error(let message):
                return result("定位恢复失败", adding(notes.region, to: "\(error)\n国家码也没有还原：\(message)"), .error, restart: notes.regionChanged)
            default:
                return result("定位恢复失败", adding(extra, to: error), .error, restart: notes.regionChanged)
            }
        case "nothing":
            switch outcome.country {
            case .restored:
                return result(countryRestart ? "国家码已还原 · 请重启" : "国家码已还原", "没有发现定位备份，定位没有改动。国家码已解锁并还原\(extra)。\(countryWhen)。", .success, restart: countryRestart)
            case .error(let message):
                return result("国家码恢复失败", adding(notes.region, to: "没有发现定位备份，国家码也没有还原：\(message)"), .error, restart: notes.regionChanged)
            default:
                return notes.regionChanged
                    ? result("系统地区已还原 · 请重启", "没有发现定位备份，定位没有改动\(extra)。重启 Mac 后生效。", .success, restart: true)
                    : result("没有可恢复的备份", "没有发现本 App 的定位备份，此次没有修改定位\(extra)。", .neutral, restart: false)
            }
        default:
            break
        }

        let applied = outcome.baseAction == "applied"
        let done = applied ? "定位已更新" : "定位已恢复"
        if outcome.service == .lost {
            var detail = "写入后系统又改回了别的定位设置，重启也不会生效，请不要当作已受保护。请先点「恢复定位」，再重新应用。"
            switch outcome.country {
            case .applied(let code): detail += "国家码已锁定为 \(code)。\(countryWhen)。"
            case .restored: detail += "国家码已解锁并还原。\(countryWhen)。"
            case .error(let message): detail += "国家码也没有处理成功：\(message)"
            case .none, .skippedMissing: break
            }
            let countryWaiting = outcome.country == .restored || { if case .applied = outcome.country { return true } else { return false } }()
            return result("定位没有生效", detail + extra, .error, restart: notes.regionChanged || (countryWaiting && !countryLive))
        }
        switch outcome.country {
        case .applied(let code):
            return result(!live ? "定位与国家码已写入 · 请重启" : countryRestart ? "\(done) · \(countryWaits)" : "定位与国家码已更新",
                          "\(place)。国家码已锁定为 \(code)\(extra)。\(countryWhen)。", .success, restart: !live || countryRestart)
        case .restored:
            return result(!live ? "\(applied ? "定位已写入" : "定位已恢复") · 国家码已还原 · 请重启" : countryRestart ? "\(done) · \(countryWaits)" : "\(done) · 国家码已还原",
                          "\(place)。国家码已解锁并还原\(extra)。\(countryWhen)。", .success, restart: !live || countryRestart)
        case .error(let message):
            return result("\(live ? done : applied ? "定位已写入" : "定位已恢复") · 国家码处理失败",
                          "\(place)\(extra)。国家码没有处理成功：\(message)", .error, restart: !live || notes.regionChanged)
        case .skippedMissing, .none:
            let skipped = outcome.country == .skippedMissing ? "。系统还没有国家码文件，已跳过国家码" : ""
            let restart = !live || notes.regionChanged
            let title = live ? (notes.regionChanged ? "\(done) · 系统地区待重启" : done) : applied ? "定位已写入 · 请重启" : "定位已恢复 · 请重启"
            return result(title, "\(place)\(skipped)\(extra)。", .success, restart: restart)
        }
    }

    enum CountryRequest: Equatable {
        case apply(String)
        case keep
        case restore
    }

    private static let countryKeys = ["countryCode", "countryFailure", "countryRestoreFailed", "countryForeignLock"]

    /// The record while the helper runs. Even a forced quit in the middle of a restore must not leave one that looks
    /// like an applied location, because the place that is then read could be the real one.
    static func started(_ action: String, previous: [String: Any]?) -> [String: Any]? {
        guard action == "restore" else { return previous }
        return (previous ?? ["action": "restored"]).merging(["restoring": true]) { $1 }
    }

    /// The record after a run without a result. `previous` is the one from before the run, which may itself be unfinished.
    static func stopped(_ run: HelperRun, action: String, previous: [String: Any]?) -> [String: Any]? {
        guard case .failed(let message) = run else { return previous }
        var record = started(action, previous: previous)
        if action == "restore", message.contains("国家码恢复失败") {
            record?["countryFailure"] = "上次还原国家码失败。"
            record?["countryRestoreFailed"] = true
        }
        return record
    }

    /// The record that later launches use to check whether location and country code are what the user was told.
    static func record(
        _ outcome: ParsedHelperOutcome, request: CountryRequest, lockedWithoutBackup: Bool, previous: [String: Any]?
    ) -> [String: Any]? {
        var record: [String: Any]
        if outcome.baseAction == "location_error" {
            // Nobody can tell where the system is now: the place stays on record, as an unfinished restore.
            record = started("restore", previous: previous) ?? [:]
        } else {
            record = ["action": outcome.baseAction == "applied" ? "applied" : "restored"]
        }
        if outcome.service == .refreshed { record["serviceRefreshed"] = true }
        if outcome.service == .lost { record["locationLost"] = true }
        func restoreFailed(_ message: String) {
            record["countryFailure"] = message
            record["countryRestoreFailed"] = true
        }
        switch request {
        case .apply(let wanted):
            switch outcome.country {
            case .applied(let code): record["countryCode"] = code
            case .error(let message):
                record["countryFailure"] = "上次同步到 \(wanted) 失败：\(message)"
                // Trying again cannot work before the other tool removes its lock.
                if message.contains("已被其他工具锁定") { record["countryForeignLock"] = true }
            default: record["countryFailure"] = "上次没有同步到 \(wanted)：系统当时还没有国家码文件。"
            }
        case .keep:
            // An earlier lock stays in place, and so does one that could not be removed.
            for key in countryKeys { record[key] = previous?[key] }
        case .restore:
            if outcome.country == .restored { countryKeys.forEach { record[$0] = nil } }
            else if case .error(let message) = outcome.country { restoreFailed("上次还原国家码失败：\(message)") }
            else if lockedWithoutBackup {
                restoreFailed("国家码文件仍被锁定，但没有本 App 的备份，因此没有还原。请用当初锁定它的工具解锁。")
                record["countryForeignLock"] = true
            }
        }
        // Nothing happened to the location, so only a country problem is worth remembering.
        if outcome.baseAction == "nothing", record["countryFailure"] == nil { return nil }
        return record
    }
}

/// What still waits for a restart. Kept between launches, because a later change may only finish part of it.
enum PendingRestart: String, CaseIterable {
    case location, country, region

    var label: String {
        switch self {
        case .location: return "定位"
        case .country: return "国家码"
        case .region: return "系统地区"
        }
    }

    static func update(_ previous: Set<PendingRestart>, after outcome: ParsedHelperOutcome, regionChanged: Bool) -> Set<PendingRestart> {
        var next = previous
        if ["applied", "restored"].contains(outcome.baseAction) {
            if outcome.service == .refreshed || outcome.service == .lost { next.remove(.location) } else { next.insert(.location) }
        }
        switch outcome.country {
        case .applied, .restored:
            if outcome.countryService == .refreshed { next.remove(.country) } else { next.insert(.country) }
        default:
            break
        }
        if regionChanged { next.insert(.region) }
        return next
    }

    static func stored(_ items: Set<PendingRestart>, date: Date) -> [String: Any] {
        ["items": items.map(\.rawValue).sorted(), "date": date]
    }

    static func load(_ stored: [String: Any]?, bootTime: Date) -> Set<PendingRestart> {
        guard let date = stored?["date"] as? Date, date > bootTime else { return [] }
        return Set((stored?["items"] as? [String] ?? []).compactMap(PendingRestart.init))
    }

    /// Mentions what an earlier change left behind when this one needs no restart itself.
    static func note(_ items: Set<PendingRestart>) -> String {
        items.isEmpty ? "" : "\n之前更改的\(allCases.filter(items.contains).map(\.label).joined(separator: "和"))仍需重启 Mac 才完全生效。"
    }
}

enum ActiveTileGroupStatus: Equatable {
    case missing
    case chinaAutoNavi
    case international
    case unknown(sizeBytes: Int)
}

enum ProxyModeKind: Equatable {
    case systemProxyOnly
    case tunActive
    case tunAndSystemProxy
    case directOrRouter

    var label: String {
        switch self {
        case .systemProxyOnly: return "仅系统 HTTP/SOCKS 代理（未开 TUN）"
        case .tunActive: return "已开启 TUN / VPN 虚拟网卡"
        case .tunAndSystemProxy: return "已开 TUN + 系统代理（Surge 建议关系统代理）"
        case .directOrRouter: return "直连或旁路由透明网关"
        }
    }
}

enum ProxyModeClassifier {
    static func classify(
        httpEnabled: Bool,
        httpsEnabled: Bool,
        socksEnabled: Bool,
        pacEnabled: Bool,
        activeIPv4UtunCount: Int
    ) -> ProxyModeKind {
        let hasSystemProxy = httpEnabled || httpsEnabled || socksEnabled || pacEnabled
        if activeIPv4UtunCount > 0 {
            return hasSystemProxy ? .tunAndSystemProxy : .tunActive
        }
        if hasSystemProxy { return .systemProxyOnly }
        return .directOrRouter
    }

    /// Detects Clash / Mihomo / Surge Fake-IP pool (198.18.0.0/15).
    static func isFakeIPv4(_ address: String) -> Bool {
        let parts = address.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".")
        guard parts.count == 4,
              let a = Int(parts[0]), let b = Int(parts[1]),
              let c = Int(parts[2]), let d = Int(parts[3]),
              (0...255).contains(c), (0...255).contains(d) else { return false }
        return a == 198 && (b == 18 || b == 19)
    }
}

struct NetworkProbeResults: Equatable {
    let pepGcc: String?
    let mapsTileReachable: Bool?
    let siriReachable: Bool?
    let pccRelayReachable: Bool?
    let chatgptReachable: Bool?
    let fakeIPDetected: Bool
    let proxyMode: ProxyModeKind

    init(
        pepGcc: String?,
        mapsTileReachable: Bool?,
        siriReachable: Bool?,
        pccRelayReachable: Bool? = nil,
        chatgptReachable: Bool? = nil,
        fakeIPDetected: Bool = false,
        proxyMode: ProxyModeKind
    ) {
        self.pepGcc = pepGcc
        self.mapsTileReachable = mapsTileReachable
        self.siriReachable = siriReachable
        self.pccRelayReachable = pccRelayReachable
        self.chatgptReachable = chatgptReachable
        self.fakeIPDetected = fakeIPDetected
        self.proxyMode = proxyMode
    }
}

enum PreflightAssessment: Equatable {
    case safe
    case risky(reasons: [String])
}

enum RegionLocaleHelper {
    /// Builds a target AppleLocale identifier that switches only the region while keeping the user's UI language.
    static func targetLocale(currentLocale: String, targetRegion rawRegion: String) -> String {
        let region = rawRegion.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard region.count == 2, region.unicodeScalars.allSatisfy({ $0.value >= 65 && $0.value <= 90 }) else {
            return currentLocale
        }
        let base = currentLocale.split(separator: "@", maxSplits: 1).first.map(String.init) ?? currentLocale
        let langPart = base.split(separator: "_", maxSplits: 1).first.map(String.init) ?? "en"
        let normalizedLang: String
        if langPart.lowercased() == "zh" {
            let upper = base.uppercased()
            if upper.contains("HANT") || upper.contains("_TW") || upper.contains("_HK") || upper.contains("_MO") {
                normalizedLang = "zh-Hant"
            } else {
                normalizedLang = "zh-Hans"
            }
        } else {
            normalizedLang = langPart.isEmpty ? "en" : langPart
        }
        return "\(normalizedLang)_\(region)"
    }

    static let proxyRulesSnippet = """
    # MacGPS 推荐代理规则（Clash / Mihomo / Surge / Shadowrocket 通用）
    # 重要：
    # 1. 请放到所有 DIRECT / Apple-CN / GEOIP,CN 规则之前，把 PROXY 改为你的美区/海外节点组名
    # 2. 请务必开启 TUN / 增强模式，并确认所选节点已开启 UDP 转发（Siri 与照片 AI 扩图依赖 UDP/QUIC）
    # 3. 请勿对以下 Apple 域名开启 MITM 解密

    # --- Apple 地图与定位（去除高德标 / 防止黑格）---
    DOMAIN-SUFFIX,ls.apple.com,PROXY

    # --- Apple News ---
    DOMAIN-SUFFIX,news-edge.apple.com,PROXY
    DOMAIN-SUFFIX,news-events.apple.com,PROXY

    # --- Siri 与 Apple Intelligence 私有云计算 (PCC / OHTTP 中继) ---
    DOMAIN,guzzoni.apple.com,PROXY
    DOMAIN-SUFFIX,smoot.apple.com,PROXY
    DOMAIN-SUFFIX,siri.apple.com,PROXY
    DOMAIN-SUFFIX,cp4.cloudflare.com,PROXY
    DOMAIN-SUFFIX,apple-relay.apple.com,PROXY
    DOMAIN-SUFFIX,apple-relay.cloudflare.com,PROXY
    DOMAIN-SUFFIX,apple-relay.fastly-edge.com,PROXY
    DOMAIN-SUFFIX,apple-relay.mask.apple-dns.net,PROXY
    DOMAIN-SUFFIX,mask.icloud.com,PROXY
    DOMAIN-SUFFIX,mask-h2.icloud.com,PROXY
    DOMAIN-SUFFIX,mask-api.icloud.com,PROXY
    DOMAIN-SUFFIX,mask-api.fe.apple-dns.net,PROXY
    DOMAIN-SUFFIX,mask.apple-dns.net,PROXY
    DOMAIN-SUFFIX,mask-t.apple-dns.net,PROXY

    # --- Siri ChatGPT 扩展（OpenAI）---
    DOMAIN-SUFFIX,openai.com,PROXY
    DOMAIN-SUFFIX,chatgpt.com,PROXY
    DOMAIN-SUFFIX,oaiusercontent.com,PROXY

    # --- iCloud 网关（注：云上贵州国区 Apple ID 如需保持 iCloud 同步直连，可注释以下两行）---
    DOMAIN-SUFFIX,gateway.icloud.com,PROXY
    DOMAIN-SUFFIX,apple-cloudkit.com,PROXY

    # --- Clash Verge / Mihomo / Surge 建议追加以下系统进程规则（防止进程直连 17.0.0.0/8）---
    # PROCESS-NAME,assistantd,PROXY
    # PROCESS-NAME,Siri,PROXY
    # PROCESS-NAME,SiriPreferenceExtension,PROXY
    # PROCESS-NAME,BlackPowderInferenceExtension,PROXY
    # PROCESS-NAME,generativeexperiencesd,PROXY
    # PROCESS-NAME,modelmanagerd,PROXY

    # --- 如开启 Clash fake-ip 且 Siri/照片 AI 超时，建议加入 fake-ip-filter ---
    # - '*.apple-relay.*'
    # - 'cp4.cloudflare.com'
    # - '*.icloud.com'
    # - 'guzzoni.apple.com'
    # - 'smoot.apple.com'
    """
}

struct RegionDiagnosticsSnapshot: Equatable {
    let localeIdentifier: String
    let systemRegionCode: String
    let pepGcc: String?
    let countrydCombined: [String]
    let countrydWiFi: [String]
    let countrydGeoIP: [String]
    let countrydLocked: Bool
    let countrydPresent: Bool
    let geoServicesCountryCode: String?
    let tileGroupStatus: ActiveTileGroupStatus
    let mapsTileReachable: Bool?
    let siriReachable: Bool?
    let pccRelayReachable: Bool?
    let chatgptReachable: Bool?
    let fakeIPDetected: Bool
    let proxyMode: ProxyModeKind
    let osVersionString: String
    let amfiBypassDetected: Bool
    let hasRegionSpoofKext: Bool
    let primaryLanguage: String

    init(
        localeIdentifier: String,
        systemRegionCode: String,
        pepGcc: String?,
        countrydCombined: [String],
        countrydWiFi: [String],
        countrydGeoIP: [String],
        countrydLocked: Bool,
        countrydPresent: Bool,
        geoServicesCountryCode: String?,
        tileGroupStatus: ActiveTileGroupStatus = .missing,
        mapsTileReachable: Bool? = nil,
        siriReachable: Bool? = nil,
        pccRelayReachable: Bool? = nil,
        chatgptReachable: Bool? = nil,
        fakeIPDetected: Bool = false,
        proxyMode: ProxyModeKind = .directOrRouter,
        osVersionString: String = "",
        amfiBypassDetected: Bool = false,
        hasRegionSpoofKext: Bool = false,
        primaryLanguage: String = ""
    ) {
        self.localeIdentifier = localeIdentifier
        self.systemRegionCode = systemRegionCode
        self.pepGcc = pepGcc
        self.countrydCombined = countrydCombined
        self.countrydWiFi = countrydWiFi
        self.countrydGeoIP = countrydGeoIP
        self.countrydLocked = countrydLocked
        self.countrydPresent = countrydPresent
        self.geoServicesCountryCode = geoServicesCountryCode
        self.tileGroupStatus = tileGroupStatus
        self.mapsTileReachable = mapsTileReachable
        self.siriReachable = siriReachable
        self.pccRelayReachable = pccRelayReachable
        self.chatgptReachable = chatgptReachable
        self.fakeIPDetected = fakeIPDetected
        self.proxyMode = proxyMode
        self.osVersionString = osVersionString
        self.amfiBypassDetected = amfiBypassDetected
        self.hasRegionSpoofKext = hasRegionSpoofKext
        self.primaryLanguage = primaryLanguage
    }
}

struct AITroubleshootingContext: Equatable {
    let appVersion: String
    let architecture: String
    let syncCountryEnabled: Bool
    let targetCountryPreference: String
    let resolvedTargetCountry: String?
    let lastOperationAction: String?
    let recentErrorTitle: String?
    let recentErrorDetail: String?
    let preflightWarnings: [String]

    init(
        appVersion: String,
        architecture: String,
        syncCountryEnabled: Bool,
        targetCountryPreference: String,
        resolvedTargetCountry: String? = nil,
        lastOperationAction: String? = nil,
        recentErrorTitle: String? = nil,
        recentErrorDetail: String? = nil,
        preflightWarnings: [String] = []
    ) {
        self.appVersion = appVersion
        self.architecture = architecture
        self.syncCountryEnabled = syncCountryEnabled
        self.targetCountryPreference = targetCountryPreference
        self.resolvedTargetCountry = resolvedTargetCountry
        self.lastOperationAction = lastOperationAction
        self.recentErrorTitle = recentErrorTitle
        self.recentErrorDetail = recentErrorDetail
        self.preflightWarnings = preflightWarnings
    }
}

enum RegionDiagnosticsReader {
    static let newsSupportedRegions: Set<String> = ["US", "GB", "CA", "AU"]

    static func parseCountrydData(_ data: Data) -> (combined: [String], wifi: [String], geoIP: [String])? {
        guard let obj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let root = obj as? [String: Any],
              let objects = root["$objects"] as? [Any] else { return nil }
        func extractUID(_ value: Any?) -> Int? {
            guard let value else { return nil }
            if let dict = value as? [String: Any], let n = dict["CF$UID"] as? Int { return n }
            let s = String(describing: value)
            guard let range = s.range(of: #"value\s*=\s*(\d+)"#, options: .regularExpression) else { return nil }
            return Int(s[range].filter { $0.isASCII && $0.isNumber })
        }
        guard let top = root["$top"] as? [String: Any],
              let rootIdx = extractUID(top["root"]),
              rootIdx >= 0, rootIdx < objects.count,
              let topDict = objects[rootIdx] as? [String: Any] else { return nil }
        func readList(_ key: String) -> [String] {
            guard let arrIdx = extractUID(topDict[key]), arrIdx > 0, arrIdx < objects.count,
                  let arrDict = objects[arrIdx] as? [String: Any],
                  let nsObjs = arrDict["NS.objects"] as? [Any] else { return [] }
            return nsObjs.compactMap { elem -> String? in
                guard let entryIdx = extractUID(elem), entryIdx > 0, entryIdx < objects.count else { return nil }
                if let code = objects[entryIdx] as? String { return code }
                guard let est = objects[entryIdx] as? [String: Any],
                      let ccIdx = extractUID(est["CountryCode"]), ccIdx > 0, ccIdx < objects.count,
                      let cc = objects[ccIdx] as? String else { return nil }
                return cc
            }
        }
        // macOS 15 keeps plain codes in LocalCountryCodesWiFiAPs; the estimate-style name is kept for other versions.
        let wifiCodes = readList("LocalCountryCodesWiFiAPs")
        return (
            combined: readList("CombinedEstimate"),
            wifi: wifiCodes.isEmpty ? readList("LocalCountryEstimatesWiFiAPs") : wifiCodes,
            geoIP: readList("LocalCountryEstimatesGeoIP")
        )
    }

    static func parseGeoServicesDirectStore(_ data: Data) -> String? {
        guard let obj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let root = obj as? [String: Any],
              let sourced = root["DeviceCountryCodeSourced"] as? [String: Any],
              let cc = sourced["cc"] as? String else { return nil }
        return cc
    }

    static func inspectActiveTileGroup(data: Data?) -> ActiveTileGroupStatus {
        guard let data, !data.isEmpty else { return .missing }
        let hasCNHost = data.range(of: Data("gspe19-cn-ssl".utf8)) != nil
            || data.range(of: Data("gspe21-cn-ssl".utf8)) != nil
        if hasCNHost { return .chinaAutoNavi }
        let hasIntl = data.range(of: Data("gspe19-ssl.ls.apple.com".utf8)) != nil
            || data.range(of: Data("gspe35-ssl.ls.apple.com".utf8)) != nil
            || data.range(of: Data("gspe79-ssl.ls.apple.com".utf8)) != nil
        if hasIntl { return .international }
        // International manifests list autonavi as a reverse-geocoding provider, so the name only counts without their hosts.
        if data.range(of: Data("autonavi".utf8)) != nil { return .chinaAutoNavi }
        return .unknown(sizeBytes: data.count)
    }

    static func extractRegionCode(from localeIdentifier: String) -> String {
        let loc = Locale(identifier: localeIdentifier)
        if #available(macOS 13.0, *) {
            return loc.region?.identifier.uppercased() ?? ""
        } else {
            return (loc.regionCode ?? "").uppercased()
        }
    }

    static func assessPreflight(targetCountry: String, probes: NetworkProbeResults) -> PreflightAssessment {
        let target = targetCountry.uppercased()
        guard target != "CN" else { return .safe }
        var reasons: [String] = []
        if probes.pepGcc == "CN" {
            reasons.append("Apple 出口 IP（pep/gcc）当前仍为 CN，系统仍会优先走国内线路。")
        } else if probes.pepGcc == nil {
            reasons.append("未能连上 Apple 出口检测（gspe1-ssl.ls.apple.com）。")
        } else if let exit = probes.pepGcc, exit.uppercased() != target {
            reasons.append("Apple 看到的网络出口在 \(exit.uppercased())，目标国家是 \(target)：App 和网站可能发现 IP 与定位不在同一国家，建议把 VPN 换到 \(target)。")
        }
        if probes.mapsTileReachable == false {
            reasons.append("无法连通国际版苹果地图服务器（gspe19-ssl.ls.apple.com），锁定海外国家码后苹果地图可能出现黑格。")
        }
        if probes.proxyMode == .systemProxyOnly {
            reasons.append("检测到仅开启了系统 HTTP/SOCKS 代理（未开 TUN / 增强模式）；地图后台（geod）和 Siri AI 不会走普通系统代理，容易黑格或无法使用。")
        }
        return reasons.isEmpty ? .safe : .risky(reasons: reasons)
    }

    /// Shown in the final confirmation: warnings the user chose to ignore must not read as a passed check.
    static func preflightSummary(targetCountry: String, probes: NetworkProbeResults) -> String {
        switch assessPreflight(targetCountry: targetCountry, probes: probes) {
        case .safe:
            return "✓ 网络预检通过（Apple 出口：\(probes.pepGcc ?? "未知")，国际地图连通）"
        case .risky(let reasons):
            return "⚠ 网络预检有未解决的问题：\n" + reasons.map { "• \($0)" }.joined(separator: "\n")
        }
    }

    /// True when the network is fine for Apple Maps and only the exit country differs from the target.
    static func isExitMismatchOnly(targetCountry: String, probes: NetworkProbeResults) -> Bool {
        guard let exit = probes.pepGcc?.uppercased(), exit != "CN", exit != targetCountry.uppercased(),
              case .risky(let reasons) = assessPreflight(targetCountry: targetCountry, probes: probes) else { return false }
        return reasons.count == 1
    }

    /// A nearby Wi-Fi can still say CN while the combined result does not, and may flip it later.
    static func countrydReportsChina(_ snapshot: RegionDiagnosticsSnapshot) -> Bool {
        snapshot.countrydPresent && (snapshot.countrydCombined + snapshot.countrydWiFi).contains("CN")
    }

    static func countrydSummary(_ snapshot: RegionDiagnosticsSnapshot) -> String {
        func list(_ codes: [String]) -> String { codes.isEmpty ? "无" : codes.joined(separator: ",") }
        // Newer systems have no GeoIP entry, so "none" would look like a failed check.
        let geoIP = snapshot.countrydGeoIP.isEmpty ? "" : " · GeoIP：\(list(snapshot.countrydGeoIP))"
        return "综合：\(list(snapshot.countrydCombined)) · Wi-Fi：\(list(snapshot.countrydWiFi))\(geoIP) · \(snapshot.countrydLocked ? "已锁定 (uchg)" : "未锁定")"
    }

    enum RegionAction: Equatable { case restore, openSettings, switchRegion }

    /// Used for both the button title and the click, so the two cannot disagree.
    static func regionAction(region: String, hasBackup: Bool) -> RegionAction {
        if hasBackup { return .restore }
        return newsSupportedRegions.contains(region) ? .openSettings : .switchRegion
    }

    static func localIssueCount(for snapshot: RegionDiagnosticsSnapshot) -> Int {
        var count = 0
        if countrydReportsChina(snapshot) { count += 1 }
        if snapshot.proxyMode == .systemProxyOnly { count += 1 }
        if snapshot.geoServicesCountryCode == "CN" || snapshot.tileGroupStatus == .chinaAutoNavi { count += 1 }
        if snapshot.countrydLocked && snapshot.tileGroupStatus == .missing { count += 1 }
        if !newsSupportedRegions.contains(snapshot.systemRegionCode) { count += 1 }
        return count
    }

    static func adviceText(for snapshot: RegionDiagnosticsSnapshot) -> String {
        var issues: [String] = []
        if snapshot.amfiBypassDetected {
            issues.append("• 检测到 nvram boot-args 包含 amfi_get_out_of_my_way=1：会直接破坏 Apple Intelligence 私有云证明（PCC），导致端侧 AI 可用但云端 Siri 联网报错，请移除该启动参数并重启。")
        }
        if snapshot.hasRegionSpoofKext && !snapshot.primaryLanguage.isEmpty && !snapshot.primaryLanguage.lowercased().hasPrefix("en") {
            issues.append("• 检测到已安装 RegionSpoof.kext（国行解锁），但全局系统语言为 \(snapshot.primaryLanguage)：新 Siri 白名单仅认英文（en-*），全局设中文会掉新 Siri；如需中文请保持全局 English 并用 enableMacosAI 的 perapp-zh 逐 App 汉化。")
        }
        if snapshot.proxyMode == .systemProxyOnly {
            issues.append("• 检测到仅开了系统 HTTP/SOCKS 代理（未开 TUN）：News 能开，但苹果地图后台（geod）和 Siri AI 必须开启代理软件的 TUN / 增强模式，并确保不直连 *.ls.apple.com、不开启 MITM。")
        } else if snapshot.proxyMode == .tunAndSystemProxy && (snapshot.siriReachable == false || snapshot.pccRelayReachable == false || snapshot.chatgptReachable == false) {
            issues.append("• 检测到同时开启了 TUN 与系统 HTTP 代理：如果你用的是 Surge，社区实测建议只保留「增强模式」并关闭「设为系统代理」，否则 PCC 私有云中继可能异常。")
        }
        if snapshot.countrydPresent && snapshot.countrydCombined.contains("CN") {
            let wifiHint = snapshot.countrydWiFi.contains("CN") ? "（来自附近 Wi-Fi 路由器广播的国家码，换 VPN 节点不会改变它）" : ""
            issues.append("• countryd 综合国家码仍为 CN\(wifiHint)：请保持主面板「海外地区同步」开启并重新应用。")
        } else if countrydReportsChina(snapshot) {
            issues.append("• 附近 Wi-Fi 路由器仍在广播 CN，综合国家码以后可能被改成 CN：请保持「海外地区同步」开启并重新应用。")
        }
        if snapshot.pepGcc == "CN" {
            issues.append("• Apple 出口 IP（pep/gcc）为 CN：请点击下方「复制代理规则」把 Apple 地图与 AI 域名加入代理。")
        } else if snapshot.pepGcc == nil {
            issues.append("• 暂未获取到 Apple 出口 IP（pep/gcc）：请确认网络和代理正常后点「刷新检测」。")
        }
        if snapshot.mapsTileReachable == false {
            issues.append("• 国际地图服务器（gspe19-ssl）连接失败：地图可能出现黑格，请检查节点及 TUN 模式。")
        } else if snapshot.tileGroupStatus == .chinaAutoNavi || snapshot.geoServicesCountryCode == "CN" {
            issues.append("• 地图仍残留高德国内服缓存：点击下方「重置地图缓存」后重开苹果地图即可刷新。")
        } else if snapshot.tileGroupStatus == .missing && snapshot.countrydLocked {
            issues.append("• 国际版瓦片配置（ActiveTileGroup.pbd）尚未下载：若打开地图一片黑格，多半是代理未开 TUN 模式导致 geod 连不上国际服。")
        }
        if snapshot.siriReachable == false {
            issues.append("• Siri 后端（guzzoni.apple.com）不可达：请开启 TUN 模式、启用节点 UDP 转发，且确认已关闭旧版 wloc 残留的 Apple 域名 MITM 解密；报错时切勿频繁连点（会触发 Apple 32001 限流）。")
        }
        if snapshot.pccRelayReachable == false {
            issues.append("• Apple Intelligence 私有云中继（apple-relay）不可达：照片 AI 扩图与云端 Siri 依赖 PCC/OHTTP 中继，可先点下方「刷新 PCC 服务」并补全代理规则；切勿删除本地证明库。")
        }
        if snapshot.chatgptReachable == false {
            issues.append("• Siri ChatGPT 扩展（api.openai.com）不可达或受地区限制：请确认 openai.com / chatgpt.com 与 SiriPreferenceExtension 走支持的海外节点（避开香港/大陆），并在系统设置中重新开关「使用 ChatGPT」。")
        }
        if snapshot.fakeIPDetected {
            issues.append("• 检测到代理 Fake-IP（198.18.x.x）：若地图/News 正常但 Siri 或照片 AI 扩图超时，请确认节点已开 UDP 转发，并按「复制代理规则」里的进程规则与 fake-ip-filter 配置。")
        }
        if !newsSupportedRegions.contains(snapshot.systemRegionCode) {
            issues.append("• 系统地区为 \(snapshot.systemRegionCode.isEmpty ? snapshot.localeIdentifier : snapshot.systemRegionCode)：若需打开 Apple News，可点下方「一键切美区（保中文）」并重启。")
        }
        if issues.isEmpty {
            return "全部关键环境信号均已就绪！若刚改完设置，重启 Mac（或重开地图 / Apple News）即可生效。"
        }
        return issues.joined(separator: "\n")
    }

    static func diagnosticReportText(for snapshot: RegionDiagnosticsSnapshot, appVersion: String, architecture: String) -> String {
        let tileDesc: String
        switch snapshot.tileGroupStatus {
        case .missing: tileDesc = "missing"
        case .chinaAutoNavi: tileDesc = "CN (AutoNavi)"
        case .international: tileDesc = "International (non-CN)"
        case .unknown(let sz): tileDesc = "unknown (\(sz) bytes)"
        }
        let mapNet = snapshot.mapsTileReachable.map { $0 ? "OK" : "FAIL" } ?? "pending"
        let siriNet = snapshot.siriReachable.map { $0 ? "OK" : "FAIL" } ?? "pending"
        let pccNet = snapshot.pccRelayReachable.map { $0 ? "OK" : "FAIL" } ?? "pending"
        let chatgptNet = snapshot.chatgptReachable.map { $0 ? "OK" : "FAIL" } ?? "pending"
        let combined = snapshot.countrydCombined.isEmpty ? "none" : snapshot.countrydCombined.joined(separator: ",")
        let wifi = snapshot.countrydWiFi.isEmpty ? "none" : snapshot.countrydWiFi.joined(separator: ",")
        let geoIP = snapshot.countrydGeoIP.isEmpty ? "none" : snapshot.countrydGeoIP.joined(separator: ",")
        let langDisplay = snapshot.primaryLanguage.isEmpty ? "unknown" : snapshot.primaryLanguage
        let extraLines = [
            snapshot.hasRegionSpoofKext ? "- RegionSpoof.kext (enableMacosAI): present | PrimaryLanguage: \(langDisplay)" : "- PrimaryLanguage: \(langDisplay)",
            snapshot.amfiBypassDetected ? "- WARNING: nvram boot-args contains amfi_get_out_of_my_way=1 (breaks PCC!)" : nil,
        ].compactMap { $0 }.joined(separator: "\n")
        return """
        MacGPS 诊断报告（不含个人坐标与 IP）
        - App: \(appVersion) (\(architecture))
        - macOS: \(snapshot.osVersionString)
        - AppleLocale: \(snapshot.localeIdentifier) (region=\(snapshot.systemRegionCode))
        \(extraLines)
        - Proxy Mode: \(snapshot.proxyMode.label) | Fake-IP: \(snapshot.fakeIPDetected ? "detected (198.18.x.x)" : "no")
        - Apple pep/gcc: \(snapshot.pepGcc ?? "unavailable")
        - Intl Maps (gspe19-ssl): \(mapNet) | ActiveTileGroup: \(tileDesc)
        - Siri (guzzoni): \(siriNet) | PCC Relay (apple-relay): \(pccNet) | ChatGPT (openai): \(chatgptNet)
        - countryd: present=\(snapshot.countrydPresent), locked=\(snapshot.countrydLocked), combined=\(combined), wifi=\(wifi), geoIP=\(geoIP)
        - GeoServices DirectReadConfigStore: \(snapshot.geoServicesCountryCode ?? "cleared")
        """
    }

    /// Generates a structured, privacy-safe troubleshooting prompt designed to be pasted directly
    /// into a local AI Agent (e.g. Claude Code, Codex, Cursor, Antigravity, OpenClaw) on the user's Mac.
    static func aiAgentTroubleshootingPrompt(
        for snapshot: RegionDiagnosticsSnapshot,
        context: AITroubleshootingContext
    ) -> String {
        let report = diagnosticReportText(for: snapshot, appVersion: context.appVersion, architecture: context.architecture)
        let advice = adviceText(for: snapshot)

        var symptomLines: [String] = []
        if let errTitle = context.recentErrorTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !errTitle.isEmpty {
            let detail = context.recentErrorDetail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            symptomLines.append("- **最近一次操作报错**：\(errTitle)" + (detail.isEmpty ? "" : "\n  详情：\(detail)"))
        }
        if !context.preflightWarnings.isEmpty {
            symptomLines.append("- **应用前网络预检警告**：\n" + context.preflightWarnings.map { "  - \($0)" }.joined(separator: "\n"))
        }
        symptomLines.append("- **自动诊断出的环境异常 / 建议**：\n" + advice.split(separator: "\n").map { "  \($0)" }.joined(separator: "\n"))

        let syncState = context.syncCountryEnabled ? "已开启" : "已关闭"
        let targetDesc: String
        if let resolved = context.resolvedTargetCountry, !resolved.isEmpty {
            targetDesc = "\(context.targetCountryPreference)（解析目标：\(resolved)）"
        } else {
            targetDesc = context.targetCountryPreference
        }
        let lastActionDesc = context.lastOperationAction ?? "无记录"

        return """
        我正在这台 Mac 上使用开源工具 MacGPS（Mac位置修改 \(context.appVersion)）来修改系统定位并同步海外地区（用于解决苹果地图高德标/黑格、Apple News 地区限制、Siri 与 Apple Intelligence 私有云中继不可用等问题）。请你作为运行在我这台 Mac 上的 AI 排障专家，先通过只读命令核查本机实际环境，再帮我定位根因并给出修复方案（经我确认后也可直接协助修复）。

        ## 1. 当前遇到的问题与报错
        \(symptomLines.joined(separator: "\n"))
        - （如还有其他现象，我会在下面补充，例如：地图黑格 / 仍显示高德标 / Apple News 提示地区不可用 / Siri 或照片 AI 扩图连接超时 / 恢复失败等）

        ## 2. 当前环境快照（已脱敏，不含精确经纬度、IP 或密码）
        \(report)
        - MacGPS 配置：海外地区同步=\(syncState) | 目标国家偏好=\(targetDesc) | 上次操作=\(lastActionDesc)

        ## 3. MacGPS 涉及的系统路径参考（请勿猜测）
        - 系统定位偏好：`/var/db/locationd/Library/Preferences/ByHost/com.apple.locationd.*.plist` 与 `/var/db/locationd/Library/Preferences/com.apple.locationd.plist`（两处均使用 `SimulatedLocationLatitude`、`SimulatedLocationLongitude`、`SimulatedLocationAccuracy` 键）
        - 系统国家码缓存：`/private/var/db/com.apple.countryd/countryCodeCache.plist`（开启海外同步后会用 `chflags uchg` 锁定，防止周边 Wi-Fi 广播的 CN 覆盖）
        - **MacGPS 原始备份目录**：`/var/db/mac-location-preferences-probe/`（包含 `original.json`、`countryCodeCache.original.plist` 等恢复凭证）
        - 用户级地图缓存：`~/Library/Caches/GeoServices/`（如 `DirectReadConfigStore.plist`、`ActiveTileGroup.pbd`）与用户级 `NSGlobalDomain AppleLocale`

        ## 4. 请按以下安全步骤帮我排查与修复
        1. **先执行只读检查**（不要一上来就改配置），核实以下真实状态：
           - `curl -sS --max-time 6 https://gspe1-ssl.ls.apple.com/pep/gcc`（确认 Apple 出口国家）
           - `ls -lO /private/var/db/com.apple.countryd/countryCodeCache.plist`（核查 `uchg` 锁与权限）
           - `scutil --proxy && scutil <<< "show State:/Network/Global/IPv4"`（确认系统代理与 TUN 主接口）
           - `dig +short apple-relay.mask.apple-dns.net`（检查是否命中 Fake-IP `198.18.x.x`）
           - `nvram boot-args 2>/dev/null || true`（确认没有残留 `amfi_get_out_of_my_way=1`，该参数会破坏 PCC 远程证明）
           - 检查本机正在运行的代理客户端（Clash Verge / Mihomo / Surge / Shadowrocket / Stash / Quantumult / Loon / V2Ray 等）的实际生效配置与规则：
             - 确认是否开启 TUN / 增强模式与节点 UDP 转发（**若使用 Surge，建议只开增强模式并关闭「设为系统代理」**）；
             - 确认**已关闭之前 wloc 教程残留的任何 Apple 域名 HTTPS MITM 解密模块**（MITM 会破坏 Siri/PCC 证书固定并直接报 connection error）；
             - 确认已将 `*.ls.apple.com`、`guzzoni.apple.com`、`smoot.apple.com`、`siri.apple.com`、`apple-relay.*`、`cp4.cloudflare.com`、`mask.icloud.com`、`openai.com`、`chatgpt.com`、`oaiusercontent.com` 及 `assistantd`/`Siri`/`SiriPreferenceExtension`/`BlackPowderInferenceExtension`/`generativeexperiencesd` 进程排在所有 Apple 直连与 `GEOIP,CN` 规则之前。
           - 如本机配合国行解锁项目 `enableMacosAI`（`/Library/Extensions/RegionSpoof.kext`）使用：检查全局 `AppleLanguages` 与 Siri 语言是否为 `English (US)`（新 Siri 白名单仅认英文，中文界面须用 `perapp-zh`），如本地有 `enableMacosAI` 目录可运行只读分类命令 `sudo ./install.sh pcc` 与 `sudo ./install.sh diagnose` 排查 PCC 状态；如出现 `32001 / RATE_LIMITED` 限流请提醒用户**停止连点并等待**、切勿删除证明库；如出现 `PCC_REQUEST_FAILED` 可尝试用户级 `launchctl kickstart -k gui/$(id -u)/com.apple.privatecloudcomputed`、`com.apple.networkserviceproxy`、`com.apple.swtransparencyd`。
        2. **安全红线**：
           - 严禁删除或手动破坏 `/var/db/mac-location-preferences-probe/` 下的 MacGPS 原始备份。
           - 修改任何代理配置或系统文件前必须先备份，且任何涉及 `sudo` 或写入改动的操作都必须先向我解释原因并征得同意。
           - 不要用另一台 iPhone 的「查找 (Find My)」显示 `With You` 判断定位是否生效（那是蓝牙近场感应），以本机苹果「地图」蓝点为准。
        3. **请输出**：
           - 用通俗中文指出最可能的 1～2 个根因；
           - 给出精确到本机实际代理软件与系统状态的分步修复方案（或请我确认后直接帮我修改配置）；
           - 给出修复后的验证步骤，并附一段**已脱敏的「发回给 MacGPS 开发者的环境汇总」**（包含代理软件与模式、上述只读核查结果与规则摘要，绝不包含订阅链接、密码、精确经纬度或真实 IP），方便我直接转发给作者。
        """
    }

    private static let countrydPath = "/private/var/db/com.apple.countryd/countryCodeCache.plist"

    static func countryFile() -> (present: Bool, locked: Bool) {
        var info = stat()
        guard lstat(countrydPath, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return (false, false) }
        return (true, info.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE) != 0)
    }

    static func readLocalSnapshot(
        pepGcc: String?,
        mapsTileReachable: Bool? = nil,
        siriReachable: Bool? = nil,
        pccRelayReachable: Bool? = nil,
        chatgptReachable: Bool? = nil,
        fakeIPDetected: Bool = false,
        proxyMode: ProxyModeKind = .directOrRouter
    ) -> RegionDiagnosticsSnapshot {
        let globalDomain = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)
        let globalLocale = globalDomain?["AppleLocale"] as? String
        let localeID = (globalLocale?.isEmpty == false ? globalLocale! : Locale.current.identifier)
        let regionCode = extractRegionCode(from: localeID)
        let primaryLang = (globalDomain?["AppleLanguages"] as? [String])?.first ?? Locale.preferredLanguages.first ?? ""
        let hasSpoofKext = FileManager.default.fileExists(atPath: "/Library/Extensions/RegionSpoof.kext")
        let amfiBypass = readAMFIBypassBootArg()

        let (present, locked) = countryFile()
        var combined: [String] = []
        var wifi: [String] = []
        var geoIP: [String] = []
        if present, let data = try? Data(contentsOf: URL(fileURLWithPath: countrydPath)),
           let parsed = parseCountrydData(data) {
            combined = parsed.combined
            wifi = parsed.wifi
            geoIP = parsed.geoIP
        }

        let geoBase = (NSHomeDirectory() as NSString).appendingPathComponent("Library/Caches/GeoServices")
        let geoPath = (geoBase as NSString).appendingPathComponent("DirectReadConfigStore.plist")
        let geoCC = (try? Data(contentsOf: URL(fileURLWithPath: geoPath))).flatMap(parseGeoServicesDirectStore)

        let tilePath = (geoBase as NSString).appendingPathComponent("ActiveTileGroup.pbd")
        let tileStatus = inspectActiveTileGroup(data: try? Data(contentsOf: URL(fileURLWithPath: tilePath)))

        return RegionDiagnosticsSnapshot(
            localeIdentifier: localeID,
            systemRegionCode: regionCode,
            pepGcc: pepGcc,
            countrydCombined: combined,
            countrydWiFi: wifi,
            countrydGeoIP: geoIP,
            countrydLocked: locked,
            countrydPresent: present,
            geoServicesCountryCode: geoCC,
            tileGroupStatus: tileStatus,
            mapsTileReachable: mapsTileReachable,
            siriReachable: siriReachable,
            pccRelayReachable: pccRelayReachable,
            chatgptReachable: chatgptReachable,
            fakeIPDetected: fakeIPDetected,
            proxyMode: proxyMode,
            osVersionString: ProcessInfo.processInfo.operatingSystemVersionString,
            amfiBypassDetected: amfiBypass,
            hasRegionSpoofKext: hasSpoofKext,
            primaryLanguage: primaryLang
        )
    }

    private static func readAMFIBypassBootArg() -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/nvram")
        proc.arguments = ["boot-args"]
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = Pipe()
        do {
            try proc.run()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else { return false }
            let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            return text.contains("amfi_get_out_of_my_way=1")
        } catch {
            return false
        }
    }
}

// MARK: - Follow Exit IP (three lookups, protection guard & cross-check)

struct IPLocationResult: Equatable {
    let point: LocationPoint
    let countryCode: String
    let place: String
    let timeZoneID: String?
    /// Without a city the coordinates are only the middle of a country or region.
    var hasCity = true
    /// Tells whether two services saw the same address. The address itself is never kept.
    var exitTag: Int? = nil
}

enum IPLocationError: Error, Equatable {
    case rateLimited
    case unavailable
    case malformed

    var message: String {
        switch self {
        case .rateLimited: return "查询次数已达上限，请稍后再试，或直接在地图上选点。"
        case .unavailable: return "暂时无法连接 IP 定位服务，请检查 VPN 与网络后重试。"
        case .malformed: return "IP 定位服务没有返回可用的位置，请稍后重试，或直接在地图上选点。"
        }
    }
}

/// Independent databases: any single one is sometimes a whole city, or a whole country, off.
enum IPLocationSource: String, CaseIterable {
    case ipapi = "ipapi.co"
    case ipwho = "ipwho.is"
    case ipinfo = "ipinfo.io"

    static let names = allCases.map(\.rawValue).joined(separator: "、")

    var endpoint: URL {
        switch self {
        case .ipapi: return URL(string: "https://ipapi.co/json/")!
        case .ipwho: return URL(string: "https://ipwho.is/")!
        case .ipinfo: return URL(string: "https://ipinfo.io/json")!
        }
    }
}

enum IPLocationParser {
    private static let maxBytes = 65_536

    /// The IP address in the response is only compared between services, never stored or shown.
    static func parse(_ source: IPLocationSource = .ipapi, status: Int?, data: Data?) -> Result<IPLocationResult, IPLocationError> {
        if status == 429 { return .failure(.rateLimited) }
        guard status == 200, let data else { return .failure(.unavailable) }
        guard data.count <= maxBytes,
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return .failure(.malformed) }
        func text(_ key: String) -> String {
            (json[key] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if json["error"] as? Bool == true || json["success"] as? Bool == false {
            let reason = (text("reason") + text("message")).lowercased()
            return .failure(reason.contains("ratelimit") || reason.contains("limit") ? .rateLimited : .unavailable)
        }
        let code: String, countryName: String, timeZone: String
        var lat = (json["latitude"] as? NSNumber)?.doubleValue
        var lon = (json["longitude"] as? NSNumber)?.doubleValue
        switch source {
        case .ipapi:
            (code, countryName, timeZone) = (text("country_code").uppercased(), text("country_name"), text("timezone"))
        case .ipwho:
            (code, countryName) = (text("country_code").uppercased(), text("country"))
            timeZone = (json["timezone"] as? [String: Any])?["id"] as? String ?? ""
        case .ipinfo:
            (code, timeZone) = (text("country").uppercased(), text("timezone"))
            countryName = Locale(identifier: "en_US").localizedString(forRegionCode: code) ?? ""
            let pair = text("loc").split(separator: ",", omittingEmptySubsequences: false).map { Double($0) }
            (lat, lon) = pair.count == 2 ? (pair[0], pair[1]) : (nil, nil)
        }
        guard code.count == 2, code.unicodeScalars.allSatisfy({ (65...90).contains($0.value) }),
              let lat, let lon, LocationUILogic.isValidCoordinate(lat: lat, lon: lon) else { return .failure(.malformed) }
        var parts: [String] = []
        for part in [text("city"), text("region"), countryName] where !part.isEmpty && !parts.contains(part) {
            parts.append(part)
        }
        let place = parts.isEmpty ? code : String(parts.joined(separator: " · ").prefix(120))
        let ip = text("ip")
        return .success(IPLocationResult(
            point: LocationPoint(lat: lat, lon: lon, name: "\(place)（出口 IP）"),
            countryCode: code,
            place: place,
            timeZoneID: TimeZone(identifier: timeZone)?.identifier,
            hasCity: !text("city").isEmpty,
            // Only IPv4 is compared; one service may be reached over IPv6 and see another address of the same exit.
            exitTag: ip.isEmpty || ip.contains(":") ? nil : ip.hashValue
        ))
    }
}

/// Picks the answer that the other sources support, instead of trusting whichever one is asked.
enum IPLocationConsensus {
    struct Choice: Equatable {
        let location: IPLocationResult
        let summary: String
        let warning: String?
        /// Places that other sources gave, when these may have seen a different exit. One of them, or the chosen one,
        /// can then be the real address behind the VPN, so the user has to decide.
        var others: [String] = []
    }

    static let sameCityMetres = 50_000.0

    private static func distance(_ a: IPLocationResult, _ b: IPLocationResult) -> Double {
        PostRestartCheck.distance(a.point, lat: b.point.lat, lon: b.point.lon)
    }

    /// The results somewhere else than `chosen`. Empty when all sources are known to have seen the same exit,
    /// because then only their databases differ.
    private static func otherPlaces(_ found: [IPLocationResult], than chosen: IPLocationResult) -> [String] {
        let exits = found.map(\.exitTag)
        guard exits.contains(nil) || Set(exits).count > 1 else { return [] }
        return found.filter {
            $0.countryCode != chosen.countryCode || ($0.hasCity && chosen.hasCity && distance($0, chosen) > sameCityMetres)
        }.reduce(into: []) { list, item in
            let text = "\(item.countryCode)（\(item.place)）"
            if !list.contains(text) { list.append(text) }
        }
    }

    static func choose(_ results: [Result<IPLocationResult, IPLocationError>], appleCountry: String?) -> Result<Choice, IPLocationError> {
        let found = results.compactMap { try? $0.get() }
        guard !found.isEmpty else {
            let errors = results.compactMap { result -> IPLocationError? in if case .failure(let error) = result { return error } else { return nil } }
            return .failure(errors.contains(.rateLimited) ? .rateLimited : errors.contains(.malformed) ? .malformed : .unavailable)
        }
        var warnings: [String] = []
        if Set(found.compactMap(\.exitTag)).count > 1 { warnings.append("不同网站看到的出口 IP 不同，VPN 可能对它们使用了不同线路") }

        // The country first: most votes. Apple's own answer decides a tie, then an answer that also knows the city.
        let votes = Dictionary(grouping: found, by: \.countryCode).mapValues(\.count)
        let most = votes.values.max() ?? 0
        let leading = found.map(\.countryCode).filter { votes[$0] == most }
        let country = leading.first { $0 == appleCountry }
            ?? found.first { $0.hasCity && leading.contains($0.countryCode) }?.countryCode ?? leading[0]
        if votes.count > 1 { warnings.append("各来源显示的国家不同") }

        let inCountry = found.filter { $0.countryCode == country }
        let cities = inCountry.filter(\.hasCity)
        guard !cities.isEmpty else {
            warnings.append("只查到国家或地区，坐标只是大致中心，请在地图上另选位置")
            return .success(Choice(location: inCountry[0], summary: "没有来源能确定城市。", warning: warnings.joined(separator: "；"),
                                   others: otherPlaces(found, than: inCountry[0])))
        }
        func supporters(_ item: IPLocationResult) -> [IPLocationResult] { cities.filter { distance(item, $0) <= sameCityMetres } }
        // Most supporters, then closest to them; on a full tie the first source stays.
        var best = cities[0]
        for item in cities.dropFirst() {
            let (new, old) = (supporters(item), supporters(best))
            let (newSum, oldSum) = (new.map { distance(item, $0) }.reduce(0, +), old.map { distance(best, $0) }.reduce(0, +))
            if new.count > old.count || (new.count == old.count && newSum < oldSum - 1) { best = item }
        }
        let agreeing = supporters(best).count
        let summary: String
        if cities.count == 1 {
            summary = "只有一个来源给出了城市。"
            warnings.append("城市没有其他来源可以核对")
        } else if agreeing == 1 {
            summary = "\(cities.count) 个来源给出的城市各不相同。"
            warnings.append("各来源的城市不一致，这个位置可能不准")
        } else {
            summary = agreeing == cities.count ? "\(agreeing) 个来源都指向这一带。" : "\(cities.count) 个来源中有 \(agreeing) 个指向这一带。"
        }
        return .success(Choice(location: best, summary: summary, warning: warnings.isEmpty ? nil : warnings.joined(separator: "；"),
                               others: otherPlaces(found, than: best)))
    }
}

enum IPFollowPolicy {
    enum Assessment: Equatable {
        case ready(note: String?)
        case connectionDropped
        case countryConflict(apple: String)
    }

    /// Without a VPN or proxy the exit IP reveals the user's real city, so the lookup must not start silently.
    static func isProtected(_ mode: ProxyModeKind) -> Bool { mode != .directOrRouter }

    private static func usesTunnel(_ mode: ProxyModeKind) -> Bool { mode == .tunActive || mode == .tunAndSystemProxy }

    static func assess(before: ProxyModeKind, after: ProxyModeKind, countryCode: String, appleCountryCode: String?) -> Assessment {
        if (usesTunnel(before) && !usesTunnel(after)) || (isProtected(before) && !isProtected(after)) {
            return .connectionDropped
        }
        if let apple = appleCountryCode, apple != countryCode { return .countryConflict(apple: apple) }
        var notes: [String] = []
        if appleCountryCode == nil { notes.append("苹果出口检测未返回结果，国家未经核对") }
        if after == .systemProxyOnly { notes.append("当前只有系统代理，部分 App 可能绕过代理") }
        return .ready(note: notes.isEmpty ? nil : notes.joined(separator: "；"))
    }
}

// MARK: - App updates (GitHub releases)

/// Semantic version ordering: 1.4.0-beta.7 < 1.4.0-beta.10 < 1.4.0.
struct AppVersion: Comparable {
    let numbers: [Int]
    let prerelease: [String]

    init?(_ text: String) {
        var body = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
        if body.first == "v" || body.first == "V" { body = body.dropFirst() }
        body = body.prefix { $0 != "+" }
        let halves = body.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let parts = halves[0].split(separator: ".", omittingEmptySubsequences: false)
        let numbers = parts.compactMap { part in part.allSatisfy { $0.isASCII && $0.isNumber } ? Int(part) : nil }
        guard (1...3).contains(parts.count), numbers.count == parts.count else { return nil }
        self.numbers = numbers + Array(repeating: 0, count: 3 - numbers.count)
        prerelease = halves.count == 2 ? halves[1].split(separator: ".").map(String.init) : []
        if halves.count == 2 && prerelease.isEmpty { return nil }
    }

    static func < (a: AppVersion, b: AppVersion) -> Bool {
        if a.numbers != b.numbers { return a.numbers.lexicographicallyPrecedes(b.numbers) }
        if a.prerelease.isEmpty || b.prerelease.isEmpty { return !a.prerelease.isEmpty && b.prerelease.isEmpty }
        for (x, y) in zip(a.prerelease, b.prerelease) where x != y {
            switch (Int(x), Int(y)) {
            case let (m?, n?): if m != n { return m < n }
            case (_?, nil): return true
            case (nil, _?): return false
            default: return x < y
            }
        }
        return a.prerelease.count < b.prerelease.count
    }
}

struct AppRelease: Equatable {
    struct Package: Equatable {
        let url: URL
        let size: Int
        let sha256: String
    }

    let version: String
    let pageURL: URL
    /// Nil when the release has no package that can be verified; it then has to be downloaded by hand.
    let package: Package?
}

enum ReleaseFeed {
    static let repository = "SienFeng/macgps"
    static let apiURL = URL(string: "https://api.github.com/repos/\(repository)/releases?per_page=30")!
    static let pageURL = URL(string: "https://github.com/\(repository)/releases")!
    private static let maximumSize = 200_000_000

    enum Outcome: Equatable {
        case noRelease
        case upToDate
        case available(AppRelease)
        case failed(String)
    }

    /// Test versions are offered only to people who already run one.
    static func evaluate(data: Data?, status: Int?, current: String) -> Outcome {
        guard let status else { return .failed("无法连接 GitHub，请检查网络或 VPN。") }
        if status == 403 || status == 429 { return .failed("GitHub 暂时限制了查询次数，请稍后再试。") }
        guard status == 200, let data, let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              let installed = AppVersion(current) else { return .failed("无法读取 GitHub 发布信息。") }
        let releases = list.compactMap { entry -> (AppVersion, [String: Any])? in
            guard entry["draft"] as? Bool == false, let tag = entry["tag_name"] as? String, let version = AppVersion(tag) else { return nil }
            let isTest = entry["prerelease"] as? Bool != false || !version.prerelease.isEmpty
            return isTest && installed.prerelease.isEmpty ? nil : (version, entry)
        }
        guard let (version, entry) = releases.max(by: { $0.0 < $1.0 }) else { return .noRelease }
        guard installed < version, let tag = entry["tag_name"] as? String else { return .upToDate }
        let name = tag.first == "v" || tag.first == "V" ? String(tag.dropFirst()) : tag
        let page = (entry["html_url"] as? String).flatMap(URL.init(string:)).flatMap { isOurs($0, under: "releases/tag/") ? $0 : nil }
        return .available(AppRelease(version: name, pageURL: page ?? pageURL, package: package(in: entry["assets"])))
    }

    private static func isOurs(_ url: URL, under path: String) -> Bool {
        url.scheme == "https" && url.host == "github.com" && url.user == nil && url.port == nil
            && url.path.hasPrefix("/\(repository)/\(path)") && !url.path.contains("..")
    }

    private static func package(in assets: Any?) -> AppRelease.Package? {
        let zips = (assets as? [[String: Any]] ?? []).filter { ($0["name"] as? String)?.lowercased().hasSuffix(".zip") == true }
        guard zips.count == 1, let zip = zips.first, zip["state"] as? String == "uploaded",
              let size = zip["size"] as? Int, (1...maximumSize).contains(size),
              let digest = zip["digest"] as? String, digest.range(of: "^sha256:[0-9a-f]{64}$", options: .regularExpression) != nil,
              let url = (zip["browser_download_url"] as? String).flatMap(URL.init(string:)),
              isOurs(url, under: "releases/download/") else { return nil }
        return AppRelease.Package(url: url, size: size, sha256: String(digest.dropFirst("sha256:".count)))
    }
}
