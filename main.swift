import AppKit
import CoreLocation
import CoreServices
import Foundation
import MapKit
import Network
import QuartzCore
import SystemConfiguration

// Read from Info.plist so that the version shown and the one compared with GitHub are always the same.
private let appVersionString = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
private let appAgent = "MacGPS/\(appVersionString) (macOS desktop map picker)"
private let panelWidth: CGFloat = 324
private let defaultSpanMeters: CLLocationDistance = 22_000 // District-level (区级) default view

enum SystemNetworkInspector {
    private static let dnsQueue = DispatchQueue(label: "local.movepin.desktop.dnsprobe")
    private static let stateLock = NSLock()
    private static var fakeIPProbeInFlight = false
    private static var lastFakeIPResult = false

    /// Serialized, non-stacking DNS probe checking whether Apple AI/relay hosts resolve into Clash/Mihomo's Fake-IP pool (198.18.0.0/15).
    static func detectFakeIPAsync(
        hosts: [String] = ["guzzoni.apple.com", "cp4.cloudflare.com", "apple-relay.cloudflare.com"],
        completion: @escaping (Bool) -> Void
    ) {
        stateLock.lock()
        if fakeIPProbeInFlight {
            let cached = lastFakeIPResult
            stateLock.unlock()
            completion(cached)
            return
        }
        fakeIPProbeInFlight = true
        stateLock.unlock()

        dnsQueue.async {
            var detected = false
            outer: for host in hosts {
                var hints = addrinfo()
                hints.ai_family = AF_INET
                hints.ai_socktype = SOCK_STREAM
                var result: UnsafeMutablePointer<addrinfo>?
                if getaddrinfo(host, nil, &hints, &result) == 0, let first = result {
                    defer { freeaddrinfo(first) }
                    var ptr: UnsafeMutablePointer<addrinfo>? = first
                    while let cur = ptr {
                        if let addr = cur.pointee.ai_addr {
                            var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                            if getnameinfo(addr, cur.pointee.ai_addrlen, &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST) == 0 {
                                if ProxyModeClassifier.isFakeIPv4(String(cString: buf)) {
                                    detected = true
                                    break outer
                                }
                            }
                        }
                        ptr = cur.pointee.ai_next
                    }
                }
            }
            stateLock.lock()
            lastFakeIPResult = detected
            fakeIPProbeInFlight = false
            stateLock.unlock()
            completion(detected)
        }
    }

    static func detectProxyMode() -> ProxyModeKind {
        var http = false
        var https = false
        var socks = false
        var pac = false
        if let dict = SCDynamicStoreCopyProxies(nil) as? [String: Any] {
            http = (dict[kSCPropNetProxiesHTTPEnable as String] as? NSNumber)?.intValue == 1
            https = (dict[kSCPropNetProxiesHTTPSEnable as String] as? NSNumber)?.intValue == 1
            socks = (dict[kSCPropNetProxiesSOCKSEnable as String] as? NSNumber)?.intValue == 1
            pac = (dict[kSCPropNetProxiesProxyAutoConfigEnable as String] as? NSNumber)?.intValue == 1
        }
        let primaryInterface: String? = {
            guard let store = SCDynamicStoreCreate(nil, "MacGPS" as CFString, nil, nil),
                  let global = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any] else {
                return nil
            }
            return global["PrimaryInterface"] as? String
        }()

        // Only count a utun as a proxy TUN if it is the global PrimaryInterface OR carries a proxy TUN address (198.18.0.0/15),
        // avoiding false positives from Tailscale (100.64.x.x) or split-tunnel corporate VPNs.
        var proxyTunCount = 0
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&ifaddr) == 0, let first = ifaddr {
            defer { freeifaddrs(first) }
            var ptr: UnsafeMutablePointer<ifaddrs>? = first
            while let cur = ptr {
                let name = String(cString: cur.pointee.ifa_name)
                let flags = Int32(cur.pointee.ifa_flags)
                let isUp = (flags & IFF_UP) != 0 && (flags & IFF_RUNNING) != 0
                if isUp && name.hasPrefix("utun"),
                   let addr = cur.pointee.ifa_addr,
                   addr.pointee.sa_family == UInt8(AF_INET) {
                    var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    let ip = (getnameinfo(addr, socklen_t(addr.pointee.sa_len), &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST) == 0)
                        ? String(cString: buf)
                        : ""
                    if name == primaryInterface || ProxyModeClassifier.isFakeIPv4(ip) {
                        proxyTunCount += 1
                    }
                }
                ptr = cur.pointee.ifa_next
            }
        }
        return ProxyModeClassifier.classify(
            httpEnabled: http,
            httpsEnabled: https,
            socksEnabled: socks,
            pacEnabled: pac,
            activeIPv4UtunCount: proxyTunCount
        )
    }
}

/// Restricted ephemeral URLSession delegate that only follows HTTPS redirects on allowlisted Amap hosts.
final class AmapRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let url = request.url,
              let scheme = url.scheme?.lowercased(), (scheme == "https" || scheme == "http"),
              let host = url.host, MapShareLinkParser.isAllowedAmapHost(host) else {
            completionHandler(nil)
            return
        }
        var next = request
        if scheme == "http", var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            comps.scheme = "https"
            if let upgraded = comps.url { next.url = upgraded }
        }
        completionHandler(next)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, MKMapViewDelegate, NSWindowDelegate, NSTextFieldDelegate, NSGestureRecognizerDelegate, MKLocalSearchCompleterDelegate, NSMenuItemValidation {
    /// One row under the search field.
    enum SearchRow {
        case place(SearchResultItem)
        case saved(SavedPlace)
        case suggestion(MKLocalSearchCompletion)
        /// Offers the other search service for a place Apple Maps does not know. The text is sent there only on a click.
        case openStreetMap(String)
    }

    var window: NSWindow!
    var activeAboutSheet: ClosableSheetWindow?
    var updateState = UpdateState.idle
    var updateGeneration = 0
    var cancelUpdateDownload: (() -> Void)?
    weak var updateStatusLabel: NSTextField?
    weak var updateButton: GlassPillButton?
    let updateDot = NSView()
    var activeDiagnosticsSheet: ClosableSheetWindow?
    var mapView: MKMapView!
    var activeAnnotation: ActiveLocationAnnotation!
    var savedAnnotations: [SavedPlaceAnnotation] = []
    var activeTileOverlay: ProviderTileOverlay?
    var activeLocalSearch: MKLocalSearch?
    var activeSearchTask: URLSessionDataTask?
    var activeLinkTask: URLSessionDataTask?
    var activeDiagTasks: [URLSessionDataTask] = []
    var lastDiagnosticsSnapshot: RegionDiagnosticsSnapshot?
    var lastErrorStatus: StatusMessage?
    var lastPreflightWarnings: [String] = []
    var lastPreflightProbes: NetworkProbeResults?
    var searchID = 0
    var busy = false
    var selected: LocationPoint = .defaultApplePark
    var savedPlaces: [SavedPlace] = []
    var currentMapProvider: MapProvider = MapProviderCatalog.defaultProvider
    var customMapConfig: CustomMapProviderConfig?
    var currentSearchEngine: MapSearchEngine = .appleMaps
    var syncCountryCodeBeta = false
    var countryCodePreference: String = CountryCodePreset.autoCode
    var resolvedGeocodedISO: String?
    var resolvedTimeZoneID: String?
    var locationProbe: OneShotLocationProbe?
    var checkButton: GlassPillButton!
    var driftSwitch: NSSwitch!
    var driftTimer: Timer?
    var driftProbe: OneShotLocationProbe?
    var driftState = DriftState.matching {
        didSet { NSApp.dockTile.badgeLabel = driftState == .drifted ? "!" : nil }
    }
    var deletionUndos: [DeletionUndo] = []
    var driftActivity: NSObjectProtocol?
    var toastUndoButton: NSButton!
    let countryGeocoder = CLGeocoder()
    var geocodeWorkItem: DispatchWorkItem?
    var geocodeGeneration = 0
    var activeIPTasks: [URLSessionDataTask] = []
    var followedIPPoint: LocationPoint?
    var followedIPProxyMode: ProxyModeKind?
    var networkMonitor: NWPathMonitor?
    var diagRefreshToken = 0
    var isDarkMode = false
    var recentsExpanded = false
    var revertingCoordinates = false
    var restartRecommended = false
    var toastTimer: DispatchWorkItem?
    var toastGeneration = 0
    var clickMonitor: Any?

    let defaults = UserDefaults.standard
    var searchCache: [String: (date: Date, items: [SearchResultItem])] = [:]
    let amapRedirectDelegate = AmapRedirectDelegate()
    let tileURLCache = URLCache(memoryCapacity: 32 * 1024 * 1024, diskCapacity: 0, directory: nil)
    lazy var tileSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = tileURLCache
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 12
        config.httpMaximumConnectionsPerHost = 6
        return URLSession(configuration: config)
    }()
    lazy var searchSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 12
        return URLSession(configuration: config)
    }()
    lazy var linkSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 12
        return URLSession(configuration: config, delegate: amapRedirectDelegate, delegateQueue: nil)
    }()

    // Floating Liquid Glass views
    var titlebarDragView: TitlebarDragView!
    var inspectorCard: GlassSurfaceView!
    var searchWell: TranslucentWellView!
    var searchField: NSTextField!
    var searchKeyBadge: NSTextField!
    var clearSearchButton: GlassIconButton!
    var resultsCard: GlassSurfaceView!
    var resultsStack: NSStackView!
    var resultsHeightConstraint: NSLayoutConstraint!
    let suggestionCompleter = MKLocalSearchCompleter()
    var suggestionQuery: String?
    var suggestionTimer: DispatchWorkItem?
    var answeredSuggestionQuery: String?
    /// The outcome of the last operation while it is on screen; other notices are added to it instead of replacing it.
    var resultStatus: StatusMessage?

    // Permanent compact favorites capsule bar
    var favoritesScroll: NSScrollView!
    var favoritesChipStack: NSStackView!

    var locationTitleLabel: NSTextField!
    var locationSubtitleLabel: NSTextField!
    var favoriteHeaderButton: GlassIconButton!
    var copyButton: GlassIconButton!
    var coordWell: TranslucentWellView!
    var latField: NSTextField!
    var lonField: NSTextField!
    var inputErrorLabel: NSTextField!

    var statusDot: NSView!
    var statusTitleLabel: NSTextField!
    var statusDetailScroll: NSScrollView!
    var statusDetailLabel: NSTextField!
    var statusDetailHeightConstraint: NSLayoutConstraint!
    var statusAIPromptButton: GlassPillButton!

    var applyButton: GlassPillButton!
    var restoreButton: GlassPillButton!
    var restartButton: GlassPillButton!
    var restartRow: InteractiveRowButton!

    // v1.4 Beta: Country-code cache sync & environment diagnostics
    var syncCountrySwitch: NSSwitch!
    var countryPickerContainer: NSStackView!
    var countryPopup: NSPopUpButton!
    var countryRowDetailLabel: NSTextField!
    var diagnosticsButton: InteractiveRowButton!
    var diagnosticsValueLabel: NSTextField!

    // Live diagnostics sheet labels
    var diagLocaleValue: NSTextField?
    var diagLocaleBadge: NSTextField?
    var diagPepValue: NSTextField?
    var diagPepBadge: NSTextField?
    var diagGeoValue: NSTextField?
    var diagGeoBadge: NSTextField?
    var diagProxyValue: NSTextField?
    var diagProxyBadge: NSTextField?
    var diagCountrydValue: NSTextField?
    var diagCountrydBadge: NSTextField?
    var diagAdviceLabel: NSTextField?
    var diagLocaleActionButton: GlassPillButton?

    var recentChevron: NSImageView!
    var recentCountLabel: NSTextField!
    var recentDisclosureBody: NSStackView!
    var recentListStack: NSStackView!
    var clearHistoryButton: NSButton!

    var providerGlass: GlassSurfaceView!
    var providerButton: GlassProviderPickerButton!
    var mapProviderMenu: NSMenu!
    var rightControlCluster: GlassClusterView!
    var utilityGlass: GlassSurfaceView!
    var aboutButton: GlassIconButton!
    var centerButton: GlassIconButton!
    var followIPButton: GlassIconButton!
    var zoomGlass: GlassSurfaceView!
    var zoomInButton: GlassIconButton!
    var zoomOutButton: GlassIconButton!
    var compassGlass: GlassSurfaceView!
    var compassButton: CompassDialButton!

    var offlineBanner: GlassSurfaceView!
    var offlineLabel: NSTextField!
    var instructionPill: GlassSurfaceView!
    var attributionPill: GlassSurfaceView!
    var attributionLabel: NSTextField!
    var toastPill: GlassSurfaceView!
    var toastLabel: NSTextField!
    var toastTrailing: NSLayoutConstraint!

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Version 1.1 stored searches in defaults and used the shared HTTP cache.
        if !defaults.bool(forKey: "migratedSearchPrivacyV12") || defaults.object(forKey: "searchCache") != nil {
            defaults.removeObject(forKey: "searchCache")
            URLCache.shared.removeAllCachedResponses()
            defaults.set(true, forKey: "migratedSearchPrivacyV12")
        }
        if let value = defaults.dictionary(forKey: "selection"), let point = LocationPoint.fromDictionary(value) {
            selected = point
        }
        let storedPlaces = defaults.array(forKey: "savedPlaces") as? [[String: Any]]
            ?? defaults.array(forKey: "recents") as? [[String: Any]]
            ?? []
        savedPlaces = LocationUILogic.sortSavedPlaces(storedPlaces.compactMap(SavedPlace.fromDictionary))

        let resolvedProvider = MapProviderCatalog.resolveStored(
            providerIDRaw: defaults.string(forKey: "mapProviderID"),
            customDict: defaults.dictionary(forKey: "customMapProvider")
        )
        currentMapProvider = resolvedProvider.provider
        customMapConfig = resolvedProvider.customConfig
        if let rawSearch = defaults.string(forKey: "searchEngine"),
           let engine = MapSearchEngine(rawValue: rawSearch) {
            currentSearchEngine = engine
        }
        if defaults.object(forKey: "syncCountryCodeBetaV2") != nil {
            syncCountryCodeBeta = defaults.bool(forKey: "syncCountryCodeBetaV2")
        } else if defaults.object(forKey: "syncCountryCodeBeta") != nil {
            syncCountryCodeBeta = defaults.bool(forKey: "syncCountryCodeBeta")
        } else {
            syncCountryCodeBeta = true
        }
        countryCodePreference = CountryCodePreset.normalizedPreference(defaults.string(forKey: "countryCodePreference"))

        setupMainMenu()
        setupWindow()
        isDarkMode = currentAppearanceIsDark()
        setupMapView()
        setupGlassOverlay()
        setupClickDismissMonitor()

        window.layoutIfNeeded()
        applyMapProvider(currentMapProvider, preserveViewport: false, announce: false)
        applySelectionToUI(selected, moveMap: true, fly: false, persist: false, resetStatus: false)
        renderSavedPlacesUI()
        refreshProviderUI()
        refreshCountrySyncUI()
        refreshDiagnosticsButtonBadge()
        scheduleCountryGeocode(for: selected)
        let initial = LocationUILogic.initialStatus(for: selected, lastOperation: defaults.dictionary(forKey: "lastOperation"))
        setStatus(addingDriftNote(initial))
        setRestartRecommended(false)
        checkOSUpgradeNotice()
        setBusy(false)
        if SystemActions.isPreview {
            window.title = "MacGPS 预览版"
            window.titleVisibility = .visible
            setStatus(StatusMessage(title: "预览版 · 不会修改系统", detail: "", tone: .neutral))
        }

        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        checkAppliedLocationAfterRestart()
        updateDriftMonitor()
        checkForUpdates(automatic: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if busy { NSSound.beep(); return .terminateCancel }
        return .terminateNow
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if busy { NSSound.beep(); return false }
        return true
    }

    // MARK: - Menu & Window

    private func setupMainMenu() {
        let menu = NSMenu()
        let appItem = NSMenuItem()
        menu.addItem(appItem)
        let appMenu = NSMenu()
        appItem.submenu = appMenu
        appMenu.addItem(withTitle: "关于 MacGPS", action: #selector(about), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "隐藏 Mac位置修改", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "退出 Mac位置修改", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let editItem = NSMenuItem()
        editItem.title = "编辑"
        menu.addItem(editItem)
        let edit = NSMenu(title: "编辑")
        editItem.submenu = edit
        for (title, selector, key) in [
            ("撤销", "undo:", "z"),
            ("剪切", "cut:", "x"),
            ("复制", "copy:", "c"),
            ("粘贴", "paste:", "v"),
            ("全选", "selectAll:", "a"),
        ] {
            edit.addItem(withTitle: title, action: Selector(selector), keyEquivalent: key)
        }

        let viewItem = NSMenuItem()
        viewItem.title = "显示"
        menu.addItem(viewItem)
        let view = NSMenu(title: "显示")
        viewItem.submenu = view
        view.addItem(withTitle: "搜索地点或粘贴链接", action: #selector(focusSearch), keyEquivalent: "f")
        view.addItem(withTitle: "回到选定位置", action: #selector(centerPin), keyEquivalent: "0")
        view.addItem(withTitle: "跟随出口 IP 选点", action: #selector(followIPClicked), keyEquivalent: "i")
        view.addItem(.separator())
        let providerMenuItem = NSMenuItem(title: "地图提供商", action: nil, keyEquivalent: "")
        mapProviderMenu = NSMenu(title: "地图提供商")
        providerMenuItem.submenu = mapProviderMenu
        view.addItem(providerMenuItem)
        view.addItem(.separator())
        view.addItem(withTitle: "放大", action: #selector(zoomIn), keyEquivalent: "+")
        // The same key without Shift, which most keyboards print as "=".
        let zoomInPlain = view.addItem(withTitle: "放大", action: #selector(zoomIn), keyEquivalent: "=")
        zoomInPlain.isHidden = true
        zoomInPlain.allowsKeyEquivalentWhenHidden = true
        view.addItem(withTitle: "缩小", action: #selector(zoomOut), keyEquivalent: "-")
        view.addItem(.separator())
        view.addItem(withTitle: "环境诊断…", action: #selector(openDiagnosticsClicked), keyEquivalent: "d")
        let aiPromptItem = NSMenuItem(title: "复制 AI 排障提示词", action: #selector(copyAIPromptFromMenuClicked), keyEquivalent: "P")
        aiPromptItem.keyEquivalentModifierMask = [.command, .shift]
        view.addItem(aiPromptItem)

        let windowItem = NSMenuItem()
        windowItem.title = "窗口"
        menu.addItem(windowItem)
        let windowMenu = NSMenu(title: "窗口")
        windowItem.submenu = windowMenu
        windowMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "关闭", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")

        NSApp.mainMenu = menu
    }

    /// A dialog opened from the menu bar while another one is open would wait behind it and appear unexpectedly later.
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard window.attachedSheet != nil else { return true }
        return ![#selector(about), #selector(openDiagnosticsClicked), #selector(followIPClicked), #selector(menuConfigureCustomMapProvider)]
            .contains(menuItem.action)
    }

    private func setupWindow() {
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1120, height: 740),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Mac位置修改"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = false
        window.minSize = NSSize(width: 760, height: 560)
        window.backgroundColor = .windowBackgroundColor
        window.delegate = self
        window.center()
        window.setFrameAutosaveName("MacLocationWindow") // moves the window to where it was last time

        let rootView = AppearanceObservingView(frame: window.contentRect(forFrameRect: window.frame))
        rootView.wantsLayer = true
        rootView.onAppearanceChange = { [weak self] in
            self?.handleAppearanceChange()
        }
        window.contentView = rootView
    }

    private func setupMapView() {
        guard let rootView = window.contentView else { return }
        mapView = MKMapView(frame: .zero)
        mapView.translatesAutoresizingMaskIntoConstraints = false
        mapView.delegate = self
        mapView.preferredConfiguration = MKStandardMapConfiguration(elevationStyle: .flat, emphasisStyle: .default)
        mapView.showsUserLocation = false
        mapView.showsCompass = false
        mapView.showsZoomControls = false
        mapView.showsScale = false
        mapView.isRotateEnabled = true
        mapView.isPitchEnabled = false
        mapView.register(ActivePinAnnotationView.self, forAnnotationViewWithReuseIdentifier: ActivePinAnnotationView.reuseID)
        mapView.register(SavedPinAnnotationView.self, forAnnotationViewWithReuseIdentifier: SavedPinAnnotationView.reuseID)

        let click = NSClickGestureRecognizer(target: self, action: #selector(handleMapClick(_:)))
        click.delegate = self
        click.delaysPrimaryMouseButtonEvents = false
        mapView.addGestureRecognizer(click)

        activeAnnotation = ActiveLocationAnnotation(
            coordinate: toMapCoordinate(selected),
            title: selected.name
        )
        mapView.addAnnotation(activeAnnotation)

        rootView.addSubview(mapView)
        NSLayoutConstraint.activate([
            mapView.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            mapView.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            mapView.topAnchor.constraint(equalTo: rootView.topAnchor),
            mapView.bottomAnchor.constraint(equalTo: rootView.bottomAnchor),
        ])
    }

    // MARK: - Liquid Glass Floating UI

    private func setupGlassOverlay() {
        guard let rootView = window.contentView else { return }
        let safeTop = (window.contentLayoutGuide as? NSLayoutGuide)?.topAnchor ?? rootView.topAnchor

        titlebarDragView = TitlebarDragView()
        buildInspectorCard()
        buildResultsPopover()
        buildProviderPicker()
        buildRightControls()
        buildBannersAndPills()

        rootView.addSubview(titlebarDragView)
        rootView.addSubview(inspectorCard)
        rootView.addSubview(resultsCard)
        rootView.addSubview(providerGlass)
        rootView.addSubview(rightControlCluster)
        rootView.addSubview(offlineBanner)
        rootView.addSubview(instructionPill)
        rootView.addSubview(attributionPill)
        rootView.addSubview(toastPill)

        let offlineCenter = offlineBanner.centerXAnchor.constraint(equalTo: rootView.centerXAnchor, constant: panelWidth / 2)
        offlineCenter.priority = .fittingSizeCompression
        let instructionCenter = instructionPill.centerXAnchor.constraint(equalTo: rootView.centerXAnchor, constant: panelWidth / 2)
        instructionCenter.priority = .fittingSizeCompression

        NSLayoutConstraint.activate([
            titlebarDragView.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            titlebarDragView.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            titlebarDragView.topAnchor.constraint(equalTo: rootView.topAnchor),
            titlebarDragView.bottomAnchor.constraint(equalTo: safeTop, constant: 8),

            inspectorCard.leadingAnchor.constraint(equalTo: rootView.leadingAnchor, constant: 14),
            inspectorCard.topAnchor.constraint(equalTo: safeTop, constant: 8),
            inspectorCard.widthAnchor.constraint(equalToConstant: panelWidth),
            inspectorCard.bottomAnchor.constraint(lessThanOrEqualTo: rootView.bottomAnchor, constant: -14),

            resultsCard.leadingAnchor.constraint(equalTo: searchWell.leadingAnchor),
            resultsCard.trailingAnchor.constraint(equalTo: searchWell.trailingAnchor),
            resultsCard.topAnchor.constraint(equalTo: searchWell.bottomAnchor, constant: 6),
            resultsCard.bottomAnchor.constraint(lessThanOrEqualTo: rootView.bottomAnchor, constant: -20),

            rightControlCluster.trailingAnchor.constraint(equalTo: rootView.trailingAnchor, constant: -14),
            rightControlCluster.topAnchor.constraint(equalTo: rootView.topAnchor, constant: 14),

            providerGlass.trailingAnchor.constraint(equalTo: rightControlCluster.leadingAnchor, constant: -10),
            providerGlass.topAnchor.constraint(equalTo: rightControlCluster.topAnchor),
            providerGlass.heightAnchor.constraint(equalToConstant: 38),

            offlineBanner.topAnchor.constraint(equalTo: safeTop, constant: 10),
            offlineCenter,
            offlineBanner.leadingAnchor.constraint(greaterThanOrEqualTo: inspectorCard.trailingAnchor, constant: 14),
            offlineBanner.trailingAnchor.constraint(lessThanOrEqualTo: providerGlass.leadingAnchor, constant: -12),

            instructionCenter,
            instructionPill.bottomAnchor.constraint(equalTo: rootView.bottomAnchor, constant: -18),
            instructionPill.leadingAnchor.constraint(greaterThanOrEqualTo: inspectorCard.trailingAnchor, constant: 14),
            instructionPill.trailingAnchor.constraint(lessThanOrEqualTo: attributionPill.leadingAnchor, constant: -10),

            attributionPill.trailingAnchor.constraint(equalTo: rootView.trailingAnchor, constant: -14),
            attributionPill.bottomAnchor.constraint(equalTo: rootView.bottomAnchor, constant: -18),

            toastPill.centerXAnchor.constraint(equalTo: instructionPill.centerXAnchor),
            toastPill.bottomAnchor.constraint(equalTo: instructionPill.topAnchor, constant: -10),
            toastPill.leadingAnchor.constraint(greaterThanOrEqualTo: inspectorCard.trailingAnchor, constant: 14),
            toastPill.trailingAnchor.constraint(lessThanOrEqualTo: rootView.trailingAnchor, constant: -14),
        ])
    }

    /// Floating glass card as tall as its content. In short windows the middle part scrolls; search and actions stay put.
    private func buildInspectorCard() {
        inspectorCard = GlassSurfaceView(cornerRadius: 24, allowsWindowDrag: true, fallbackMaterial: .hudWindow)
        let panel = inspectorCard.contentContainer

        buildSearchField()
        let footer = buildActionFooter()

        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 14, bottom: 14, right: 14)

        inputErrorLabel = makeWrappingLabel(LocationUILogic.invalidCoordinateError, size: 12, color: .panelBad)
        inputErrorLabel.isHidden = true
        let sections: [NSView] = [
            buildFavoritesBar(), buildPlaceHeader(), buildCoordinateReadout(), inputErrorLabel, buildCountrySyncGroup(), buildToolsGroup(),
        ]
        for section in sections {
            stack.addArrangedSubview(section)
            section.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -28).isActive = true
        }

        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        let scroll = OverlayScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.automaticallyAdjustsContentInsets = false
        scroll.documentView = document

        let hugContent = scroll.heightAnchor.constraint(equalTo: document.heightAnchor)
        // Below the window-size priority (500), so tall content scrolls instead of growing the window.
        hugContent.priority = NSLayoutConstraint.Priority(490)
        panel.addSubview(scroll)
        panel.addSubview(searchWell)
        panel.addSubview(footer)
        NSLayoutConstraint.activate([
            searchWell.topAnchor.constraint(equalTo: panel.topAnchor, constant: 14),
            searchWell.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 14),
            searchWell.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -14),
            scroll.topAnchor.constraint(equalTo: searchWell.bottomAnchor, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: panel.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: panel.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: footer.topAnchor),
            footer.leadingAnchor.constraint(equalTo: panel.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: panel.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: panel.bottomAnchor),
            hugContent,
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            stack.topAnchor.constraint(equalTo: document.topAnchor),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor),
        ])
    }

    private func buildSearchField() {
        searchWell = TranslucentWellView(cornerRadius: 18)
        let searchIcon = makeSymbolView("magnifyingglass", size: 13, weight: .medium, tint: .panelSecondary)

        searchField = NSTextField()
        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.isBordered = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.font = .systemFont(ofSize: 13)
        searchField.textColor = .labelColor
        searchField.placeholderAttributedString = NSAttributedString(
            string: "搜索地点、坐标或分享链接",
            attributes: [.foregroundColor: NSColor.panelTertiary, .font: NSFont.systemFont(ofSize: 13)]
        )
        searchField.usesSingleLineMode = true
        searchField.cell?.isScrollable = true
        searchField.cell?.wraps = false
        searchField.delegate = self
        suggestionCompleter.delegate = self
        suggestionCompleter.resultTypes = [.address, .pointOfInterest]
        // The whole world, so suggestions do not depend on where this Mac is.
        suggestionCompleter.region = MKCoordinateRegion(.world)
        searchField.setAccessibilityLabel("搜索地点、坐标或粘贴高德、苹果、Google 分享链接")

        searchKeyBadge = makeLabel("⌘F", size: 11, weight: .regular, color: .panelTertiary)
        clearSearchButton = GlassIconButton(
            symbol: "xmark.circle.fill", pointSize: 13, weight: .medium, tint: .panelSecondary,
            tooltip: "清空搜索", accessibilityLabel: "清空搜索", hoverRadius: 10,
            target: self, action: #selector(clearSearchClicked)
        )
        clearSearchButton.isHidden = true

        for view in [searchIcon, searchField!, searchKeyBadge!, clearSearchButton!] { searchWell.addSubview(view) }
        NSLayoutConstraint.activate([
            searchWell.heightAnchor.constraint(equalToConstant: 36),
            searchIcon.leadingAnchor.constraint(equalTo: searchWell.leadingAnchor, constant: 12),
            searchIcon.centerYAnchor.constraint(equalTo: searchWell.centerYAnchor),
            searchField.leadingAnchor.constraint(equalTo: searchIcon.trailingAnchor, constant: 7),
            searchField.centerYAnchor.constraint(equalTo: searchWell.centerYAnchor),
            searchField.trailingAnchor.constraint(equalTo: clearSearchButton.leadingAnchor, constant: -6),
            searchKeyBadge.trailingAnchor.constraint(equalTo: searchWell.trailingAnchor, constant: -13),
            searchKeyBadge.centerYAnchor.constraint(equalTo: searchWell.centerYAnchor),
            clearSearchButton.trailingAnchor.constraint(equalTo: searchWell.trailingAnchor, constant: -7),
            clearSearchButton.centerYAnchor.constraint(equalTo: searchWell.centerYAnchor),
            clearSearchButton.widthAnchor.constraint(equalToConstant: 20),
            clearSearchButton.heightAnchor.constraint(equalToConstant: 20),
        ])
    }

    private func buildFavoritesBar() -> NSView {
        favoritesChipStack = NSStackView()
        favoritesChipStack.translatesAutoresizingMaskIntoConstraints = false
        favoritesChipStack.orientation = .horizontal
        favoritesChipStack.alignment = .centerY
        favoritesChipStack.spacing = 6

        favoritesScroll = NSScrollView()
        favoritesScroll.translatesAutoresizingMaskIntoConstraints = false
        favoritesScroll.drawsBackground = false
        favoritesScroll.borderType = .noBorder
        favoritesScroll.documentView = favoritesChipStack
        favoritesScroll.isHidden = true
        NSLayoutConstraint.activate([
            favoritesScroll.heightAnchor.constraint(equalToConstant: 28),
            favoritesChipStack.heightAnchor.constraint(equalToConstant: 28),
        ])
        return favoritesScroll
    }

    private func buildPlaceHeader() -> NSView {
        locationTitleLabel = makeWrappingLabel("", size: 18, color: .labelColor)
        locationTitleLabel.font = .systemFont(ofSize: 18, weight: .bold)
        locationTitleLabel.maximumNumberOfLines = 2
        locationTitleLabel.cell?.truncatesLastVisibleLine = true
        locationTitleLabel.isSelectable = false
        locationSubtitleLabel = makeWrappingLabel("", size: 12, color: .panelSecondary)
        locationSubtitleLabel.maximumNumberOfLines = 2
        locationSubtitleLabel.cell?.truncatesLastVisibleLine = true
        locationSubtitleLabel.isSelectable = false

        favoriteHeaderButton = GlassIconButton(
            symbol: "star", pointSize: 14, weight: .medium, tint: .panelSecondary,
            tooltip: "收藏并在地图上标记", accessibilityLabel: "收藏当前位置", hoverRadius: 7,
            target: self, action: #selector(toggleHeaderFavorite)
        )
        copyButton = GlassIconButton(
            symbol: "doc.on.doc", pointSize: 13, weight: .medium, tint: .panelSecondary,
            tooltip: "复制坐标", accessibilityLabel: "复制坐标", hoverRadius: 7,
            target: self, action: #selector(copyCoordinates)
        )

        let header = NSView()
        header.translatesAutoresizingMaskIntoConstraints = false
        let compactHeight = header.heightAnchor.constraint(equalToConstant: 42)
        compactHeight.priority = .defaultLow
        let badge = IconTileView(symbol: "mappin.and.ellipse", color: .systemRed, size: 42)
        for view in [badge, locationTitleLabel!, locationSubtitleLabel!, favoriteHeaderButton!, copyButton!] { header.addSubview(view) }
        NSLayoutConstraint.activate([
            badge.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 2),
            badge.topAnchor.constraint(equalTo: header.topAnchor),
            header.heightAnchor.constraint(greaterThanOrEqualToConstant: 42),
            compactHeight,
            locationTitleLabel.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 11),
            locationTitleLabel.topAnchor.constraint(equalTo: header.topAnchor),
            locationTitleLabel.trailingAnchor.constraint(equalTo: favoriteHeaderButton.leadingAnchor, constant: -8),
            locationSubtitleLabel.leadingAnchor.constraint(equalTo: locationTitleLabel.leadingAnchor),
            locationSubtitleLabel.trailingAnchor.constraint(equalTo: locationTitleLabel.trailingAnchor),
            locationSubtitleLabel.topAnchor.constraint(equalTo: locationTitleLabel.bottomAnchor, constant: 2),
            locationSubtitleLabel.bottomAnchor.constraint(lessThanOrEqualTo: header.bottomAnchor),
            copyButton.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: 5),
            copyButton.topAnchor.constraint(equalTo: header.topAnchor, constant: 6),
            copyButton.widthAnchor.constraint(equalToConstant: 28),
            copyButton.heightAnchor.constraint(equalToConstant: 28),
            favoriteHeaderButton.trailingAnchor.constraint(equalTo: copyButton.leadingAnchor, constant: -2),
            favoriteHeaderButton.centerYAnchor.constraint(equalTo: copyButton.centerYAnchor),
            favoriteHeaderButton.widthAnchor.constraint(equalToConstant: 28),
            favoriteHeaderButton.heightAnchor.constraint(equalToConstant: 28),
        ])
        return header
    }

    private func buildCoordinateReadout() -> NSView {
        coordWell = TranslucentWellView(cornerRadius: 14)
        latField = makeCoordTextField(label: "纬度")
        lonField = makeCoordTextField(label: "经度")
        let lat = makeCoordCell(title: "纬度", field: latField)
        let lon = makeCoordCell(title: "经度", field: lonField)
        let divider = HairlineView(horizontal: false)
        for view in [lat, divider, lon] { coordWell.addSubview(view) }
        NSLayoutConstraint.activate([
            coordWell.heightAnchor.constraint(equalToConstant: 56),
            lat.leadingAnchor.constraint(equalTo: coordWell.leadingAnchor, constant: 12),
            lat.topAnchor.constraint(equalTo: coordWell.topAnchor),
            lat.bottomAnchor.constraint(equalTo: coordWell.bottomAnchor),
            lat.trailingAnchor.constraint(equalTo: divider.leadingAnchor, constant: -8),
            divider.centerXAnchor.constraint(equalTo: coordWell.centerXAnchor),
            divider.topAnchor.constraint(equalTo: coordWell.topAnchor, constant: 11),
            divider.bottomAnchor.constraint(equalTo: coordWell.bottomAnchor, constant: -11),
            lon.leadingAnchor.constraint(equalTo: divider.trailingAnchor, constant: 12),
            lon.topAnchor.constraint(equalTo: coordWell.topAnchor),
            lon.bottomAnchor.constraint(equalTo: coordWell.bottomAnchor),
            lon.trailingAnchor.constraint(equalTo: coordWell.trailingAnchor, constant: -8),
        ])
        return coordWell
    }

    private func buildCountrySyncGroup() -> NSView {
        let well = TranslucentWellView(cornerRadius: 14)
        let title = makeLabel("海外地区同步", size: 13, weight: .medium, color: .labelColor)

        syncCountrySwitch = NSSwitch()
        syncCountrySwitch.translatesAutoresizingMaskIntoConstraints = false
        syncCountrySwitch.controlSize = .small
        syncCountrySwitch.state = syncCountryCodeBeta ? .on : .off
        syncCountrySwitch.target = self
        syncCountrySwitch.action = #selector(syncCountryToggled)
        syncCountrySwitch.toolTip = "应用位置时同步系统国家码并清理地图缓存"
        syncCountrySwitch.setAccessibilityLabel("海外地区同步")

        let toggleRow = NSView()
        toggleRow.translatesAutoresizingMaskIntoConstraints = false
        let tile = IconTileView(symbol: "globe", color: .systemBlue, size: 24)
        for view in [tile, title, syncCountrySwitch!] { toggleRow.addSubview(view) }

        countryPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        countryPopup.translatesAutoresizingMaskIntoConstraints = false
        countryPopup.isBordered = false
        countryPopup.font = .systemFont(ofSize: 13)
        countryPopup.alignment = .right
        countryPopup.target = self
        countryPopup.action = #selector(countryPresetChanged)
        countryPopup.setAccessibilityLabel("目标国家")
        for preset in CountryCodePreset.presets {
            countryPopup.addItem(withTitle: preset.label)
            countryPopup.lastItem?.representedObject = preset.code
        }
        let pickerTitle = makeLabel("目标国家", size: 13, weight: .regular, color: .labelColor)
        let pickerRow = NSView()
        pickerRow.translatesAutoresizingMaskIntoConstraints = false
        pickerRow.addSubview(pickerTitle)
        pickerRow.addSubview(countryPopup)

        countryRowDetailLabel = makeWrappingLabel("", size: 12, color: .panelSecondary)
        countryRowDetailLabel.isSelectable = false
        let divider = HairlineView()
        countryPickerContainer = NSStackView(views: [divider, pickerRow, countryRowDetailLabel])
        countryPickerContainer.translatesAutoresizingMaskIntoConstraints = false
        countryPickerContainer.orientation = .vertical
        countryPickerContainer.alignment = .leading
        countryPickerContainer.spacing = 0
        countryPickerContainer.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 11, right: 0)
        countryPickerContainer.isHidden = !syncCountryCodeBeta

        let stack = NSStackView(views: [toggleRow, countryPickerContainer])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        well.addSubview(stack)
        for row in [toggleRow, countryPickerContainer!] { row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        for row in [divider, pickerRow, countryRowDetailLabel!] {
            row.widthAnchor.constraint(equalTo: countryPickerContainer.widthAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: well.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: well.trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: well.topAnchor),
            stack.bottomAnchor.constraint(equalTo: well.bottomAnchor),
            toggleRow.heightAnchor.constraint(equalToConstant: 42),
            tile.leadingAnchor.constraint(equalTo: toggleRow.leadingAnchor, constant: -2),
            tile.centerYAnchor.constraint(equalTo: toggleRow.centerYAnchor),
            title.leadingAnchor.constraint(equalTo: tile.trailingAnchor, constant: 10),
            title.centerYAnchor.constraint(equalTo: toggleRow.centerYAnchor),
            syncCountrySwitch.trailingAnchor.constraint(equalTo: toggleRow.trailingAnchor),
            syncCountrySwitch.centerYAnchor.constraint(equalTo: toggleRow.centerYAnchor),
            pickerRow.heightAnchor.constraint(equalToConstant: 38),
            pickerTitle.leadingAnchor.constraint(equalTo: pickerRow.leadingAnchor),
            pickerTitle.centerYAnchor.constraint(equalTo: pickerRow.centerYAnchor),
            countryPopup.leadingAnchor.constraint(greaterThanOrEqualTo: pickerTitle.trailingAnchor, constant: 8),
            countryPopup.trailingAnchor.constraint(equalTo: pickerRow.trailingAnchor, constant: 5),
            countryPopup.centerYAnchor.constraint(equalTo: pickerRow.centerYAnchor),
        ])
        return well
    }

    /// Diagnostics and location records as one grouped list.
    private func buildToolsGroup() -> NSView {
        let well = TranslucentWellView(cornerRadius: 14)
        func makeRow(_ title: String, symbol: String, color: NSColor, value: NSTextField, chevron: NSImageView, onClick: @escaping () -> Void) -> InteractiveRowButton {
            let row = InteractiveRowButton(cornerRadius: 14)
            row.onClick = onClick
            row.setAccessibilityLabel(title)
            let icon = IconTileView(symbol: symbol, color: color, size: 24)
            let label = makeLabel(title, size: 13, weight: .regular, color: .labelColor)
            for view in [icon, label, value, chevron] { row.addSubview(view) }
            NSLayoutConstraint.activate([
                row.heightAnchor.constraint(equalToConstant: 42),
                icon.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 10),
                icon.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                label.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 44),
                label.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                chevron.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -12),
                chevron.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                value.trailingAnchor.constraint(equalTo: chevron.leadingAnchor, constant: -7),
                value.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            ])
            return row
        }

        diagnosticsValueLabel = makeLabel("", size: 13, weight: .regular, color: .panelSecondary)
        diagnosticsButton = makeRow(
            "环境诊断", symbol: "stethoscope", color: .systemGreen, value: diagnosticsValueLabel,
            chevron: makeSymbolView("chevron.right", size: 10, weight: .semibold, tint: .panelTertiary)
        ) { [weak self] in self?.openDiagnosticsClicked() }
        diagnosticsButton.toolTip = "检查系统地区、网络出口、苹果地图、代理和系统国家码 ⌘D"

        recentCountLabel = makeLabel("0", size: 13, weight: .regular, color: .panelSecondary)
        recentChevron = makeSymbolView("chevron.right", size: 10, weight: .semibold, tint: .panelTertiary)
        let recordsRow = makeRow("位置记录", symbol: "clock.fill", color: .systemOrange, value: recentCountLabel, chevron: recentChevron) { [weak self] in
            self?.toggleRecents()
        }

        recentListStack = NSStackView()
        recentListStack.translatesAutoresizingMaskIntoConstraints = false
        recentListStack.orientation = .vertical
        recentListStack.alignment = .leading
        recentListStack.spacing = 0
        clearHistoryButton = NSButton(title: "清除本机位置记录…", target: self, action: #selector(clearHistoryClicked))
        clearHistoryButton.translatesAutoresizingMaskIntoConstraints = false
        clearHistoryButton.isBordered = false
        clearHistoryButton.font = .systemFont(ofSize: 12)
        clearHistoryButton.contentTintColor = .controlAccentColor
        recentDisclosureBody = NSStackView(views: [HairlineView(), recentListStack, clearHistoryButton])
        recentDisclosureBody.translatesAutoresizingMaskIntoConstraints = false
        recentDisclosureBody.orientation = .vertical
        recentDisclosureBody.alignment = .leading
        recentDisclosureBody.spacing = 4
        recentDisclosureBody.edgeInsets = NSEdgeInsets(top: 0, left: 4, bottom: 10, right: 4)
        recentDisclosureBody.isHidden = true

        let restartHint = makeLabel("通常不需要", size: 12, weight: .regular, color: .panelSecondary)
        restartRow = makeRow(
            "重启 Mac", symbol: "power", color: .systemGray, value: restartHint,
            chevron: makeSymbolView("chevron.right", size: 10, weight: .semibold, tint: .panelTertiary)
        ) { [weak self] in self?.restartClicked() }

        let driftRow = NSView()
        driftRow.translatesAutoresizingMaskIntoConstraints = false
        driftRow.toolTip = "MacGPS 打开时每 5 分钟读取一次系统位置，偏离所选位置就提醒；只在本机比较，不保存不发送"
        let driftIcon = IconTileView(symbol: "bell.fill", color: .systemPurple, size: 24)
        let driftLabel = makeLabel("偏离提醒", size: 13, weight: .regular, color: .labelColor)
        driftSwitch = NSSwitch()
        driftSwitch.translatesAutoresizingMaskIntoConstraints = false
        driftSwitch.controlSize = .small
        driftSwitch.state = defaults.bool(forKey: "driftAlert") ? .on : .off
        driftSwitch.target = self
        driftSwitch.action = #selector(driftToggled)
        driftSwitch.setAccessibilityLabel("偏离提醒")
        for view in [driftIcon, driftLabel, driftSwitch!] { driftRow.addSubview(view) }
        NSLayoutConstraint.activate([
            driftRow.heightAnchor.constraint(equalToConstant: 42),
            driftIcon.leadingAnchor.constraint(equalTo: driftRow.leadingAnchor, constant: 10),
            driftIcon.centerYAnchor.constraint(equalTo: driftRow.centerYAnchor),
            driftLabel.leadingAnchor.constraint(equalTo: driftRow.leadingAnchor, constant: 44),
            driftLabel.centerYAnchor.constraint(equalTo: driftRow.centerYAnchor),
            driftSwitch.trailingAnchor.constraint(equalTo: driftRow.trailingAnchor, constant: -12),
            driftSwitch.centerYAnchor.constraint(equalTo: driftRow.centerYAnchor),
        ])

        let divider = HairlineView()
        let driftDivider = HairlineView()
        let restartDivider = HairlineView()
        let stack = NSStackView(views: [diagnosticsButton, divider, driftRow, driftDivider, restartRow, restartDivider, recordsRow, recentDisclosureBody])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .trailing
        stack.spacing = 0
        well.addSubview(stack)
        for row in [diagnosticsButton!, driftRow, restartRow!, recordsRow, recentDisclosureBody!] { row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        for row in recentDisclosureBody.arrangedSubviews.dropLast() {
            row.widthAnchor.constraint(equalTo: recentDisclosureBody.widthAnchor, constant: -8).isActive = true
        }
        NSLayoutConstraint.activate([
            divider.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -44),
            driftDivider.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -44),
            restartDivider.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -44),
            stack.leadingAnchor.constraint(equalTo: well.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: well.trailingAnchor),
            stack.topAnchor.constraint(equalTo: well.topAnchor),
            stack.bottomAnchor.constraint(equalTo: well.bottomAnchor),
        ])
        return well
    }

    private func buildActionFooter() -> NSView {
        statusDot = NSView()
        statusDot.translatesAutoresizingMaskIntoConstraints = false
        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 4
        statusTitleLabel = makeLabel("尚未应用", size: 13, weight: .medium, color: .labelColor)
        statusTitleLabel.lineBreakMode = .byTruncatingTail
        statusDetailLabel = makeWrappingLabel("", size: 12, color: .panelSecondary)
        statusDetailLabel.isSelectable = false

        let detailDoc = FlippedView()
        detailDoc.translatesAutoresizingMaskIntoConstraints = false
        detailDoc.addSubview(statusDetailLabel)
        statusDetailScroll = OverlayScrollView()
        statusDetailScroll.translatesAutoresizingMaskIntoConstraints = false
        statusDetailScroll.drawsBackground = false
        statusDetailScroll.hasVerticalScroller = true
        statusDetailScroll.autohidesScrollers = true
        statusDetailScroll.borderType = .noBorder
        statusDetailScroll.documentView = detailDoc
        statusDetailHeightConstraint = statusDetailScroll.heightAnchor.constraint(equalToConstant: 0)

        let statusRow = NSView()
        statusRow.translatesAutoresizingMaskIntoConstraints = false
        for view in [statusDot!, statusTitleLabel!, statusDetailScroll!] { statusRow.addSubview(view) }
        NSLayoutConstraint.activate([
            statusDot.leadingAnchor.constraint(equalTo: statusRow.leadingAnchor, constant: 1),
            statusDot.centerYAnchor.constraint(equalTo: statusTitleLabel.centerYAnchor),
            statusDot.widthAnchor.constraint(equalToConstant: 8),
            statusDot.heightAnchor.constraint(equalToConstant: 8),
            statusTitleLabel.leadingAnchor.constraint(equalTo: statusDot.trailingAnchor, constant: 8),
            statusTitleLabel.trailingAnchor.constraint(equalTo: statusRow.trailingAnchor),
            statusTitleLabel.topAnchor.constraint(equalTo: statusRow.topAnchor),
            statusDetailScroll.leadingAnchor.constraint(equalTo: statusTitleLabel.leadingAnchor),
            statusDetailScroll.trailingAnchor.constraint(equalTo: statusRow.trailingAnchor),
            statusDetailScroll.topAnchor.constraint(equalTo: statusTitleLabel.bottomAnchor, constant: 3),
            statusDetailScroll.bottomAnchor.constraint(equalTo: statusRow.bottomAnchor),
            statusDetailHeightConstraint,
            detailDoc.widthAnchor.constraint(equalTo: statusDetailScroll.contentView.widthAnchor),
            statusDetailLabel.leadingAnchor.constraint(equalTo: detailDoc.leadingAnchor),
            statusDetailLabel.trailingAnchor.constraint(equalTo: detailDoc.trailingAnchor),
            statusDetailLabel.topAnchor.constraint(equalTo: detailDoc.topAnchor),
            statusDetailLabel.bottomAnchor.constraint(equalTo: detailDoc.bottomAnchor),
        ])

        statusAIPromptButton = GlassPillButton(
            title: "复制 AI 排障提示词", symbol: "sparkles", style: .secondary, height: 30, fontSize: 12,
            target: self, action: #selector(copyAIPromptFromErrorClicked)
        )
        statusAIPromptButton.toolTip = "复制本次报错与脱敏后的环境信息，粘贴给电脑上的 AI 助手继续排查"
        statusAIPromptButton.isHidden = true

        func action(_ title: String, _ style: GlassPillButton.Style, _ selector: Selector) -> GlassPillButton {
            GlassPillButton(title: title, style: style, height: 38, fontSize: 13, target: self, action: selector)
        }
        applyButton = action("应用位置", .primaryAccent, #selector(applyClicked))
        restoreButton = action("恢复定位", .secondary, #selector(restoreClicked))
        restartButton = action("立即重启 Mac", .primarySuccess, #selector(restartClicked))
        restartButton.isHidden = true
        checkButton = GlassPillButton(title: "核对定位是否生效", symbol: "checkmark.shield", style: .secondary, height: 30, fontSize: 12, target: self, action: #selector(checkLocationClicked))
        checkButton.toolTip = "读取一次系统当前返回的位置，只在本机与所选位置比较"
        checkButton.isHidden = true
        let actionRow = NSStackView(views: [applyButton, restoreButton])
        actionRow.orientation = .horizontal
        actionRow.spacing = 8
        applyButton.widthAnchor.constraint(equalTo: restoreButton.widthAnchor, multiplier: 1.45).isActive = true

        let stack = NSStackView(views: [statusRow, statusAIPromptButton, checkButton, restartButton, actionRow])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.setCustomSpacing(10, after: statusRow)
        for row in stack.arrangedSubviews { row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }

        let footer = NSView()
        footer.translatesAutoresizingMaskIntoConstraints = false
        let divider = HairlineView()
        footer.addSubview(divider)
        footer.addSubview(stack)
        NSLayoutConstraint.activate([
            divider.topAnchor.constraint(equalTo: footer.topAnchor),
            divider.leadingAnchor.constraint(equalTo: footer.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: footer.trailingAnchor),
            stack.topAnchor.constraint(equalTo: footer.topAnchor, constant: 13),
            stack.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -14),
            stack.bottomAnchor.constraint(equalTo: footer.bottomAnchor, constant: -14),
        ])
        return footer
    }

    private func buildResultsPopover() {
        resultsCard = GlassSurfaceView(cornerRadius: 12, fallbackMaterial: .popover)
        resultsCard.isHidden = true

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder

        resultsStack = NSStackView()
        resultsStack.translatesAutoresizingMaskIntoConstraints = false
        resultsStack.orientation = .vertical
        resultsStack.alignment = .leading
        resultsStack.spacing = 2
        resultsStack.edgeInsets = NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)

        let resultsDoc = FlippedView()
        resultsDoc.translatesAutoresizingMaskIntoConstraints = false
        resultsDoc.addSubview(resultsStack)
        scroll.documentView = resultsDoc
        resultsCard.contentContainer.addSubview(scroll)
        resultsHeightConstraint = scroll.heightAnchor.constraint(equalToConstant: 44)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: resultsCard.contentContainer.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: resultsCard.contentContainer.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: resultsCard.contentContainer.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: resultsCard.contentContainer.bottomAnchor),
            resultsHeightConstraint,
            resultsDoc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            resultsStack.leadingAnchor.constraint(equalTo: resultsDoc.leadingAnchor),
            resultsStack.trailingAnchor.constraint(equalTo: resultsDoc.trailingAnchor),
            resultsStack.topAnchor.constraint(equalTo: resultsDoc.topAnchor),
            resultsStack.bottomAnchor.constraint(equalTo: resultsDoc.bottomAnchor),
        ])
    }

    private func buildProviderPicker() {
        providerGlass = GlassSurfaceView(cornerRadius: 19, style: .regular, interactive: true, fallbackMaterial: .hudWindow)
        providerButton = GlassProviderPickerButton(
            title: currentMapProvider.shortName,
            symbol: currentMapProvider.symbolName
        )
        providerButton.onClick = { [weak self] in
            self?.showProviderPickerMenu()
        }
        providerGlass.contentContainer.addSubview(providerButton)
        NSLayoutConstraint.activate([
            providerButton.leadingAnchor.constraint(equalTo: providerGlass.contentContainer.leadingAnchor),
            providerButton.trailingAnchor.constraint(equalTo: providerGlass.contentContainer.trailingAnchor),
            providerButton.topAnchor.constraint(equalTo: providerGlass.contentContainer.topAnchor),
            providerButton.bottomAnchor.constraint(equalTo: providerGlass.contentContainer.bottomAnchor),
        ])
    }

    private func buildRightControls() {
        rightControlCluster = GlassClusterView(spacing: 10)
        let clusterStack = NSStackView()
        clusterStack.translatesAutoresizingMaskIntoConstraints = false
        clusterStack.orientation = .vertical
        clusterStack.alignment = .centerX
        clusterStack.spacing = 10

        utilityGlass = GlassSurfaceView(cornerRadius: 19, style: .regular, interactive: true, fallbackMaterial: .hudWindow)
        aboutButton = GlassIconButton(
            symbol: "info.circle",
            pointSize: 15,
            weight: .medium,
            tint: .labelColor,
            tooltip: "关于 MacGPS · 检查更新",
            accessibilityLabel: "关于 MacGPS",
            hoverRadius: 12,
            target: self,
            action: #selector(about)
        )
        updateDot.translatesAutoresizingMaskIntoConstraints = false
        updateDot.wantsLayer = true
        updateDot.layer?.backgroundColor = NSColor.systemRed.cgColor
        updateDot.layer?.cornerRadius = 3.5
        updateDot.isHidden = true
        updateDot.setAccessibilityElement(true)
        updateDot.setAccessibilityRole(.image)
        updateDot.setAccessibilityLabel("有新版本")
        aboutButton.addSubview(updateDot)
        NSLayoutConstraint.activate([
            updateDot.widthAnchor.constraint(equalToConstant: 7),
            updateDot.heightAnchor.constraint(equalToConstant: 7),
            updateDot.topAnchor.constraint(equalTo: aboutButton.topAnchor, constant: 8),
            updateDot.trailingAnchor.constraint(equalTo: aboutButton.trailingAnchor, constant: -8),
        ])
        let utilDivider = HairlineView()
        centerButton = GlassIconButton(
            symbol: "location.fill",
            pointSize: 14.5,
            weight: .medium,
            tint: .controlAccentColor,
            tooltip: "回到选定位置 ⌘0",
            accessibilityLabel: "回到选定位置",
            hoverRadius: 12,
            target: self,
            action: #selector(centerPin)
        )
        let followDivider = HairlineView()
        followIPButton = GlassIconButton(
            symbol: "network",
            pointSize: 14.5,
            weight: .medium,
            tint: .labelColor,
            tooltip: "跟随出口 IP 选点 ⌘I（向 3 个 IP 定位服务查询）",
            accessibilityLabel: "跟随出口 IP 选点",
            hoverRadius: 12,
            target: self,
            action: #selector(followIPClicked)
        )
        let utilStack = NSStackView(views: [aboutButton, utilDivider, centerButton, followDivider, followIPButton])
        utilStack.translatesAutoresizingMaskIntoConstraints = false
        utilStack.orientation = .vertical
        utilStack.alignment = .centerX
        utilStack.spacing = 0
        utilityGlass.contentContainer.addSubview(utilStack)
        NSLayoutConstraint.activate([
            utilityGlass.widthAnchor.constraint(equalToConstant: 38),
            utilStack.leadingAnchor.constraint(equalTo: utilityGlass.contentContainer.leadingAnchor),
            utilStack.trailingAnchor.constraint(equalTo: utilityGlass.contentContainer.trailingAnchor),
            utilStack.topAnchor.constraint(equalTo: utilityGlass.contentContainer.topAnchor),
            utilStack.bottomAnchor.constraint(equalTo: utilityGlass.contentContainer.bottomAnchor),
            aboutButton.widthAnchor.constraint(equalToConstant: 38),
            aboutButton.heightAnchor.constraint(equalToConstant: 37),
            utilDivider.widthAnchor.constraint(equalToConstant: 20),
            centerButton.widthAnchor.constraint(equalToConstant: 38),
            centerButton.heightAnchor.constraint(equalToConstant: 37),
            followDivider.widthAnchor.constraint(equalToConstant: 20),
            followIPButton.widthAnchor.constraint(equalToConstant: 38),
            followIPButton.heightAnchor.constraint(equalToConstant: 37),
        ])

        zoomGlass = GlassSurfaceView(cornerRadius: 19, style: .regular, interactive: true, fallbackMaterial: .hudWindow)
        zoomInButton = GlassIconButton(
            symbol: "plus",
            pointSize: 15,
            weight: .medium,
            tint: .labelColor,
            tooltip: "放大 ⌘+",
            accessibilityLabel: "放大",
            hoverRadius: 12,
            target: self,
            action: #selector(zoomIn)
        )
        let zoomDivider = HairlineView()
        zoomOutButton = GlassIconButton(
            symbol: "minus",
            pointSize: 15,
            weight: .medium,
            tint: .labelColor,
            tooltip: "缩小 ⌘-",
            accessibilityLabel: "缩小",
            hoverRadius: 12,
            target: self,
            action: #selector(zoomOut)
        )
        let zoomStack = NSStackView(views: [zoomInButton, zoomDivider, zoomOutButton])
        zoomStack.translatesAutoresizingMaskIntoConstraints = false
        zoomStack.orientation = .vertical
        zoomStack.alignment = .centerX
        zoomStack.spacing = 0
        zoomGlass.contentContainer.addSubview(zoomStack)
        NSLayoutConstraint.activate([
            zoomGlass.widthAnchor.constraint(equalToConstant: 38),
            zoomStack.leadingAnchor.constraint(equalTo: zoomGlass.contentContainer.leadingAnchor),
            zoomStack.trailingAnchor.constraint(equalTo: zoomGlass.contentContainer.trailingAnchor),
            zoomStack.topAnchor.constraint(equalTo: zoomGlass.contentContainer.topAnchor),
            zoomStack.bottomAnchor.constraint(equalTo: zoomGlass.contentContainer.bottomAnchor),
            zoomInButton.widthAnchor.constraint(equalToConstant: 38),
            zoomInButton.heightAnchor.constraint(equalToConstant: 37),
            zoomDivider.widthAnchor.constraint(equalToConstant: 20),
            zoomOutButton.widthAnchor.constraint(equalToConstant: 38),
            zoomOutButton.heightAnchor.constraint(equalToConstant: 37),
        ])

        compassGlass = GlassSurfaceView(cornerRadius: 19, style: .regular, interactive: true, fallbackMaterial: .hudWindow)
        compassButton = CompassDialButton(tooltip: "指南针（点击恢复正北 / 区级视野）", target: self, action: #selector(compassClicked))
        compassGlass.contentContainer.addSubview(compassButton)
        NSLayoutConstraint.activate([
            compassGlass.widthAnchor.constraint(equalToConstant: 38),
            compassGlass.heightAnchor.constraint(equalToConstant: 38),
            compassButton.leadingAnchor.constraint(equalTo: compassGlass.contentContainer.leadingAnchor),
            compassButton.trailingAnchor.constraint(equalTo: compassGlass.contentContainer.trailingAnchor),
            compassButton.topAnchor.constraint(equalTo: compassGlass.contentContainer.topAnchor),
            compassButton.bottomAnchor.constraint(equalTo: compassGlass.contentContainer.bottomAnchor),
        ])

        clusterStack.addArrangedSubview(utilityGlass)
        clusterStack.addArrangedSubview(zoomGlass)
        clusterStack.addArrangedSubview(compassGlass)
        rightControlCluster.contentContainer.addSubview(clusterStack)
        NSLayoutConstraint.activate([
            clusterStack.leadingAnchor.constraint(equalTo: rightControlCluster.contentContainer.leadingAnchor),
            clusterStack.trailingAnchor.constraint(equalTo: rightControlCluster.contentContainer.trailingAnchor),
            clusterStack.topAnchor.constraint(equalTo: rightControlCluster.contentContainer.topAnchor),
            clusterStack.bottomAnchor.constraint(equalTo: rightControlCluster.contentContainer.bottomAnchor),
        ])
    }

    private func buildBannersAndPills() {
        offlineBanner = GlassSurfaceView(cornerRadius: 16, style: .regular, interactive: false, fallbackMaterial: .hudWindow)
        offlineBanner.isHidden = true
        offlineLabel = makeLabel("地图暂时无法加载，请检查网络或切换地图提供商。", size: 11.5, weight: .medium, color: .panelSecondary)
        offlineLabel.lineBreakMode = .byTruncatingTail
        // Even a hidden banner takes part in the layout, so without this its text sets the smallest window width.
        offlineLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        offlineBanner.contentContainer.addSubview(offlineLabel)
        NSLayoutConstraint.activate([
            offlineLabel.leadingAnchor.constraint(equalTo: offlineBanner.contentContainer.leadingAnchor, constant: 14),
            offlineLabel.trailingAnchor.constraint(equalTo: offlineBanner.contentContainer.trailingAnchor, constant: -14),
            offlineLabel.topAnchor.constraint(equalTo: offlineBanner.contentContainer.topAnchor, constant: 8),
            offlineLabel.bottomAnchor.constraint(equalTo: offlineBanner.contentContainer.bottomAnchor, constant: -8),
        ])

        instructionPill = GlassSurfaceView(cornerRadius: 16, style: .regular, interactive: false, fallbackMaterial: .hudWindow)
        let instructionLabel = makeLabel("点击地图或拖动红色标记来选点", size: 11.5, weight: .medium, color: .panelSecondary)
        instructionLabel.lineBreakMode = .byTruncatingTail
        instructionLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        instructionPill.contentContainer.addSubview(instructionLabel)
        instructionPill.isHidden = defaults.bool(forKey: "hasPickedOnMap")
        NSLayoutConstraint.activate([
            instructionLabel.leadingAnchor.constraint(equalTo: instructionPill.contentContainer.leadingAnchor, constant: 14),
            instructionLabel.trailingAnchor.constraint(equalTo: instructionPill.contentContainer.trailingAnchor, constant: -14),
            instructionLabel.topAnchor.constraint(equalTo: instructionPill.contentContainer.topAnchor, constant: 7),
            instructionLabel.bottomAnchor.constraint(equalTo: instructionPill.contentContainer.bottomAnchor, constant: -7),
        ])

        attributionPill = GlassSurfaceView(cornerRadius: 12, style: .clear, interactive: false, fallbackMaterial: .hudWindow)
        attributionPill.isHidden = true
        attributionLabel = makeLabel("", size: 10, weight: .medium, color: .panelSecondary)
        attributionLabel.lineBreakMode = .byTruncatingTail
        attributionPill.contentContainer.addSubview(attributionLabel)
        NSLayoutConstraint.activate([
            attributionLabel.leadingAnchor.constraint(equalTo: attributionPill.contentContainer.leadingAnchor, constant: 10),
            attributionLabel.trailingAnchor.constraint(equalTo: attributionPill.contentContainer.trailingAnchor, constant: -10),
            attributionLabel.topAnchor.constraint(equalTo: attributionPill.contentContainer.topAnchor, constant: 5),
            attributionLabel.bottomAnchor.constraint(equalTo: attributionPill.contentContainer.bottomAnchor, constant: -5),
            attributionLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 190),
        ])

        toastPill = GlassSurfaceView(cornerRadius: 16, style: .regular, interactive: false, fallbackMaterial: .hudWindow)
        toastPill.isHidden = true
        toastLabel = makeLabel("", size: 12, weight: .medium, color: .labelColor)
        toastLabel.lineBreakMode = .byTruncatingMiddle // a long place name must not push the message out of the window
        toastLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        toastPill.contentContainer.addSubview(toastLabel)
        toastUndoButton = NSButton(title: "撤销", target: self, action: #selector(toastUndoClicked))
        toastUndoButton.translatesAutoresizingMaskIntoConstraints = false
        toastUndoButton.isBordered = false
        toastUndoButton.font = .systemFont(ofSize: 12, weight: .semibold)
        toastUndoButton.contentTintColor = .controlAccentColor
        toastUndoButton.isHidden = true
        toastPill.contentContainer.addSubview(toastUndoButton)
        toastTrailing = toastLabel.trailingAnchor.constraint(equalTo: toastPill.contentContainer.trailingAnchor, constant: -15)
        NSLayoutConstraint.activate([
            toastLabel.leadingAnchor.constraint(equalTo: toastPill.contentContainer.leadingAnchor, constant: 15),
            toastTrailing,
            toastUndoButton.trailingAnchor.constraint(equalTo: toastPill.contentContainer.trailingAnchor, constant: -15),
            toastUndoButton.centerYAnchor.constraint(equalTo: toastLabel.centerYAnchor),
            toastLabel.topAnchor.constraint(equalTo: toastPill.contentContainer.topAnchor, constant: 8),
            toastLabel.bottomAnchor.constraint(equalTo: toastPill.contentContainer.bottomAnchor, constant: -8),
        ])
    }

    private func setupClickDismissMonitor() {
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, !self.resultsCard.isHidden, event.window === self.window, let root = self.window.contentView else {
                return event
            }
            let p = root.convert(event.locationInWindow, from: nil)
            if !self.searchWell.frameIn(root).contains(p) && !self.resultsCard.frame.contains(p) {
                self.cancelSearch()
                self.hideResults()
            }
            return event
        }
    }

    // MARK: - Small UI Helpers

    private func makeLabel(_ text: String, size: CGFloat, weight: NSFont.Weight, color: NSColor) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = .systemFont(ofSize: size, weight: weight)
        label.textColor = color
        return label
    }

    private func makeWrappingLabel(_ text: String, size: CGFloat, color: NSColor) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = .systemFont(ofSize: size, weight: .regular)
        label.textColor = color
        label.lineBreakMode = .byWordWrapping
        return label
    }

    private func makeSymbolView(_ name: String, size: CGFloat, weight: NSFont.Weight, tint: NSColor) -> NSImageView {
        let cfg = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
        let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
        img?.isTemplate = true
        let iv = NSImageView(image: img ?? NSImage())
        iv.translatesAutoresizingMaskIntoConstraints = false
        iv.contentTintColor = tint
        iv.setContentHuggingPriority(.required, for: .horizontal)
        return iv
    }

    private func makeCoordTextField(label: String) -> NSTextField {
        let tf = NSTextField()
        tf.translatesAutoresizingMaskIntoConstraints = false
        tf.isBordered = false
        tf.drawsBackground = false
        tf.focusRingType = .none
        tf.font = .monospacedDigitSystemFont(ofSize: 15, weight: .medium)
        tf.textColor = .labelColor
        tf.usesSingleLineMode = true
        tf.cell?.isScrollable = true
        tf.cell?.wraps = false
        tf.delegate = self
        tf.setAccessibilityLabel(label)
        return tf
    }

    private func makeCoordCell(title: String, field: NSTextField) -> NSView {
        let cell = NSView()
        cell.translatesAutoresizingMaskIntoConstraints = false
        let label = makeLabel(title, size: 11, weight: .regular, color: .panelSecondary)
        cell.addSubview(label)
        cell.addSubview(field)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
            label.topAnchor.constraint(equalTo: cell.topAnchor, constant: 9),
            field.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
            field.trailingAnchor.constraint(equalTo: cell.trailingAnchor),
            field.topAnchor.constraint(equalTo: label.bottomAnchor, constant: 2),
        ])
        return cell
    }

    // MARK: - Map Camera, Providers & Annotations

    private func currentAppearanceIsDark() -> Bool {
        let appearance = window?.effectiveAppearance ?? NSApp.effectiveAppearance
        return appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    private func handleAppearanceChange() {
        let dark = currentAppearanceIsDark()
        guard dark != isDarkMode else { return }
        isDarkMode = dark
        if currentMapProvider.supportsDarkTileVariant {
            applyMapProvider(currentMapProvider, preserveViewport: true, announce: false)
        }
    }

    private func toMapCoordinate(_ point: LocationPoint) -> CLLocationCoordinate2D {
        let c = currentMapProvider.toDisplayCoordinate(lat: point.lat, lon: point.lon)
        return CLLocationCoordinate2D(latitude: c.lat, longitude: c.lon)
    }

    private func toWGS84Coordinate(_ coord: CLLocationCoordinate2D) -> (lat: Double, lon: Double) {
        currentMapProvider.toWGS84Coordinate(lat: coord.latitude, lon: coord.longitude)
    }

    private func applyMapProvider(_ newProvider: MapProvider, preserveViewport: Bool, announce: Bool) {
        let oldProvider = currentMapProvider
        let prevCamera = preserveViewport ? (mapView.camera.copy() as? MKMapCamera) : nil
        let prevWGSCenter: (lat: Double, lon: Double)? = prevCamera.map {
            oldProvider.toWGS84Coordinate(lat: $0.centerCoordinate.latitude, lon: $0.centerCoordinate.longitude)
        }

        if let oldOverlay = activeTileOverlay {
            mapView.removeOverlay(oldOverlay)
            activeTileOverlay = nil
        }

        currentMapProvider = newProvider
        offlineBanner.isHidden = true

        switch newProvider.kind {
        case .appleStandard:
            mapView.preferredConfiguration = MKStandardMapConfiguration(elevationStyle: .flat, emphasisStyle: .default)
        case .appleHybrid:
            mapView.preferredConfiguration = MKHybridMapConfiguration(elevationStyle: .flat)
        case .tileOverlay(let spec):
            mapView.preferredConfiguration = MKStandardMapConfiguration(elevationStyle: .flat, emphasisStyle: .default)
            let overlay = ProviderTileOverlay(
                spec: spec,
                isDark: isDarkMode,
                session: tileSession,
                userAgent: appAgent
            ) { [weak self] healthy in
                guard let self, self.activeTileOverlay != nil, self.currentMapProvider.id == newProvider.id else { return }
                if healthy {
                    self.offlineBanner.isHidden = true
                } else {
                    self.offlineLabel.stringValue = "无法加载「\(newProvider.shortName)」底图，请检查网络或切换其他地图提供商。"
                    self.offlineBanner.isHidden = false
                }
            }
            activeTileOverlay = overlay
            mapView.addOverlay(overlay, level: .aboveLabels)
        }

        activeAnnotation.coordinate = toMapCoordinate(selected)
        syncSavedAnnotationsOnMap()

        if preserveViewport,
           let cam = prevCamera,
           let wgs = prevWGSCenter,
           oldProvider.coordinateSystem != newProvider.coordinateSystem {
            let mapped = newProvider.toDisplayCoordinate(lat: wgs.lat, lon: wgs.lon)
            cam.centerCoordinate = CLLocationCoordinate2D(latitude: mapped.lat, longitude: mapped.lon)
            mapView.setCamera(cam, animated: false)
        }

        refreshProviderUI()
        if announce {
            showToast("已切换底图：\(newProvider.name)")
        }
    }

    private func refreshProviderUI() {
        providerButton?.update(title: currentMapProvider.shortName, symbol: currentMapProvider.symbolName)
        searchWell?.toolTip = LocationUILogic.disclosureText(
            mapProvider: currentMapProvider,
            searchEngine: currentSearchEngine
        )
        if currentMapProvider.attribution.isEmpty {
            attributionLabel?.stringValue = ""
            attributionPill?.isHidden = true
        } else {
            attributionLabel?.stringValue = currentMapProvider.attribution
            attributionPill?.isHidden = false
        }
        if let mapProviderMenu {
            populateProviderMenu(mapProviderMenu)
        }
    }

    private func addMenuSectionHeader(_ title: String, to menu: NSMenu) {
        if #available(macOS 14.0, *) {
            menu.addItem(.sectionHeader(title: title))
        } else {
            let header = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
        }
    }

    private func makeProviderMenuItem(provider: MapProvider, checked: Bool) -> NSMenuItem {
        let item = NSMenuItem(title: provider.name, action: #selector(menuSelectMapProvider(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = provider.id.rawValue
        item.state = checked ? .on : .off
        if let img = NSImage(systemSymbolName: provider.symbolName, accessibilityDescription: nil) {
            img.isTemplate = true
            item.image = img
        }
        if #available(macOS 14.4, *) {
            item.subtitle = provider.subtitle
        } else {
            item.toolTip = provider.subtitle
        }
        return item
    }

    private func populateProviderMenu(_ menu: NSMenu) {
        menu.removeAllItems()

        addMenuSectionHeader("系统地图", to: menu)
        for p in MapProviderCatalog.systemProviders {
            menu.addItem(makeProviderMenuItem(provider: p, checked: currentMapProvider.id == p.id))
        }

        menu.addItem(.separator())
        addMenuSectionHeader("第三方在线地图", to: menu)
        for p in MapProviderCatalog.thirdPartyProviders {
            menu.addItem(makeProviderMenuItem(provider: p, checked: currentMapProvider.id == p.id))
        }

        menu.addItem(.separator())
        addMenuSectionHeader("自定义", to: menu)
        if let cfg = customMapConfig {
            let customProvider = MapProviderCatalog.customProvider(from: cfg)
            menu.addItem(makeProviderMenuItem(provider: customProvider, checked: currentMapProvider.id == .custom))
            let editItem = NSMenuItem(title: "编辑自定义地图源…", action: #selector(menuConfigureCustomMapProvider), keyEquivalent: "")
            editItem.target = self
            if let img = NSImage(systemSymbolName: "pencil", accessibilityDescription: nil) {
                img.isTemplate = true
                editItem.image = img
            }
            menu.addItem(editItem)
        } else {
            let addItem = NSMenuItem(title: "自定义瓦片地图源…", action: #selector(menuConfigureCustomMapProvider), keyEquivalent: "")
            addItem.target = self
            if let img = NSImage(systemSymbolName: "slider.horizontal.3", accessibilityDescription: nil) {
                img.isTemplate = true
                addItem.image = img
            }
            if #available(macOS 14.4, *) {
                addItem.subtitle = "填写任意 XYZ / TMS 瓦片 URL 模板"
            }
            menu.addItem(addItem)
        }

        menu.addItem(.separator())
        addMenuSectionHeader("地点搜索服务", to: menu)
        for engine in MapSearchEngine.allCases {
            let item = NSMenuItem(title: engine.displayName, action: #selector(menuSelectSearchEngine(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = engine.rawValue
            item.state = (currentSearchEngine == engine) ? .on : .off
            if let img = NSImage(systemSymbolName: engine == .appleMaps ? "magnifyingglass" : "globe", accessibilityDescription: nil) {
                img.isTemplate = true
                item.image = img
            }
            if #available(macOS 14.4, *) {
                item.subtitle = engine.subtitle
            } else {
                item.toolTip = engine.subtitle
            }
            menu.addItem(item)
        }
    }

    private func showProviderPickerMenu() {
        guard !busy else { return }
        let menu = NSMenu(title: "地图提供商")
        populateProviderMenu(menu)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: providerGlass)
    }

    @objc private func menuSelectMapProvider(_ sender: NSMenuItem) {
        guard !busy, let raw = sender.representedObject as? String, let id = MapProviderID(rawValue: raw) else { return }
        if id == .custom && customMapConfig == nil {
            openCustomMapProviderSheet()
            return
        }
        let next = MapProviderCatalog.provider(for: id, customConfig: customMapConfig)
        guard next != currentMapProvider else { return }
        defaults.set(next.id.rawValue, forKey: "mapProviderID")
        applyMapProvider(next, preserveViewport: true, announce: true)
    }

    @objc private func menuSelectSearchEngine(_ sender: NSMenuItem) {
        guard !busy, let raw = sender.representedObject as? String, let engine = MapSearchEngine(rawValue: raw) else { return }
        guard engine != currentSearchEngine else { return }
        cancelSearch()
        hideResults()
        currentSearchEngine = engine
        defaults.set(engine.rawValue, forKey: "searchEngine")
        refreshProviderUI()
        showToast("已切换搜索源：\(engine.shortName)")
    }

    @objc private func menuConfigureCustomMapProvider() {
        guard !busy else { return }
        openCustomMapProviderSheet()
    }

    private func openCustomMapProviderSheet(
        draftName: String? = nil,
        draftURL: String? = nil,
        draftSubdomains: String? = nil,
        draftMaxZoom: Int? = nil,
        draftCoordSystem: MapCoordinateSystem? = nil,
        errorMessage: String? = nil
    ) {
        let existing = customMapConfig
        let alert = NSAlert()
        alert.messageText = "自定义瓦片地图源"
        alert.informativeText = errorMessage
            ?? "支持任意 XYZ 或 TMS 瓦片服务（例如天地图、腾讯地图、Mapbox 或自建瓦片）。URL 模板须包含 {z}、{x} 和 {y}（或 {-y}）。"

        let width: CGFloat = 380
        let container = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 196))

        func addFieldRow(title: String, y: CGFloat, value: String, placeholder: String) -> NSTextField {
            let lbl = NSTextField(labelWithString: title)
            lbl.font = .systemFont(ofSize: 11.5, weight: .medium)
            lbl.textColor = .panelSecondary
            lbl.frame = NSRect(x: 0, y: y + 23, width: width, height: 16)
            container.addSubview(lbl)

            let tf = NSTextField(frame: NSRect(x: 0, y: y, width: width, height: 22))
            tf.stringValue = value
            tf.placeholderString = placeholder
            tf.font = .systemFont(ofSize: 12)
            tf.usesSingleLineMode = true
            tf.cell?.isScrollable = true
            container.addSubview(tf)
            return tf
        }

        let nameField = addFieldRow(
            title: "显示名称",
            y: 154,
            value: draftName ?? existing?.name ?? "",
            placeholder: "例如：自建地图 / 天地图 / Mapbox"
        )
        let urlField = addFieldRow(
            title: "瓦片 URL 模板（必填）",
            y: 104,
            value: draftURL ?? existing?.urlTemplate ?? "",
            placeholder: "https://{s}.tile.example.com/{z}/{x}/{y}.png"
        )

        let subLabel = NSTextField(labelWithString: "子域 {s}（可选，逗号分隔）")
        subLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        subLabel.textColor = .panelSecondary
        subLabel.frame = NSRect(x: 0, y: 77, width: 250, height: 16)
        container.addSubview(subLabel)

        let subField = NSTextField(frame: NSRect(x: 0, y: 54, width: 250, height: 22))
        subField.stringValue = draftSubdomains ?? existing?.subdomains.joined(separator: ",") ?? ""
        subField.placeholderString = "例如：a,b,c 或 1,2,3,4"
        subField.font = .systemFont(ofSize: 12)
        container.addSubview(subField)

        let zoomLabel = NSTextField(labelWithString: "最大缩放级别")
        zoomLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        zoomLabel.textColor = .panelSecondary
        zoomLabel.frame = NSRect(x: 266, y: 77, width: width - 266, height: 16)
        container.addSubview(zoomLabel)

        let zoomField = NSTextField(frame: NSRect(x: 266, y: 54, width: width - 266, height: 22))
        zoomField.stringValue = String(draftMaxZoom ?? existing?.maxZoom ?? 18)
        zoomField.placeholderString = "18"
        zoomField.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        container.addSubview(zoomField)

        let coordLabel = NSTextField(labelWithString: "坐标系")
        coordLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        coordLabel.textColor = .panelSecondary
        coordLabel.frame = NSRect(x: 0, y: 26, width: width, height: 16)
        container.addSubview(coordLabel)

        let coordPopup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: width, height: 24), pullsDown: false)
        coordPopup.addItems(withTitles: [
            MapCoordinateSystem.wgs84.displayName,
            MapCoordinateSystem.gcj02.displayName,
        ])
        let selectedCoord = draftCoordSystem ?? existing?.coordinateSystem ?? .wgs84
        coordPopup.selectItem(at: selectedCoord == .gcj02 ? 1 : 0)
        container.addSubview(coordPopup)

        alert.accessoryView = container
        alert.addButton(withTitle: "保存并切换")
        alert.addButton(withTitle: "取消")
        alert.window.initialFirstResponder = urlField.stringValue.isEmpty ? urlField : nameField

        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            let enteredName = nameField.stringValue
            let enteredURL = urlField.stringValue
            let enteredSubs = subField.stringValue
            let enteredZoom = Int(zoomField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 18
            let enteredCoord: MapCoordinateSystem = (coordPopup.indexOfSelectedItem == 1) ? .gcj02 : .wgs84

            switch CustomMapProviderConfig.validated(
                name: enteredName,
                urlTemplate: enteredURL,
                subdomainsText: enteredSubs,
                maxZoom: enteredZoom,
                coordinateSystem: enteredCoord
            ) {
            case .success(let config):
                self.customMapConfig = config
                self.defaults.set(config.toDictionary(), forKey: "customMapProvider")
                self.defaults.set(MapProviderID.custom.rawValue, forKey: "mapProviderID")
                let provider = MapProviderCatalog.customProvider(from: config)
                self.applyMapProvider(provider, preserveViewport: true, announce: true)
            case .failure(let err):
                self.openCustomMapProviderSheet(
                    draftName: enteredName,
                    draftURL: enteredURL,
                    draftSubdomains: enteredSubs,
                    draftMaxZoom: enteredZoom,
                    draftCoordSystem: enteredCoord,
                    errorMessage: "配置有误：\(err.message)"
                )
            }
        }
    }

    private func mapPadding() -> NSEdgeInsets {
        let wide = (window?.contentView?.bounds.width ?? 1120) > 560
        return NSEdgeInsets(top: 44, left: wide ? panelWidth + 28 : 24, bottom: 44, right: 56)
    }

    private func centerMap(on point: LocationPoint, spanMeters: CLLocationDistance? = nil, animated: Bool) {
        let coord = toMapCoordinate(point)
        let meters: CLLocationDistance
        if let spanMeters {
            meters = spanMeters
        } else {
            let currentLatMeters = mapView.region.span.latitudeDelta * 111_000
            meters = (currentLatMeters > 500 && currentLatMeters < defaultSpanMeters) ? currentLatMeters : defaultSpanMeters
        }
        // Worked out in map points, because degrees jump at 180° and the map itself ends at 85° north and south.
        let center = MKMapPoint(CLLocationCoordinate2D(latitude: min(85, max(-85, coord.latitude)), longitude: coord.longitude))
        let side = meters * MKMapPointsPerMeterAtLatitude(center.coordinate.latitude)
        let rect = MKMapRect(x: center.x - side / 2, y: center.y - side / 2, width: side, height: side)
        mapView.setVisibleMapRect(rect, edgePadding: mapPadding(), animated: animated)
    }

    private func syncSavedAnnotationsOnMap() {
        if !savedAnnotations.isEmpty {
            mapView.removeAnnotations(savedAnnotations)
        }
        let pinned = savedPlaces.filter { $0.showPin }
        savedAnnotations = pinned.map { place in
            SavedPlaceAnnotation(
                place: place,
                displayCoordinate: toMapCoordinate(place.point),
                overlapsActivePin: place.matchesCoordinate(selected)
            )
        }
        if !savedAnnotations.isEmpty {
            mapView.addAnnotations(savedAnnotations)
        }
    }

    // MARK: - MKMapViewDelegate & Map Gestures

    func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
        if let tileOverlay = overlay as? MKTileOverlay {
            return MKTileOverlayRenderer(tileOverlay: tileOverlay)
        }
        return MKOverlayRenderer(overlay: overlay)
    }

    func gestureRecognizer(_ gestureRecognizer: NSGestureRecognizer, shouldAttemptToRecognizeWith event: NSEvent) -> Bool {
        guard !busy else { return false }
        let pt = mapView.convert(event.locationInWindow, from: nil)
        if let hit = mapView.hitTest(pt) {
            var cursor: NSView? = hit
            while let v = cursor {
                if v is MKAnnotationView { return false }
                cursor = v.superview
            }
        }
        return true
    }

    /// The hint has done its job once a place was picked on the map.
    private func hideMapHint() {
        defaults.set(true, forKey: "hasPickedOnMap")
        instructionPill.isHidden = true
    }

    @objc private func handleMapClick(_ recognizer: NSClickGestureRecognizer) {
        guard !busy, recognizer.state == .ended else { return }
        let pt = recognizer.location(in: mapView)
        let displayCoord = mapView.convert(pt, toCoordinateFrom: mapView)
        let wgs = toWGS84Coordinate(displayCoord)
        guard LocationUILogic.isValidCoordinate(lat: wgs.lat, lon: wgs.lon) else { return }
        cancelSearch()
        hideResults()
        window.makeFirstResponder(nil)
        resetWindowCursor()
        applySelectionToUI(
            LocationPoint(lat: wgs.lat, lon: wgs.lon, name: "地图选点"),
            moveMap: false,
            fly: false,
            persist: true
        )
        hideMapHint()
    }

    func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
        if annotation is ActiveLocationAnnotation {
            let view = mapView.dequeueReusableAnnotationView(withIdentifier: ActivePinAnnotationView.reuseID, for: annotation) as! ActivePinAnnotationView
            view.annotation = annotation
            view.isDraggable = !busy
            return view
        }
        if let saved = annotation as? SavedPlaceAnnotation {
            let view = mapView.dequeueReusableAnnotationView(withIdentifier: SavedPinAnnotationView.reuseID, for: annotation) as! SavedPinAnnotationView
            view.annotation = saved
            view.configure(with: saved)
            return view
        }
        return nil
    }

    func mapView(_ mapView: MKMapView, didSelect view: MKAnnotationView) {
        guard !busy, let saved = view.annotation as? SavedPlaceAnnotation,
              let place = savedPlaces.first(where: { $0.id == saved.placeID }) else { return }
        mapView.deselectAnnotation(saved, animated: false)
        cancelSearch()
        hideResults()
        window.makeFirstResponder(nil)
        resetWindowCursor()
        applySelectionToUI(place.point, moveMap: true, fly: true, persist: true)
    }

    func mapView(_ mapView: MKMapView, annotationView view: MKAnnotationView, didChange newState: MKAnnotationView.DragState, fromOldState oldState: MKAnnotationView.DragState) {
        guard !busy, let ann = view.annotation as? ActiveLocationAnnotation else { return }
        switch newState {
        case .ending, .canceling:
            let wgs = toWGS84Coordinate(ann.coordinate)
            view.setDragState(.none, animated: false)
            if LocationUILogic.isValidCoordinate(lat: wgs.lat, lon: wgs.lon) {
                applySelectionToUI(
                    LocationPoint(lat: wgs.lat, lon: wgs.lon, name: "地图选点"),
                    moveMap: false,
                    fly: false,
                    persist: true
                )
                hideMapHint()
            }
        default:
            break
        }
    }

    func mapViewDidChangeVisibleRegion(_ mapView: MKMapView) {
        compassButton?.headingDegrees = mapView.camera.heading
    }

    func mapViewDidFailLoadingMap(_ mapView: MKMapView, withError error: Error) {
        guard !currentMapProvider.usesTileOverlay else { return }
        offlineLabel.stringValue = "地图暂时无法加载，请检查网络或切换地图提供商。"
        offlineBanner.isHidden = false
    }

    func mapViewDidFinishLoadingMap(_ mapView: MKMapView) {
        guard !currentMapProvider.usesTileOverlay else { return }
        offlineBanner.isHidden = true
    }

    // MARK: - Selection, Status, Favorites Bar, Records & Toast

    private func sameCoordinates(_ a: LocationPoint, _ b: LocationPoint) -> Bool {
        a.formattedLat == b.formattedLat && a.formattedLon == b.formattedLon
    }

    private func applySelectionToUI(_ point: LocationPoint, moveMap: Bool, fly: Bool, persist: Bool, resetStatus: Bool = true) {
        guard point.isValid else { return }
        // A lookup that is still running must not replace this newer choice.
        cancelSearch()
        hideResults()
        // Compared as shown: applying reads the rounded fields, which must not count as another place.
        let changed = !sameCoordinates(selected, point)
        selected = point

        activeAnnotation.coordinate = toMapCoordinate(point)
        activeAnnotation.title = point.name
        let title = PlaceTitle(point.name)
        locationTitleLabel.stringValue = title.main
        locationTitleLabel.toolTip = point.name
        locationSubtitleLabel.stringValue = title.detail ?? "所选位置"
        latField.stringValue = point.formattedLat
        lonField.stringValue = point.formattedLon
        inputErrorLabel.isHidden = true
        applyButton.isEnabled = !busy
        updateHeaderFavoriteAppearance()
        refreshFavoriteChipSelection()
        syncSavedAnnotationsOnMap()

        if changed {
            resolvedGeocodedISO = nil
            resolvedTimeZoneID = nil
            refreshCountrySyncUI()
            scheduleCountryGeocode(for: point)
        }
        if changed && resetStatus {
            setRestartRecommended(false)
            setStatus(StatusMessage(title: "尚未应用", detail: "点击应用位置以更改系统定位。", tone: .neutral))
        }
        if persist {
            defaults.set(point.toDictionary(), forKey: "selection")
        }
        if moveMap {
            centerMap(on: point, spanMeters: fly ? nil : defaultSpanMeters, animated: fly)
        }
    }

    private func validateCoordinateInputs() -> LocationPoint? {
        let parsed = LocationUILogic.validateFields(
            latText: latField.stringValue,
            lonText: lonField.stringValue,
            currentSelection: selected
        )
        let valid = parsed != nil
        inputErrorLabel.isHidden = valid
        applyButton.isEnabled = !busy && valid
        return parsed
    }

    private func showResult(_ status: StatusMessage) {
        setStatus(status)
        resultStatus = status
        updateCheckButton()
    }

    private func setStatus(_ status: StatusMessage) {
        resultStatus = nil
        checkButton.isHidden = true
        statusTitleLabel.stringValue = status.title
        statusDetailLabel.stringValue = status.detail

        statusDot.layer?.removeAllAnimations()
        let showDetail: Bool
        switch status.tone {
        case .neutral:
            statusDot.layer?.backgroundColor = NSColor.panelTertiary.cgColor
            statusTitleLabel.textColor = .labelColor
            statusDetailLabel.textColor = .panelSecondary
            showDetail = !status.detail.isEmpty
        case .busy:
            statusDot.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
            statusTitleLabel.textColor = .labelColor
            statusDetailLabel.textColor = .panelSecondary
            showDetail = true
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = 1.0
            pulse.toValue = 0.25
            pulse.duration = 0.75
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            statusDot.layer?.add(pulse, forKey: "pulse")
        case .success:
            statusDot.layer?.backgroundColor = NSColor.panelGood.cgColor
            statusTitleLabel.textColor = .panelGood
            statusDetailLabel.textColor = .panelSecondary
            lastErrorStatus = nil
            showDetail = true
        case .error:
            statusDot.layer?.backgroundColor = NSColor.systemRed.cgColor
            statusTitleLabel.textColor = .panelBad
            statusDetailLabel.textColor = .panelSecondary
            lastErrorStatus = status
            showDetail = true
        }

        if showDetail && !status.detail.isEmpty {
            statusDetailScroll.isHidden = false
            let availableWidth = max(statusDetailScroll.contentSize.width, 270)
            let attr = NSAttributedString(string: status.detail, attributes: [.font: NSFont.systemFont(ofSize: 12)])
            let measured = attr.boundingRect(with: NSSize(width: availableWidth, height: 1000), options: [.usesLineFragmentOrigin, .usesFontLeading])
            statusDetailHeightConstraint.constant = min(max(ceil(measured.height) + 4, 18), 96)
        } else {
            statusDetailScroll.isHidden = true
            statusDetailHeightConstraint.constant = 0
        }

        let showAIErrorButton = (status.tone == .error)
        statusAIPromptButton.isHidden = !showAIErrorButton
    }

    private func setBusy(_ value: Bool) {
        busy = value
        if value {
            // A reading that is still under way could otherwise arrive after the real location is back.
            driftProbe?.cancel()
            driftProbe = nil
        }
        let coordsValid = inputErrorLabel.isHidden
        applyButton.isEnabled = !value && coordsValid
        applyButton.title = value ? "正在处理…" : "应用位置"
        restoreButton.isEnabled = !value
        restartButton.isEnabled = !value
        checkButton.isEnabled = !value
        restartRow.isEnabled = !value
        latField.isEnabled = !value
        lonField.isEnabled = !value
        searchField.isEnabled = !value
        clearSearchButton.isEnabled = !value
        providerButton.isEnabled = !value
        centerButton.isEnabled = !value
        followIPButton.isEnabled = !value
        zoomInButton.isEnabled = !value
        zoomOutButton.isEnabled = !value
        compassButton.isEnabled = !value
        favoriteHeaderButton.isEnabled = !value
        clearHistoryButton.isEnabled = !value
        syncCountrySwitch.isEnabled = !value
        countryPopup.isEnabled = !value && syncCountryCodeBeta
        diagnosticsButton.isEnabled = !value
        mapView.isScrollEnabled = !value
        mapView.isZoomEnabled = !value
        mapView.isRotateEnabled = !value
        if let activeView = mapView.view(for: activeAnnotation) {
            activeView.isDraggable = !value
        }
        for case let chip as FavoriteChipButton in favoritesChipStack.arrangedSubviews {
            chip.isEnabled = !value
        }
        if value {
            hideResults()
        } else {
            // After the caller has shown its own result.
            DispatchQueue.main.async { [weak self] in self?.networkPathChanged() }
        }
        for case let row as InteractiveRowButton in recentListStack.arrangedSubviews {
            row.isEnabled = !value
            for sub in row.subviews {
                if let btn = sub as? NSButton { btn.isEnabled = !value }
            }
        }
    }

    private func persistSavedPlaces() {
        let serialized = savedPlaces.map { $0.toDictionary() }
        defaults.set(serialized, forKey: "savedPlaces")
        defaults.set(serialized, forKey: "recents")
    }

    private func updateHeaderFavoriteAppearance() {
        let isFav = savedPlaces.first(where: { $0.matchesCoordinate(selected) })?.isFavorite ?? false
        let cfg = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .medium)
        let img = NSImage(systemSymbolName: isFav ? "star.fill" : "star", accessibilityDescription: isFav ? "取消收藏" : "收藏当前位置")?
            .withSymbolConfiguration(cfg)
        img?.isTemplate = true
        favoriteHeaderButton.image = img
        favoriteHeaderButton.contentTintColor = isFav ? .systemYellow : .panelSecondary
        favoriteHeaderButton.toolTip = isFav ? "取消收藏" : "收藏并在地图上标记"
    }

    private func makePlaceContextMenu(for place: SavedPlace) -> NSMenu {
        let menu = NSMenu()
        let items: [(String, Selector)] = [
            ("定位到此位置", #selector(menuSelectPlace(_:))),
            (place.showPin ? "隐藏地图图钉" : "在地图上打图钉", #selector(menuTogglePin(_:))),
            (place.isFavorite ? "取消收藏" : "收藏此位置", #selector(menuToggleFavorite(_:))),
            ("重命名…", #selector(menuRenamePlace(_:))),
        ]
        for (title, sel) in items {
            let item = NSMenuItem(title: title, action: sel, keyEquivalent: "")
            item.representedObject = place.id
            item.target = self
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let del = NSMenuItem(title: "删除此记录", action: #selector(menuDeletePlace(_:)), keyEquivalent: "")
        del.representedObject = place.id
        del.target = self
        menu.addItem(del)
        return menu
    }

    private func renderFavoritesBar() {
        let favorites = savedPlaces.filter { $0.isFavorite }
        favoritesChipStack.arrangedSubviews.forEach {
            favoritesChipStack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        favoritesScroll.isHidden = favorites.isEmpty

        for place in favorites {
            let chip = FavoriteChipButton(title: PlaceTitle(place.name).main, active: place.matchesCoordinate(selected))
            chip.identifier = NSUserInterfaceItemIdentifier(place.id)
            chip.isEnabled = !busy
            chip.menu = makePlaceContextMenu(for: place)
            chip.onClick = { [weak self] in
                guard let self, !self.busy else { return }
                self.applySelectionToUI(place.point, moveMap: true, fly: true, persist: true)
            }
            favoritesChipStack.addArrangedSubview(chip)
        }
    }

    private func refreshFavoriteChipSelection() {
        for case let chip as FavoriteChipButton in favoritesChipStack.arrangedSubviews {
            if let id = chip.identifier?.rawValue,
               let place = savedPlaces.first(where: { $0.id == id }) {
                chip.isActive = place.matchesCoordinate(selected)
            }
        }
    }

    private func renderSavedPlacesUI() {
        renderFavoritesBar()
        recentCountLabel.stringValue = "\(savedPlaces.count)"
        recentListStack.arrangedSubviews.forEach {
            recentListStack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        updateHeaderFavoriteAppearance()

        for place in savedPlaces {
            let row = InteractiveRowButton(cornerRadius: 9)
            row.isEnabled = !busy
            row.menu = makePlaceContextMenu(for: place)
            row.onClick = { [weak self] in
                guard let self, !self.busy else { return }
                self.applySelectionToUI(place.point, moveMap: true, fly: true, persist: true)
            }

            let title = PlaceTitle(place.name)
            row.toolTip = place.name
            row.setAccessibilityLabel(place.name)
            let nameLabel = makeLabel(title.main, size: 13, weight: .regular, color: .labelColor)
            nameLabel.lineBreakMode = .byTruncatingTail
            let detailLabel = makeLabel(title.detail ?? place.shortPair, size: 11, weight: .regular, color: .panelSecondary)
            detailLabel.lineBreakMode = .byTruncatingTail
            for label in [nameLabel, detailLabel] { label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }

            let favBtn = GlassIconButton(
                symbol: place.isFavorite ? "star.fill" : "star",
                pointSize: 12.5,
                weight: .medium,
                tint: place.isFavorite ? .systemYellow : .panelTertiary,
                tooltip: place.isFavorite ? "取消收藏" : "收藏",
                accessibilityLabel: place.isFavorite ? "取消收藏" : "收藏",
                hoverRadius: 6,
                target: self,
                action: #selector(rowToggleFavorite(_:))
            )
            let moreBtn = GlassIconButton(
                symbol: "ellipsis", pointSize: 13, weight: .medium, tint: .panelSecondary,
                tooltip: "更多：图钉、重命名、删除", accessibilityLabel: "更多操作", hoverRadius: 6,
                target: self, action: #selector(rowShowMenu(_:))
            )
            for button in [favBtn, moreBtn] {
                button.identifier = NSUserInterfaceItemIdentifier(place.id)
                button.isEnabled = !busy
            }

            for view in [nameLabel, detailLabel, favBtn, moreBtn] { row.addSubview(view) }
            NSLayoutConstraint.activate([
                row.heightAnchor.constraint(equalToConstant: 44),
                nameLabel.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 8),
                nameLabel.trailingAnchor.constraint(lessThanOrEqualTo: favBtn.leadingAnchor, constant: -6),
                nameLabel.topAnchor.constraint(equalTo: row.topAnchor, constant: 6),
                detailLabel.leadingAnchor.constraint(equalTo: nameLabel.leadingAnchor),
                detailLabel.trailingAnchor.constraint(lessThanOrEqualTo: favBtn.leadingAnchor, constant: -6),
                detailLabel.topAnchor.constraint(equalTo: nameLabel.bottomAnchor, constant: 1),
                moreBtn.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -4),
                moreBtn.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                moreBtn.widthAnchor.constraint(equalToConstant: 26),
                moreBtn.heightAnchor.constraint(equalToConstant: 26),
                favBtn.trailingAnchor.constraint(equalTo: moreBtn.leadingAnchor),
                favBtn.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                favBtn.widthAnchor.constraint(equalToConstant: 26),
                favBtn.heightAnchor.constraint(equalToConstant: 26),
            ])
            recentListStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: recentListStack.widthAnchor).isActive = true
        }
        syncSavedAnnotationsOnMap()
    }

    private func toggleRecents() {
        recentsExpanded.toggle()
        let symbol = NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
        let image = NSImage(systemSymbolName: recentsExpanded ? "chevron.down" : "chevron.right", accessibilityDescription: nil)?.withSymbolConfiguration(symbol)
        image?.isTemplate = true
        recentChevron.image = image
        // The card takes its new size at once: animating it made the blurred background shoot out above the card and slide back.
        recentDisclosureBody.isHidden = !recentsExpanded
        window.contentView?.layoutSubtreeIfNeeded()
        guard recentsExpanded, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        recentDisclosureBody.alphaValue = 0
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            recentDisclosureBody.animator().alphaValue = 1
        }
    }

    private func showToast(_ text: String, undo: Bool = false) {
        toastTimer?.cancel()
        toastGeneration += 1
        let generation = toastGeneration
        toastUndoButton.isHidden = !undo
        toastTrailing.constant = undo ? -(15 + toastUndoButton.intrinsicContentSize.width + 10) : -15
        toastLabel.stringValue = text
        toastPill.alphaValue = 0
        toastPill.isHidden = false
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            toastPill.animator().alphaValue = 1
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.22
                self.toastPill.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                // A newer message may have appeared while this one faded out.
                guard let self, self.toastGeneration == generation else { return }
                self.toastPill.isHidden = true
            })
        }
        toastTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (undo ? 8 : 2.5), execute: work)
    }

    // MARK: - Search Results Popover

    private func showResultsMessage(_ text: String) {
        resultsStack.arrangedSubviews.forEach {
            resultsStack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        let label = makeWrappingLabel(text, size: 11.5, color: .panelSecondary)
        let wrap = NSView()
        wrap.translatesAutoresizingMaskIntoConstraints = false
        wrap.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: 10),
            label.trailingAnchor.constraint(equalTo: wrap.trailingAnchor, constant: -10),
            label.topAnchor.constraint(equalTo: wrap.topAnchor, constant: 10),
            label.bottomAnchor.constraint(equalTo: wrap.bottomAnchor, constant: -10),
        ])
        resultsStack.addArrangedSubview(wrap)
        wrap.widthAnchor.constraint(equalTo: resultsStack.widthAnchor, constant: -12).isActive = true

        let attr = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 11.5)])
        let h = ceil(attr.boundingRect(with: NSSize(width: 274, height: 200), options: [.usesLineFragmentOrigin]).height)
        resultsHeightConstraint.constant = max(44, h + 32)
        resultsCard.isHidden = false
    }

    /// `appleQuery` is the text Apple Maps was asked for. Apple may answer with a wider area, such as the city for a missing school.
    private func showSearchResults(_ items: [SearchResultItem], error: String? = nil, source: MapSearchEngine? = nil, appleQuery: String? = nil) {
        if let error {
            showResultsMessage(error)
            return
        }
        if let appleQuery {
            let found = items.contains { LocationUILogic.resultMatches(name: $0.name, detail: $0.detail, query: appleQuery) }
            presentResults(items.prefix(5).map(SearchRow.place) + [.openStreetMap(appleQuery)],
                           note: found ? "地点搜索由 Apple 地图提供" : items.isEmpty ? "Apple 地图没有找到这个地点" : "Apple 地图没有同名地点，以上是相近结果")
            return
        }
        guard !items.isEmpty else {
            showResultsMessage("没有找到地点。试试更完整的城市、地址，或直接粘贴高德分享链接。")
            return
        }
        presentResults(items.map(SearchRow.place), note: "地点搜索由 \((source ?? currentSearchEngine).displayName) 提供")
    }

    private func presentResults(_ rows: [SearchRow], note: String) {
        resultsStack.arrangedSubviews.forEach {
            resultsStack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }

        var totalHeight: CGFloat = 12
        for entry in rows {
            let item: (name: String, detail: String)
            switch entry {
            case .place(let place): item = (place.name, place.detail)
            case .saved(let place):
                let title = PlaceTitle(place.name)
                item = (title.main, "位置记录 · " + (title.detail ?? place.shortPair))
            case .suggestion(let completion): item = (completion.title, completion.subtitle)
            case .openStreetMap(let query): item = ("搜索「\(query)」", "改用 OpenStreetMap 查找")
            }
            let row = InteractiveRowButton(cornerRadius: 10, highlightAccent: true)
            row.setAccessibilityLabel(item.name)
            row.onClick = { [weak self] in self?.pickSearchRow(entry) }
            let nameLabel = makeLabel(item.name, size: 12.5, weight: .medium, color: .labelColor)
            nameLabel.lineBreakMode = .byTruncatingTail
            row.addSubview(nameLabel)

            if item.detail.isEmpty {
                NSLayoutConstraint.activate([
                    row.heightAnchor.constraint(equalToConstant: 36),
                    nameLabel.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 10),
                    nameLabel.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -10),
                    nameLabel.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                ])
                totalHeight += 38
            } else {
                let detailLabel = makeLabel(item.detail, size: 10.5, weight: .regular, color: .panelSecondary)
                detailLabel.lineBreakMode = .byTruncatingTail
                row.addSubview(detailLabel)
                NSLayoutConstraint.activate([
                    row.heightAnchor.constraint(equalToConstant: 48),
                    nameLabel.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 10),
                    nameLabel.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -10),
                    nameLabel.topAnchor.constraint(equalTo: row.topAnchor, constant: 7),
                    detailLabel.leadingAnchor.constraint(equalTo: nameLabel.leadingAnchor),
                    detailLabel.trailingAnchor.constraint(equalTo: nameLabel.trailingAnchor),
                    detailLabel.topAnchor.constraint(equalTo: nameLabel.bottomAnchor, constant: 2),
                ])
                totalHeight += 50
            }
            resultsStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: resultsStack.widthAnchor, constant: -12).isActive = true
        }

        let credit = makeLabel(note, size: 9.5, weight: .regular, color: .panelTertiary)
        let creditWrap = NSView()
        creditWrap.translatesAutoresizingMaskIntoConstraints = false
        creditWrap.addSubview(credit)
        NSLayoutConstraint.activate([
            credit.leadingAnchor.constraint(equalTo: creditWrap.leadingAnchor, constant: 10),
            credit.trailingAnchor.constraint(equalTo: creditWrap.trailingAnchor, constant: -10),
            credit.topAnchor.constraint(equalTo: creditWrap.topAnchor, constant: 6),
            credit.bottomAnchor.constraint(equalTo: creditWrap.bottomAnchor, constant: -4),
        ])
        resultsStack.addArrangedSubview(creditWrap)
        creditWrap.widthAnchor.constraint(equalTo: resultsStack.widthAnchor, constant: -12).isActive = true
        totalHeight += 24

        resultsHeightConstraint.constant = min(totalHeight, 360)
        resultsCard.isHidden = false
    }

    private func pickSearchRow(_ row: SearchRow) {
        guard !busy else { return }
        switch row {
        case .place(let item):
            pickSearchResult(item)
        case .saved(let place):
            pickSearchResult(SearchResultItem(name: place.name, detail: "", lat: place.lat, lon: place.lon))
        case .suggestion(let completion):
            cancelSearch()
            searchField.stringValue = completion.title
            showResultsMessage("正在查找「\(completion.title)」…")
            startAppleSearch(MKLocalSearch.Request(completion: completion), fallbackName: completion.title) { [weak self] items in
                if items.count == 1 { self?.pickSearchResult(items[0]) } else { self?.showSearchResults(items, appleQuery: completion.title) }
            }
        case .openStreetMap(let query):
            cancelSearch()
            searchField.stringValue = query
            showResultsMessage("正在 OpenStreetMap 中搜索「\(query)」…")
            performNominatimSearch(query)
        }
    }

    private func pickSearchResult(_ item: SearchResultItem) {
        cancelSearch()
        hideResults()
        applySelectionToUI(LocationPoint(lat: item.lat, lon: item.lon, name: item.name), moveMap: true, fly: true, persist: true)
        searchField.stringValue = PlaceTitle(item.name).main
        updateSearchAccessoryVisibility()
        window.makeFirstResponder(nil)
    }

    // MARK: - Suggestions while typing

    /// Saved places match on this Mac. Apple's suggestions are only asked for when Apple Maps is the chosen
    /// search service; Nominatim's usage policy forbids autocomplete.
    private func updateSuggestions() {
        stopSuggestions()
        // While an input method is composing, the field holds unfinished letters rather than a place name.
        guard !busy, (searchField.currentEditor() as? NSTextView)?.hasMarkedText() != true,
              case .placeName(let query) = LocationUILogic.classifySearchQuery(searchField.stringValue) else { return }
        suggestionQuery = query
        presentSuggestions([])
        guard currentSearchEngine == .appleMaps else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.suggestionQuery == query else { return }
            // Setting the same text again brings no new answer.
            if self.answeredSuggestionQuery == query {
                self.showSuggestionAnswer()
            } else {
                // A cancelled or failed lookup of the same text is only repeated after a different one.
                if self.suggestionCompleter.queryFragment == query { self.suggestionCompleter.queryFragment = "" }
                self.suggestionCompleter.queryFragment = query
            }
        }
        suggestionTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    private func stopSuggestions() {
        suggestionTimer?.cancel()
        suggestionTimer = nil
        suggestionQuery = nil
        suggestionCompleter.cancel()
    }

    private func presentSuggestions(_ completions: [MKLocalSearchCompletion]) {
        guard let query = suggestionQuery else { return }
        let rows = LocationUILogic.matchingPlaces(savedPlaces, query: query).prefix(3).map(SearchRow.saved)
            + completions.prefix(6).map(SearchRow.suggestion)
        guard !rows.isEmpty else {
            resultsCard.isHidden = true
            return
        }
        presentResults(rows, note: completions.isEmpty ? "来自本机位置记录，按回车搜索更多" : "联想由 Apple 地图提供，按回车搜索更多")
    }

    func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        guard completer.queryFragment == suggestionQuery else { return }
        answeredSuggestionQuery = suggestionQuery
        showSuggestionAnswer()
    }

    private func showSuggestionAnswer() {
        let results = suggestionCompleter.results
        if results.isEmpty { offerOpenStreetMap() } else { presentSuggestions(results) }
    }

    func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
        // Suggestions are optional: local matches stay, and Return still searches and reports errors.
        guard completer.queryFragment == suggestionQuery, (error as? MKError)?.code == .placemarkNotFound else { return }
        offerOpenStreetMap()
    }

    private func offerOpenStreetMap() {
        guard let query = suggestionQuery else { return }
        presentResults(LocationUILogic.matchingPlaces(savedPlaces, query: query).prefix(3).map(SearchRow.saved) + [.openStreetMap(query)],
                       note: "Apple 地图没有联想结果")
    }

    private func hideResults() {
        stopSuggestions()
        resultsCard.isHidden = true
    }

    private func cancelSearch() {
        stopSuggestions()
        activeLocalSearch?.cancel()
        activeLocalSearch = nil
        activeSearchTask?.cancel()
        activeSearchTask = nil
        activeLinkTask?.cancel()
        activeLinkTask = nil
        searchID += 1
    }

    private func updateSearchAccessoryVisibility() {
        let hasText = !searchField.stringValue.isEmpty
        clearSearchButton.isHidden = !hasText
        searchKeyBadge.isHidden = hasText
    }

    // MARK: - NSTextFieldDelegate

    func controlTextDidBeginEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField else { return }
        if field === searchField { searchWell.isFocused = true }
        if field === latField || field === lonField { coordWell.isFocused = true }
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField else { return }
        if field === searchField { searchWell.isFocused = false }
        if field === latField || field === lonField {
            coordWell.isFocused = false
            if !revertingCoordinates, let p = validateCoordinateInputs() {
                let coordsChanged = p.formattedLat != selected.formattedLat || p.formattedLon != selected.formattedLon
                if coordsChanged {
                    applySelectionToUI(p, moveMap: true, fly: true, persist: true)
                }
            }
        }
        resetWindowCursor()
    }

    func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSTextField else { return }
        if field === searchField {
            updateSearchAccessoryVisibility()
            cancelSearch()
            hideResults()
            updateSuggestions()
        } else if field === latField || field === lonField {
            _ = validateCoordinateInputs()
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if control === searchField {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                submitSearch()
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                cancelSearch()
                hideResults()
                window.makeFirstResponder(nil)
                return true
            }
        } else if control === latField || control === lonField {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                if let p = validateCoordinateInputs() {
                    let coordsChanged = p.formattedLat != selected.formattedLat || p.formattedLon != selected.formattedLon
                    if coordsChanged {
                        applySelectionToUI(p, moveMap: true, fly: true, persist: true)
                    }
                    window.makeFirstResponder(nil)
                }
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                revertingCoordinates = true
                latField.stringValue = selected.formattedLat
                lonField.stringValue = selected.formattedLon
                _ = validateCoordinateInputs()
                window.makeFirstResponder(nil)
                revertingCoordinates = false
                return true
            }
        }
        return false
    }

    // MARK: - User Actions

    @objc func focusSearch() {
        guard !busy else { return }
        window.makeFirstResponder(searchField)
    }

    @objc func clearSearchClicked() {
        guard !busy else { return }
        searchField.stringValue = ""
        updateSearchAccessoryVisibility()
        cancelSearch()
        hideResults()
        window.makeFirstResponder(searchField)
    }

    @objc func centerPin() {
        guard !busy else { return }
        centerMap(on: selected, spanMeters: nil, animated: true)
    }

    @objc func zoomIn() {
        guard !busy else { return }
        let cam = mapView.camera.copy() as! MKMapCamera
        cam.centerCoordinateDistance = max(50, cam.centerCoordinateDistance * 0.5)
        mapView.setCamera(cam, animated: true)
    }

    @objc func zoomOut() {
        guard !busy else { return }
        let cam = mapView.camera.copy() as! MKMapCamera
        cam.centerCoordinateDistance = min(30_000_000, cam.centerCoordinateDistance * 2.0)
        mapView.setCamera(cam, animated: true)
    }

    @objc func compassClicked() {
        guard !busy else { return }
        if abs(mapView.camera.heading) > 0.5 {
            let cam = mapView.camera.copy() as! MKMapCamera
            cam.heading = 0
            mapView.setCamera(cam, animated: true)
            showToast("已恢复正北方向")
        } else {
            centerMap(on: selected, spanMeters: defaultSpanMeters, animated: true)
            showToast("已恢复区级默认视野")
        }
    }

    @objc func toggleHeaderFavorite() {
        guard !busy else { return }
        let selected = self.selected // a late link or search result may change it while the name is typed
        let existing = savedPlaces.first(where: { $0.matchesCoordinate(selected) })
        let willFavorite = !(existing?.isFavorite ?? false)
        let isGenericName = (selected.name == "地图选点" || selected.name == "坐标选点")

        if willFavorite && isGenericName && existing == nil {
            let alert = NSAlert()
            alert.messageText = "收藏这个位置"
            alert.informativeText = "给 \(selected.shortPair) 起个名字，方便在常用收藏与地图图钉上识别："
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
            field.stringValue = selected.name
            field.placeholderString = "例如：公司、家、外滩"
            alert.accessoryView = field
            alert.addButton(withTitle: "收藏并打图钉")
            alert.addButton(withTitle: "取消")
            alert.window.initialFirstResponder = field
            alert.beginSheetModal(for: window) { [weak self] response in
                guard let self, response == .alertFirstButtonReturn else { return }
                let (next, item) = LocationUILogic.toggleFavorite(
                    in: self.savedPlaces,
                    for: selected,
                    customName: field.stringValue
                )
                self.savedPlaces = next
                self.persistSavedPlaces()
                if self.sameCoordinates(selected, self.selected) {
                    self.applySelectionToUI(item.point, moveMap: false, fly: false, persist: true, resetStatus: false)
                }
                self.renderSavedPlacesUI()
                self.showToast("已收藏「\(item.name)」并在地图标记")
            }
            return
        }

        let (next, item) = LocationUILogic.toggleFavorite(in: savedPlaces, for: selected)
        savedPlaces = next
        persistSavedPlaces()
        renderSavedPlacesUI()
        showToast(item.isFavorite ? "已收藏「\(item.name)」并在地图标记" : "已取消收藏")
    }

    @objc func rowToggleFavorite(_ sender: NSButton) {
        guard !busy, let id = sender.identifier?.rawValue else { return }
        toggleFavoriteForPlace(id: id)
    }

    @objc func rowShowMenu(_ sender: NSButton) {
        guard let place = savedPlaces.first(where: { $0.id == sender.identifier?.rawValue }) else { return }
        makePlaceContextMenu(for: place).popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }

    @objc func menuSelectPlace(_ sender: NSMenuItem) {
        guard !busy, let id = sender.representedObject as? String,
              let place = savedPlaces.first(where: { $0.id == id }) else { return }
        applySelectionToUI(place.point, moveMap: true, fly: true, persist: true)
    }

    @objc func menuTogglePin(_ sender: NSMenuItem) {
        guard !busy, let id = sender.representedObject as? String else { return }
        togglePinForPlace(id: id)
    }

    @objc func menuToggleFavorite(_ sender: NSMenuItem) {
        guard !busy, let id = sender.representedObject as? String else { return }
        toggleFavoriteForPlace(id: id)
    }

    @objc func menuRenamePlace(_ sender: NSMenuItem) {
        guard !busy, let id = sender.representedObject as? String else { return }
        promptRenamePlace(id: id)
    }

    @objc func menuDeletePlace(_ sender: NSMenuItem) {
        guard !busy, let id = sender.representedObject as? String else { return }
        guard let index = savedPlaces.firstIndex(where: { $0.id == id }) else { return }
        let place = savedPlaces[index]
        savedPlaces = LocationUILogic.removePlace(in: savedPlaces, id: id)
        persistSavedPlaces()
        renderSavedPlacesUI()
        // Also reachable with ⌘Z after the message is gone.
        let entry = DeletionUndo(place: place, index: index)
        deletionUndos.append(entry)
        window.undoManager?.registerUndo(withTarget: entry) { [weak self] in self?.undoDeletion($0) }
        showToast("已删除「\(place.name)」", undo: true)
    }

    private func undoDeletion(_ entry: DeletionUndo) {
        deletionUndos.removeAll { $0 === entry }
        let restored = LocationUILogic.restorePlace(entry.place, at: entry.index, in: savedPlaces)
        guard restored != savedPlaces else { return showToast("这个位置已经重新保存过") }
        savedPlaces = restored
        persistSavedPlaces()
        renderSavedPlacesUI()
        showToast("已恢复「\(entry.place.name)」")
    }

    @objc func toastUndoClicked() {
        guard let entry = deletionUndos.last else { return }
        window.undoManager?.removeAllActions(withTarget: entry)
        undoDeletion(entry)
    }

    private func togglePinForPlace(id: String) {
        savedPlaces = LocationUILogic.togglePin(in: savedPlaces, id: id)
        persistSavedPlaces()
        renderSavedPlacesUI()
        if let place = savedPlaces.first(where: { $0.id == id }) {
            showToast(place.showPin ? "已在地图上打上图钉" : "已隐藏地图图钉")
        }
    }

    private func toggleFavoriteForPlace(id: String) {
        savedPlaces = LocationUILogic.toggleFavorite(in: savedPlaces, id: id)
        persistSavedPlaces()
        renderSavedPlacesUI()
        if let place = savedPlaces.first(where: { $0.id == id }) {
            showToast(place.isFavorite ? "已收藏" : "已取消收藏")
        }
    }

    private func promptRenamePlace(id: String) {
        guard let place = savedPlaces.first(where: { $0.id == id }) else { return }
        let alert = NSAlert()
        alert.messageText = "重命名位置"
        alert.informativeText = "为 \(place.shortPair) 设置便于识别的名称："
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = place.name
        field.placeholderString = "例如：公司、外滩、东京测试点"
        alert.accessoryView = field
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消")
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            let (updatedList, updatedItem) = LocationUILogic.renamePlace(in: self.savedPlaces, id: id, newName: field.stringValue)
            guard let updatedItem else {
                self.showToast("名称不能为空")
                return
            }
            self.savedPlaces = updatedList
            self.persistSavedPlaces()
            if updatedItem.matchesCoordinate(self.selected) {
                self.applySelectionToUI(updatedItem.point, moveMap: false, fly: false, persist: true, resetStatus: false)
            }
            self.renderSavedPlacesUI()
            self.showToast("已重命名为「\(updatedItem.name)」")
        }
    }

    @objc func copyCoordinates() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(selected.formattedPair, forType: .string)
        showToast("坐标已复制")
    }

    @objc func applyClicked() {
        guard !busy, window.attachedSheet == nil else { return }
        window.makeFirstResponder(nil)
        guard let point = validateCoordinateInputs() else { return }
        // A late search or link result must not replace the place that is being confirmed.
        cancelSearch()
        let coordsChanged = point.formattedLat != selected.formattedLat || point.formattedLon != selected.formattedLon
        applySelectionToUI(point, moveMap: coordsChanged, fly: true, persist: true, resetStatus: false)
        authorize("apply", point: point)
    }

    @objc func restoreClicked() {
        guard !busy, window.attachedSheet == nil else { return }
        authorize("restore", point: selected)
    }

    @objc func restartClicked() {
        guard !busy, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "立即重启这台 Mac？"
        alert.informativeText = "定位和国家码通常会自动生效。只有系统地区，以及没能自动刷新的项目，才需要重启。系统将以常规方式关闭各应用并重启，请先保存未保存的工作。\n\n首次使用「一键重启」时，macOS 可能会请求允许本应用控制登录窗口以发起重启。"
        alert.addButton(withTitle: "立即重启")
        alert.addButton(withTitle: "取消")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            self.setBusy(true)
            self.setStatus(StatusMessage(title: "正在请求系统重启…", detail: "如弹出系统授权提示，请点击允许。", tone: .busy))
            DispatchQueue.global(qos: .userInitiated).async {
                let status = SystemRestart.requestGracefulRestart()
                DispatchQueue.main.async {
                    self.setBusy(false)
                    switch LocationUILogic.restartOutcome(for: status) {
                    case .initiated:
                        self.setStatus(StatusMessage(title: "已发起系统重启", detail: "请在其他应用中保存未保存的工作以完成重启。", tone: .success))
                    case .cancelled:
                        self.setStatus(StatusMessage(title: "已取消重启", detail: "可稍后点击「重启 Mac」或通过左上角  →「重新启动…」重启。", tone: .neutral))
                    case .failure(let message):
                        self.setStatus(StatusMessage(title: "无法自动重启", detail: message, tone: .error))
                    }
                }
            }
        }
    }

    private func pendingRestart() -> Set<PendingRestart> {
        PendingRestart.load(defaults.dictionary(forKey: "pendingRestart"), bootTime: SystemActions.bootTime())
    }

    private func rememberPendingRestart(_ item: PendingRestart) {
        defaults.set(PendingRestart.stored(pendingRestart().union([item]), date: Date()), forKey: "pendingRestart")
    }

    private func setRestartRecommended(_ requested: Bool) {
        let value = requested || !pendingRestart().isEmpty
        restartRecommended = value
        // Once something was written, restarting is the next step, so it takes over the accent.
        restartButton.isHidden = !value
        applyButton.pillStyle = value ? .secondary : .primaryAccent
    }

    @objc func clearHistoryClicked() {
        guard !busy else { return }
        confirmClearHistory()
    }

    // MARK: - About & updates

    enum UpdateState {
        case idle
        case checking
        case message(String)
        case upToDate
        case available(AppRelease)
        case downloading(AppRelease, Double)
        case installing
        case failed(String, AppRelease?)
    }

    @objc func about() {
        if activeAboutSheet != nil || activeDiagnosticsSheet != nil { return }

        let sheetWidth: CGFloat = 320
        let contentWidth = sheetWidth - 48
        let sheet = ClosableSheetWindow(
            contentRect: NSRect(x: 0, y: 0, width: sheetWidth, height: 320),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        sheet.isReleasedWhenClosed = false
        sheet.titleVisibility = .hidden
        sheet.titlebarAppearsTransparent = true
        sheet.onCancel = { [weak self] in self?.closeAboutSheet() }

        let root = NSVisualEffectView()
        root.translatesAutoresizingMaskIntoConstraints = false
        root.material = .windowBackground
        root.blendingMode = .behindWindow
        root.state = .active

        let iconView = NSImageView()
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.image = NSApp.applicationIconImage
        iconView.imageScaling = .scaleProportionallyUpOrDown

        let titleLabel = makeLabel("MacGPS", size: 19, weight: .bold, color: .labelColor)
        let versionLabel = makeLabel("版本 \(appVersionString)", size: 12, weight: .medium, color: .panelSecondary)

        // Fixed height for two lines, so the sheet does not jump between states.
        let status = makeWrappingLabel("", size: 12, color: .panelSecondary)
        status.alignment = .center
        status.maximumNumberOfLines = 3
        updateStatusLabel = status
        let update = GlassPillButton(
            title: "检查更新", style: .primaryAccent, height: 34, fontSize: 13, target: self, action: #selector(updateButtonClicked)
        )
        updateButton = update

        let releasesButton = GlassPillButton(
            title: "查看发布", style: .secondary, height: 30, fontSize: 12, target: self, action: #selector(openReleasesClicked)
        )
        releasesButton.toolTip = ReleaseFeed.pageURL.absoluteString
        let closeButton = GlassPillButton(
            title: "关闭", style: .secondary, height: 30, fontSize: 12, target: self, action: #selector(closeAboutSheet)
        )
        let buttonRow = NSStackView(views: [releasesButton, closeButton])
        buttonRow.translatesAutoresizingMaskIntoConstraints = false
        buttonRow.distribution = .fillEqually
        buttonRow.spacing = 8

        let creditLabel = makeWrappingLabel(
            "MIT 开源协议，基于 chuupiAye/macgps\n与 FOJGF/macos-simulated-location", size: 11, color: .panelSecondary
        )
        creditLabel.alignment = .center

        let stack = NSStackView(views: [iconView, titleLabel, versionLabel, status, update, buttonRow, creditLabel])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 22, left: 24, bottom: 18, right: 24)
        stack.setCustomSpacing(2, after: titleLabel)
        stack.setCustomSpacing(12, after: versionLabel)
        stack.setCustomSpacing(14, after: buttonRow)

        root.addSubview(stack)
        sheet.contentView = root
        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: sheetWidth),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stack.topAnchor.constraint(equalTo: root.topAnchor),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 56),
            iconView.heightAnchor.constraint(equalToConstant: 56),
            status.widthAnchor.constraint(equalToConstant: contentWidth),
            status.heightAnchor.constraint(equalToConstant: 48),
            update.widthAnchor.constraint(equalToConstant: contentWidth),
            buttonRow.widthAnchor.constraint(equalToConstant: contentWidth),
            creditLabel.widthAnchor.constraint(equalToConstant: contentWidth),
        ])
        sheet.setContentSize(NSSize(width: sheetWidth, height: ceil(root.fittingSize.height)))
        sheet.preventsApplicationTerminationWhenModal = false
        activeAboutSheet = sheet
        if case .available = updateState { renderUpdateState() } else { checkForUpdates(automatic: false) }
        window.beginSheet(sheet) { [weak self] _ in
            self?.activeAboutSheet = nil
        }
    }

    private func renderUpdateState() {
        if case .available(let release) = updateState {
            defaults.set(release.version, forKey: "availableUpdate")
            updateDot.isHidden = false
        }
        if case .upToDate = updateState {
            defaults.removeObject(forKey: "availableUpdate")
            updateDot.isHidden = true
        }
        guard let status = updateStatusLabel, let button = updateButton else { return }
        let text: String
        var color = NSColor.panelSecondary
        var title = "检查更新"
        var enabled = true
        switch updateState {
        case .idle:
            text = ""
        case .checking:
            text = "正在检查更新…"
            enabled = false
        case .message(let message):
            text = message
        case .upToDate:
            text = "✓ 已是最新版本"
            color = .panelGood
        case .available(let release):
            let sample = AppUpdater.isSimulated ? "（预览演示）" : ""
            text = release.package == nil
                ? "发现新版本 \(release.version)\(sample)\n此版本无法自动校验，请手动下载"
                : "发现新版本 \(release.version)\(sample)\n更新后 App 会自动重新打开"
            color = .labelColor
            title = release.package == nil ? "前往下载" : "一键更新"
        case .downloading(_, let fraction):
            text = "正在下载… \(Int(fraction * 100))%"
            title = "取消"
        case .installing:
            text = "正在校验并安装…"
            enabled = false
        case .failed(let message, let release):
            text = message
            color = .panelBad
            title = release == nil ? "重新检查" : "重试"
        }
        status.stringValue = text
        status.textColor = color
        button.title = title
        button.isEnabled = enabled
    }

    /// Automatic checks run at most once a day and stay silent unless there is something new.
    private func checkForUpdates(automatic: Bool) {
        if automatic {
            let last = defaults.object(forKey: "lastUpdateCheck") as? Date ?? .distantPast
            // Between two checks the dot of an update found earlier stays, unless it has been installed.
            if let found = defaults.string(forKey: "availableUpdate").flatMap(AppVersion.init), let current = AppVersion(appVersionString), found > current {
                updateDot.isHidden = false
            }
            guard abs(last.timeIntervalSinceNow) > 86_400 else { return }
        }
        switch updateState {
        case .checking, .downloading, .installing:
            renderUpdateState()
            return
        default: break
        }
        updateState = .checking
        renderUpdateState()
        AppUpdater.fetchReleases(session: searchSession, userAgent: appAgent) { [weak self] data, status in
            let outcome = ReleaseFeed.evaluate(data: data, status: status, current: appVersionString)
            DispatchQueue.main.async {
                guard let self else { return }
                switch outcome {
                case .noRelease: self.updateState = .message("GitHub 上还没有发布版本")
                case .upToDate: self.updateState = .upToDate
                case .available(let release): self.updateState = .available(release)
                case .failed(let message): self.updateState = .failed(message, nil)
                }
                if case .failed = outcome {} else { self.defaults.set(Date(), forKey: "lastUpdateCheck") }
                self.renderUpdateState()
                if automatic, self.activeAboutSheet == nil, case .available(let release) = outcome {
                    self.showToast("发现新版本 \(release.version)，点右上角 ⓘ 更新")
                }
            }
        }
    }

    @objc private func updateButtonClicked() {
        switch updateState {
        case .available(let release), .failed(_, let release?):
            startUpdate(to: release)
        case .downloading(let release, _):
            cancelUpdateDownload?()
            cancelUpdateDownload = nil
            updateState = .available(release)
            renderUpdateState()
        case .checking, .installing:
            return
        default:
            checkForUpdates(automatic: false)
        }
    }

    private func startUpdate(to release: AppRelease) {
        guard !busy else {
            updateState = .failed("请等当前操作完成后再更新。", release)
            renderUpdateState()
            return
        }
        guard let package = release.package else {
            NSWorkspace.shared.open(release.pageURL)
            return
        }
        if let reason = AppUpdater.blockedReason() {
            updateState = .failed(reason, release)
            renderUpdateState()
            return
        }
        updateGeneration += 1
        let generation = updateGeneration
        updateState = .downloading(release, 0)
        renderUpdateState()
        cancelUpdateDownload = AppUpdater.download(package, session: searchSession, progress: { [weak self] fraction in
            DispatchQueue.main.async {
                guard let self, generation == self.updateGeneration, case .downloading = self.updateState else { return }
                self.updateState = .downloading(release, fraction)
                self.renderUpdateState()
            }
        }, completion: { [weak self] result in
            DispatchQueue.main.async {
                guard let self, generation == self.updateGeneration, case .downloading = self.updateState else {
                    if case .success(let file) = result, !AppUpdater.isSimulated { try? FileManager.default.removeItem(at: file) }
                    return
                }
                self.cancelUpdateDownload = nil
                switch result {
                case .failure(let error):
                    self.updateState = .failed("下载失败：\(error.localizedDescription)", release)
                    self.renderUpdateState()
                case .success(let file):
                    self.installUpdate(release, package: package, zip: file)
                }
            }
        })
    }

    private func installUpdate(_ release: AppRelease, package: AppRelease.Package, zip: URL) {
        // Busy also blocks quitting and applying a location while the bundle is being replaced.
        setBusy(true)
        updateState = .installing
        renderUpdateState()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try AppUpdater.install(zip: zip, package: package, version: release.version) }
            if !AppUpdater.isSimulated { try? FileManager.default.removeItem(at: zip) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.setBusy(false)
                switch result {
                case .failure(let error):
                    self.updateState = .failed(error.localizedDescription, release)
                    self.renderUpdateState()
                case .success where AppUpdater.isSimulated:
                    self.updateState = .message("预览演示完成，没有下载或替换任何文件")
                    self.renderUpdateState()
                case .success:
                    do {
                        try AppUpdater.reopenAfterQuit()
                        // closeAboutSheet refuses to close while installing, and an open sheet would block quitting.
                        self.updateState = .message("更新已安装，请退出后重新打开 App")
                        self.closeAboutSheet()
                        NSApp.terminate(nil)
                    } catch {
                        self.updateState = .message("更新已安装，请退出后重新打开 App")
                        self.renderUpdateState()
                    }
                }
            }
        }
    }

    @objc private func openReleasesClicked() {
        NSWorkspace.shared.open(ReleaseFeed.pageURL)
    }

    @objc private func closeAboutSheet() {
        guard let sheet = activeAboutSheet else { return }
        if case .installing = updateState { return }
        if case .downloading = updateState { updateButtonClicked() }
        window.endSheet(sheet)
        activeAboutSheet = nil
    }

    private func resetWindowCursor() {
        if let contentView = window?.contentView {
            window.invalidateCursorRects(for: contentView)
        }
        NSCursor.arrow.set()
    }

    private func checkOSUpgradeNotice() {
        guard let lastOp = defaults.dictionary(forKey: "lastOperation"),
              (lastOp["action"] as? String) == "applied",
              let recordedOS = lastOp["osVersion"] as? String,
              !recordedOS.isEmpty else { return }
        let currentOS = ProcessInfo.processInfo.operatingSystemVersionString
        guard recordedOS != currentOS else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let snap = RegionDiagnosticsReader.readLocalSnapshot(pepGcc: nil)
            guard snap.countrydLocked else { return }
            DispatchQueue.main.async {
                guard let self else { return }
                self.setStatus(StatusMessage(
                    title: "检测到 macOS 已更新 · 建议先恢复",
                    detail: "系统版本已从 \(recordedOS) 更新为 \(currentOS)，而国家码缓存仍处于锁定状态；建议先点「恢复定位」并重启 Mac，让新系统重新生成这个文件，再重新应用。",
                    tone: .neutral
                ))
            }
        }
    }

    // MARK: - Post-restart check

    /// Country state is readable without permission and checked on every launch after the restart.
    /// Reading the location needs the user's consent, so it is offered once per applied location.
    private func checkAppliedLocationAfterRestart() {
        guard !SystemActions.isPreview,
              let operation = PostRestartCheck.appliedBeforeRestart(
                lastOperation: defaults.dictionary(forKey: "lastOperation"), bootTime: SystemActions.bootTime()
              ) else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let snap = RegionDiagnosticsReader.readLocalSnapshot(pepGcc: nil)
            let problem = operation.countryFailure ?? PostRestartCheck.countryProblem(
                expected: operation.countryCode,
                present: snap.countrydPresent,
                locked: snap.countrydLocked,
                combined: snap.countrydCombined,
                wifi: snap.countrydWiFi,
                mapsUseChina: snap.geoServicesCountryCode == "CN" || snap.tileGroupStatus == .chinaAutoNavi
            )
            DispatchQueue.main.async {
                guard let self, !self.busy else { return }
                if let problem {
                    self.setStatus(StatusMessage(title: "重启后核对：国家码需要处理", detail: problem + (self.defaults.dictionary(forKey: "lastOperation")?["countryForeignLock"] as? Bool == true ? "" : "可重新应用，或点「恢复定位」重试。"), tone: .error))
                }
                guard self.defaults.string(forKey: "postRestartCheckedOperation") != operation.stamp,
                      self.window.attachedSheet == nil else { return }
                self.offerLocationCheck(operation, countryProblem: problem)
            }
        }
    }

    private func offerLocationCheck(_ operation: PostRestartCheck.Operation, countryProblem: String?) {
        let alert = NSAlert()
        alert.messageText = "已重启，要核对定位是否生效吗？"
        let countryLine: String
        if let countryProblem { countryLine = "⚠ \(countryProblem)\n\n" }
        else if let code = operation.countryCode { countryLine = "✓ 系统国家码文件仍为 \(code) 并已锁定。\n\n" }
        else { countryLine = "" }
        alert.informativeText = countryLine + "核对时会读取一次系统当前返回的位置，只在本机与「\(operation.point.name)」比较，不保存、不发送、不显示坐标。macOS 可能会请求定位权限。\n\n如果模拟没有生效，App 会短暂读到你的真实位置。"
        alert.addButton(withTitle: "核对定位")
        alert.addButton(withTitle: "不用了").keyEquivalent = "\u{1b}"
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            guard response == .alertFirstButtonReturn else {
                self.defaults.set(operation.stamp, forKey: "postRestartCheckedOperation")
                return
            }
            self.runLocationCheck(operation, afterRestart: true, countryProblem: countryProblem)
        }
    }

    private func updateCheckButton() {
        checkButton.isHidden = SystemActions.isPreview || activeOperation() == nil
    }

    private func activeOperation() -> PostRestartCheck.Operation? {
        PostRestartCheck.activeOperation(lastOperation: defaults.dictionary(forKey: "lastOperation"), bootTime: SystemActions.bootTime())
    }

    @objc func checkLocationClicked() {
        guard !busy, !SystemActions.isPreview, let operation = activeOperation() else { return }
        guard !defaults.bool(forKey: "locationCheckExplained") else { return runLocationCheck(operation, afterRestart: false, countryProblem: nil) }
        let alert = NSAlert()
        alert.messageText = "核对定位是否生效？"
        alert.informativeText = "会读取一次系统当前返回的位置，只在本机与「\(operation.point.name)」比较，不保存、不发送、不显示坐标。macOS 可能会请求定位权限。\n\n如果模拟没有生效，App 会短暂读到你的真实位置。"
        alert.addButton(withTitle: "核对定位")
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            self.defaults.set(true, forKey: "locationCheckExplained")
            self.runLocationCheck(operation, afterRestart: false, countryProblem: nil)
        }
    }

    private func runLocationCheck(_ operation: PostRestartCheck.Operation, afterRestart: Bool, countryProblem: String?) {
        setBusy(true)
        setStatus(StatusMessage(title: "正在核对系统定位…", detail: "如出现定位权限请求，请选择是否允许。", tone: .busy))
        let probe = OneShotLocationProbe()
        locationProbe = probe
        probe.start(for: operation) { [weak self] location in
            guard let self else { return }
            self.locationProbe = nil
            self.setBusy(false)
            defer { self.updateCheckButton() }
            let countryNote = countryProblem.map { " \($0)" } ?? ""
            guard let coordinate = location?.coordinate else {
                self.setStatus(StatusMessage(
                    title: "未能核对定位",
                    detail: "没有取得系统位置（未授权、定位服务关闭或超时）。请打开苹果「地图」查看蓝点。\(countryNote)",
                    tone: countryProblem == nil ? .neutral : .error
                ))
                return
            }
            if afterRestart { self.defaults.set(operation.stamp, forKey: "postRestartCheckedOperation") }
            if PostRestartCheck.isNear(operation.point, lat: coordinate.latitude, lon: coordinate.longitude) {
                self.driftState = .matching
                self.locationConfirmed()
                self.setStatus(StatusMessage(
                    title: countryProblem == nil ? "核对通过 · 定位已生效" : "定位已生效 · 国家码需要处理",
                    detail: "系统返回的位置就在「\(operation.point.name)」附近。\(countryNote)",
                    tone: countryProblem == nil ? .success : .error
                ))
            } else {
                if !afterRestart { self.rememberPendingRestart(.location) }
                self.setRestartRecommended(!afterRestart)
                self.setStatus(StatusMessage(
                    title: "定位没有生效",
                    detail: "系统返回的位置与「\(operation.point.name)」不符，请不要当作已受保护。\(afterRestart ? "可重新应用一次。" : "请重启 Mac 后再核对。")\(countryNote)",
                    tone: .error
                ))
            }
        }
    }

    /// The system returns the applied place, so an earlier check that asked for a restart is settled.
    private func locationConfirmed() {
        var pending = pendingRestart()
        guard pending.remove(.location) != nil else { return }
        defaults.set(PendingRestart.stored(pending, date: Date()), forKey: "pendingRestart")
        setRestartRecommended(false)
    }

    // MARK: - Drift alert

    @objc func driftToggled() {
        guard driftSwitch.state == .on else {
            defaults.set(false, forKey: "driftAlert")
            updateDriftMonitor()
            return
        }
        let alert = NSAlert()
        alert.messageText = "开启偏离提醒？"
        alert.informativeText = "应用位置后，MacGPS 打开期间每 5 分钟读取一次系统位置，不在所选位置附近就提醒你。只在本机比较，不保存、不发送。macOS 可能会请求定位权限。\n\n如果模拟失效，App 会读到你的真实位置。恢复定位后会自动停止读取；关闭 MacGPS 后不会提醒。"
        alert.addButton(withTitle: "开启")
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            guard response == .alertFirstButtonReturn else {
                self.driftSwitch.state = .off
                return
            }
            self.defaults.set(true, forKey: "driftAlert")
            self.driftState = .matching
            self.updateDriftMonitor()
            if let reason = self.driftPause { self.showToast(reason) }
        }
    }

    /// Set only when the alert is switched on but cannot work.
    private var driftPause: String? {
        guard !SystemActions.isPreview, defaults.bool(forKey: "driftAlert") else { return nil }
        return PostRestartCheck.pausedReason(lastOperation: defaults.dictionary(forKey: "lastOperation"), bootTime: SystemActions.bootTime())
    }

    private func addingDriftNote(_ status: StatusMessage) -> StatusMessage {
        guard let driftPause else { return status }
        return StatusMessage(title: status.title, detail: status.detail.isEmpty ? driftPause : "\(status.detail)\n\(driftPause)", tone: status.tone)
    }

    /// Runs only while an applied location should be in effect, so a restored real location is never read.
    private func updateDriftMonitor() {
        let active = !SystemActions.isPreview && defaults.bool(forKey: "driftAlert") && activeOperation() != nil
        if !active {
            driftTimer?.invalidate()
            driftTimer = nil
            driftProbe?.cancel()
            driftProbe = nil
            driftState = .matching
            if let activity = driftActivity { ProcessInfo.processInfo.endActivity(activity) }
            driftActivity = nil
            return
        }
        guard driftTimer == nil else { return checkDrift() }
        // Without this, macOS may put off the checks for a long time while the window is covered.
        driftActivity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "偏离提醒")
        let timer = Timer(timeInterval: 300, repeats: true) { [weak self] _ in self?.checkDrift() }
        timer.tolerance = 30
        RunLoop.main.add(timer, forMode: .common)
        driftTimer = timer
        checkDrift()
    }

    private func checkDrift() {
        guard !busy, driftProbe == nil, locationProbe == nil, let operation = activeOperation() else { return }
        let probe = OneShotLocationProbe()
        driftProbe = probe
        probe.start(for: operation) { [weak self] location in
            guard let self, self.driftProbe === probe else { return }
            self.driftProbe = nil
            // The location may have been changed or restored while this was waiting.
            guard !self.busy, self.driftTimer != nil, self.activeOperation()?.stamp == operation.stamp else { return }
            let near = location.map { PostRestartCheck.isNear(operation.point, lat: $0.coordinate.latitude, lon: $0.coordinate.longitude) }
            let previous = self.driftState
            self.driftState = DriftState.next(after: previous, isNear: near)
            if near == true { self.locationConfirmed() }
            guard let notice = DriftState.notice(from: previous, to: self.driftState, place: operation.point.name) else { return }
            self.showResult(notice)
            if notice.tone == .error { NSApp.requestUserAttention(.criticalRequest) }
        }
    }

    // MARK: - v1.4 Beta: Overseas Sync, Pre-Flight Guard, GeoServices Cleanup & Environment Diagnostics

    private var effectiveSyncDecision: CoordinateCountryResolver.SyncTargetDecision {
        CoordinateCountryResolver.evaluateSyncTarget(
            preference: countryCodePreference,
            geocodedISO: resolvedGeocodedISO,
            lat: selected.lat,
            lon: selected.lon
        )
    }

    private var effectiveTargetCountryCode: String? {
        if case .sync(let cc) = effectiveSyncDecision { return cc }
        return nil
    }

    private func refreshCountrySyncUI() {
        guard let syncCountrySwitch, let countryPopup, let countryPickerContainer, let countryRowDetailLabel else { return }
        syncCountrySwitch.state = syncCountryCodeBeta ? .on : .off
        countryPickerContainer.isHidden = !syncCountryCodeBeta
        countryPopup.isEnabled = !busy && syncCountryCodeBeta

        let autoISO = CoordinateCountryResolver.resolve(
            preference: CountryCodePreset.autoCode,
            geocodedISO: resolvedGeocodedISO,
            lat: selected.lat,
            lon: selected.lon
        )
        if let firstItem = countryPopup.item(at: 0) {
            if let autoISO {
                let isGuess = CoordinateCountryResolver.isUnconfirmedGuess(
                    preference: CountryCodePreset.autoCode, geocodedISO: resolvedGeocodedISO, lat: selected.lat, lon: selected.lon
                )
                firstItem.title = autoISO == "CN" ? "自动：中国大陆" : "自动：\(Locale(identifier: "zh-Hans").localizedString(forRegionCode: autoISO) ?? autoISO)\(isGuess ? "（待确认）" : "")"
            } else {
                firstItem.title = "自动识别"
            }
        }
        if let idx = CountryCodePreset.presets.firstIndex(where: { $0.code == countryCodePreference }) {
            countryPopup.selectItem(at: idx)
        } else {
            countryPopup.selectItem(at: 0)
        }
        switch effectiveSyncDecision {
        case .sync(let target):
            countryRowDetailLabel.stringValue = "同时锁定系统国家码为 \(target)，清理地图缓存。"
            countryRowDetailLabel.textColor = .panelTertiary
        case .skipMainlandChina:
            countryRowDetailLabel.stringValue = "所选位置在中国大陆，只修改 GPS，不锁定国家码。"
            countryRowDetailLabel.textColor = .panelSecondary
        case .unknown:
            countryRowDetailLabel.stringValue = "应用时会自动识别所在国家，也可以手动指定。"
            countryRowDetailLabel.textColor = .panelSecondary
        }
    }

    private func refreshDiagnosticsButtonBadge() {
        guard diagnosticsButton != nil else { return }
        let hasAppliedBefore = (defaults.dictionary(forKey: "lastOperation")?["action"] as? String) == "applied"
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let proxyMode = SystemNetworkInspector.detectProxyMode()
            let snap = RegionDiagnosticsReader.readLocalSnapshot(pepGcc: nil, proxyMode: proxyMode)
            let issues = RegionDiagnosticsReader.localIssueCount(for: snap)
            DispatchQueue.main.async {
                guard let self else { return }
                if issues > 0 && (snap.countrydLocked || hasAppliedBefore || proxyMode == .systemProxyOnly) {
                    self.diagnosticsValueLabel.stringValue = "\(issues) 项待处理"
                    self.diagnosticsValueLabel.textColor = .panelWarn
                } else {
                    self.diagnosticsValueLabel.stringValue = ""
                }
            }
        }
    }

    private func scheduleCountryGeocode(for point: LocationPoint) {
        geocodeWorkItem?.cancel()
        countryGeocoder.cancelGeocode()
        geocodeGeneration += 1
        let gen = geocodeGeneration
        let targetPoint = point
        let work = DispatchWorkItem { [weak self] in
            guard let self, gen == self.geocodeGeneration else { return }
            let loc = CLLocation(latitude: targetPoint.lat, longitude: targetPoint.lon)
            self.countryGeocoder.reverseGeocodeLocation(loc) { [weak self] placemarks, _ in
                DispatchQueue.main.async {
                    guard let self, gen == self.geocodeGeneration else { return }
                    self.resolvedTimeZoneID = placemarks?.first?.timeZone?.identifier ?? self.resolvedTimeZoneID
                    if let iso = placemarks?.first?.isoCountryCode?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
                       iso.count == 2 {
                        self.resolvedGeocodedISO = iso
                        self.refreshCountrySyncUI()
                    }
                }
            }
        }
        geocodeWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    @objc private func syncCountryToggled() {
        guard !busy else { return }
        syncCountryCodeBeta = (syncCountrySwitch.state == .on)
        defaults.set(syncCountryCodeBeta, forKey: "syncCountryCodeBetaV2")
        defaults.set(syncCountryCodeBeta, forKey: "syncCountryCodeBeta")
        refreshCountrySyncUI()
        if syncCountryCodeBeta {
            if let cc = effectiveTargetCountryCode {
                showToast("已开启海外地区同步 · 将同步 \(cc)")
            } else {
                showToast("已开启海外地区同步 · 选海外位置时自动生效")
            }
        } else {
            showToast("已关闭海外地区同步（下次应用时将还原国家码缓存）")
        }
    }

    @objc private func countryPresetChanged() {
        guard !busy else { return }
        let code = (countryPopup.selectedItem?.representedObject as? String) ?? CountryCodePreset.autoCode
        countryCodePreference = CountryCodePreset.normalizedPreference(code)
        defaults.set(countryCodePreference, forKey: "countryCodePreference")
        refreshCountrySyncUI()
    }

    /// Asynchronously clears region-bearing GeoServices cache files after waiting for Maps.app to exit,
    /// and gently restarts user-level com.apple.geod so SQLite WAL state stays clean.
    private func clearGeoServicesCacheAsync(
        terminateMaps: Bool = false,
        completion: @escaping (GeoCacheCleanup) -> Void
    ) {
        guard !SystemActions.isPreview else {
            DispatchQueue.main.async { completion(GeoCacheCleanup()) }
            return
        }
        let runningMaps = terminateMaps ? NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Maps") : []
        var closedMaps = false
        for app in runningMaps {
            if app.terminate() { closedMaps = true }
        }
        let didRequestClose = closedMaps
        DispatchQueue.global(qos: .userInitiated).async {
            if didRequestClose {
                let deadline = Date().addingTimeInterval(2.0)
                while Date() < deadline && runningMaps.contains(where: { !$0.isTerminated }) {
                    Thread.sleep(forTimeInterval: 0.08)
                }
            }
            let fm = FileManager.default
            let cacheURL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent("Library/Caches/GeoServices", isDirectory: true)
            let regionTargets = [
                "DirectReadConfigStore.plist",
                "ActiveTileGroup.pbd",
                "Experiments.pbd",
                "ResourceManifest.pbd",
                "SearchAttribution.pbd",
                "SearchAttribution",
                "RegionalResources",
                "Resources",
                "networkDefaults.plist",
            ]
            var removed = 0
            var failed = 0
            for name in regionTargets {
                let targetURL = cacheURL.appendingPathComponent(name)
                guard fm.fileExists(atPath: targetURL.path) else { continue }
                do {
                    try fm.removeItem(at: targetURL)
                    removed += 1
                } catch {
                    failed += 1
                }
            }
            // Gently restart geod so in-memory country/manifest cache reloads without touching SQLite WAL mid-write.
            // It lives in the user domain, not gui. When it is not running there is nothing to refresh.
            func launchctl(_ arguments: [String]) -> Bool {
                let task = Process()
                task.executableURL = URL(fileURLWithPath: "/bin/launchctl")
                task.arguments = arguments
                task.standardOutput = FileHandle.nullDevice
                task.standardError = FileHandle.nullDevice
                guard (try? task.run()) != nil else { return false }
                task.waitUntilExit()
                return task.terminationStatus == 0
            }
            let service = "user/\(getuid())/com.apple.geod"
            let refreshed = launchctl(["kickstart", "-k", service]) || !launchctl(["print", service])
            let result = GeoCacheCleanup(removed: removed, failed: failed, closedMaps: didRequestClose, serviceRefreshed: refreshed)

            DispatchQueue.main.async {
                completion(result)
            }
        }
    }

    /// Runs lightweight parallel HTTPS probes for Apple GeoIP (pep/gcc), international Apple Maps tiles, Siri AI, PCC relay, and Fake-IP detection.
    private func runNetworkProbes(
        timeout: TimeInterval,
        trackForDiagnostics: Bool = false,
        completion: @escaping (NetworkProbeResults, String?) -> Void
    ) {
        let proxyMode = SystemNetworkInspector.detectProxyMode()
        let group = DispatchGroup()
        let lock = NSLock()
        var pepCode: String?
        var pepErr: String?
        var mapsOK = false
        var siriOK = false
        var pccCloudflareOK = false
        var pccFastlyOK = false
        var chatgptOK = false
        var fakeIP = false
        var finished = false
        var tasksUnderLock: [URLSessionDataTask] = []

        func makeReq(_ urlString: String, method: String) -> URLRequest {
            var req = URLRequest(url: URL(string: urlString)!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
            req.httpMethod = method
            req.setValue(appAgent, forHTTPHeaderField: "User-Agent")
            return req
        }

        // 0. Check DNS for Clash/Mihomo Fake-IP range (198.18.0.0/15) on serialized background queue
        group.enter()
        SystemNetworkInspector.detectFakeIPAsync { detected in
            lock.lock()
            fakeIP = detected
            lock.unlock()
            group.leave()
        }

        // 1. pep/gcc
        group.enter()
        let pepTask = searchSession.dataTask(with: makeReq("https://gspe1-ssl.ls.apple.com/pep/gcc", method: "GET")) { data, response, error in
            lock.lock()
            if let error {
                pepErr = error.localizedDescription
            } else if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                pepErr = "HTTP \(http.statusCode)"
            } else if let data {
                let raw = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                if raw.count == 2 && raw.unicodeScalars.allSatisfy({ $0.value >= 65 && $0.value <= 90 }) {
                    pepCode = raw
                } else {
                    pepErr = "返回异常：\(raw.prefix(24))"
                }
            }
            lock.unlock()
            group.leave()
        }

        // 2. International Apple Maps edge reachability (any HTTP response proves TLS + routing work)
        group.enter()
        let mapsTask = searchSession.dataTask(with: makeReq("https://gspe19-ssl.ls.apple.com/", method: "HEAD")) { _, response, error in
            lock.lock()
            mapsOK = (error == nil && response is HTTPURLResponse)
            lock.unlock()
            group.leave()
        }

        // 3. Siri backend reachability
        group.enter()
        let siriTask = searchSession.dataTask(with: makeReq("https://guzzoni.apple.com/", method: "HEAD")) { _, response, error in
            lock.lock()
            siriOK = (error == nil && response is HTTPURLResponse)
            lock.unlock()
            group.leave()
        }

        // 4. Apple Intelligence Private Cloud Compute (OHTTP relay) reachability
        group.enter()
        let pccCFTask = searchSession.dataTask(with: makeReq("https://apple-relay.cloudflare.com/", method: "HEAD")) { _, response, error in
            lock.lock()
            pccCloudflareOK = (error == nil && response is HTTPURLResponse)
            lock.unlock()
            group.leave()
        }

        group.enter()
        let pccFastlyTask = searchSession.dataTask(with: makeReq("https://apple-relay.fastly-edge.com/", method: "HEAD")) { _, response, error in
            lock.lock()
            pccFastlyOK = (error == nil && response is HTTPURLResponse)
            lock.unlock()
            group.leave()
        }

        // 5. Siri ChatGPT extension (OpenAI) reachability & region availability (401 = reachable in supported region; 403 = region blocked)
        group.enter()
        let chatgptTask = searchSession.dataTask(with: makeReq("https://api.openai.com/v1/models", method: "HEAD")) { _, response, error in
            lock.lock()
            if error == nil, let http = response as? HTTPURLResponse {
                chatgptOK = (http.statusCode != 403)
            }
            lock.unlock()
            group.leave()
        }

        let allTasks = [pepTask, mapsTask, siriTask, pccCFTask, pccFastlyTask, chatgptTask]
        lock.lock()
        tasksUnderLock = allTasks
        lock.unlock()

        if trackForDiagnostics {
            activeDiagTasks.forEach { $0.cancel() }
            activeDiagTasks = allTasks
        }
        allTasks.forEach { $0.resume() }

        let finishOnce: () -> Void = {
            lock.lock()
            if finished { lock.unlock(); return }
            finished = true
            let result = NetworkProbeResults(
                pepGcc: pepCode,
                mapsTileReachable: mapsOK,
                siriReachable: siriOK,
                pccRelayReachable: pccCloudflareOK || pccFastlyOK,
                chatgptReachable: chatgptOK,
                fakeIPDetected: fakeIP,
                proxyMode: proxyMode
            )
            let errCopy = pepErr
            lock.unlock()
            DispatchQueue.main.async {
                completion(result, errCopy)
            }
        }

        group.notify(queue: .global(qos: .userInitiated)) {
            finishOnce()
        }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout + 0.4) {
            lock.lock()
            let pending = tasksUnderLock
            lock.unlock()
            pending.forEach { $0.cancel() }
            finishOnce()
        }
    }

    @objc func openDiagnosticsClicked() {
        guard !busy else { return }
        // A second sheet would wait behind the first and could block quitting after an update.
        if activeDiagnosticsSheet != nil || activeAboutSheet != nil { return }

        let sheetWidth: CGFloat = 536
        let sheet = ClosableSheetWindow(
            contentRect: NSRect(x: 0, y: 0, width: sheetWidth, height: 520),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        sheet.isReleasedWhenClosed = false
        sheet.titleVisibility = .hidden
        sheet.titlebarAppearsTransparent = true
        sheet.onCancel = { [weak self] in self?.closeDiagnosticsSheet() }

        let root = NSVisualEffectView()
        root.translatesAutoresizingMaskIntoConstraints = false
        root.material = .windowBackground
        root.blendingMode = .behindWindow
        root.state = .active

        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 22, bottom: 18, right: 22)

        let titleRow = NSStackView()
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.spacing = 8
        let titleIcon = makeSymbolView("checkmark.shield.fill", size: 17, weight: .semibold, tint: .controlAccentColor)
        let titleLabel = makeLabel("环境诊断", size: 16, weight: .bold, color: .labelColor)
        titleRow.addArrangedSubview(titleIcon)
        titleRow.addArrangedSubview(titleLabel)

        let subtitleLabel = makeWrappingLabel(
            "检查苹果地图、Apple News 和 Siri 的地区与网络问题。不会上传你的位置。",
            size: 11,
            color: .panelSecondary
        )

        func makeDiagRow(title: String) -> (NSView, NSTextField, NSTextField) {
            let row = NSView()
            row.translatesAutoresizingMaskIntoConstraints = false
            let nameLbl = makeLabel(title, size: 13, weight: .medium, color: .labelColor)
            let badgeLbl = makeLabel("检测中…", size: 12, weight: .medium, color: .panelSecondary)
            badgeLbl.alignment = .right
            badgeLbl.setContentHuggingPriority(.required, for: .horizontal)
            let valLbl = makeWrappingLabel("—", size: 12, color: .panelSecondary)
            valLbl.isSelectable = false

            row.addSubview(nameLbl)
            row.addSubview(badgeLbl)
            row.addSubview(valLbl)
            NSLayoutConstraint.activate([
                nameLbl.leadingAnchor.constraint(equalTo: row.leadingAnchor),
                nameLbl.topAnchor.constraint(equalTo: row.topAnchor, constant: 8),
                badgeLbl.trailingAnchor.constraint(equalTo: row.trailingAnchor),
                badgeLbl.centerYAnchor.constraint(equalTo: nameLbl.centerYAnchor),
                badgeLbl.leadingAnchor.constraint(greaterThanOrEqualTo: nameLbl.trailingAnchor, constant: 8),

                valLbl.leadingAnchor.constraint(equalTo: row.leadingAnchor),
                valLbl.trailingAnchor.constraint(equalTo: row.trailingAnchor),
                valLbl.topAnchor.constraint(equalTo: nameLbl.bottomAnchor, constant: 2.5),
                valLbl.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -8),
            ])
            return (row, valLbl, badgeLbl)
        }

        let card = TranslucentWellView(cornerRadius: 14)
        let cardStack = NSStackView()
        cardStack.translatesAutoresizingMaskIntoConstraints = false
        cardStack.orientation = .vertical
        cardStack.alignment = .leading
        cardStack.spacing = 0

        let (localeRow, localeVal, localeBadge) = makeDiagRow(title: "系统地区")
        let (pepRow, pepVal, pepBadge) = makeDiagRow(title: "Apple 看到的网络出口")
        let (geoRow, geoVal, geoBadge) = makeDiagRow(title: "苹果地图")
        let (proxyRow, proxyVal, proxyBadge) = makeDiagRow(title: "代理与 Siri")
        let (countrydRow, countrydVal, countrydBadge) = makeDiagRow(title: "系统国家码")

        diagLocaleValue = localeVal
        diagLocaleBadge = localeBadge
        diagPepValue = pepVal
        diagPepBadge = pepBadge
        diagGeoValue = geoVal
        diagGeoBadge = geoBadge
        diagProxyValue = proxyVal
        diagProxyBadge = proxyBadge
        diagCountrydValue = countrydVal
        diagCountrydBadge = countrydBadge

        let d1 = HairlineView()
        let d2 = HairlineView()
        let d3 = HairlineView()
        let d4 = HairlineView()
        for v in [localeRow, d1, pepRow, d2, geoRow, d3, proxyRow, d4, countrydRow] {
            cardStack.addArrangedSubview(v)
            v.widthAnchor.constraint(equalTo: cardStack.widthAnchor).isActive = true
        }
        card.addSubview(cardStack)
        NSLayoutConstraint.activate([
            cardStack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            cardStack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
            cardStack.topAnchor.constraint(equalTo: card.topAnchor),
            cardStack.bottomAnchor.constraint(equalTo: card.bottomAnchor),
        ])

        let adviceWell = TranslucentWellView(cornerRadius: 14)
        let adviceLabel = makeWrappingLabel("正在分析环境状态…", size: 12, color: .panelSecondary)
        adviceLabel.isSelectable = false
        diagAdviceLabel = adviceLabel
        let adviceScroll = NSScrollView()
        adviceScroll.translatesAutoresizingMaskIntoConstraints = false
        adviceScroll.drawsBackground = false
        adviceScroll.hasVerticalScroller = true
        adviceScroll.autohidesScrollers = true
        adviceScroll.borderType = .noBorder
        let adviceDoc = FlippedView()
        adviceDoc.translatesAutoresizingMaskIntoConstraints = false
        adviceDoc.addSubview(adviceLabel)
        adviceScroll.documentView = adviceDoc
        adviceWell.addSubview(adviceScroll)
        NSLayoutConstraint.activate([
            adviceScroll.leadingAnchor.constraint(equalTo: adviceWell.leadingAnchor, constant: 12),
            adviceScroll.trailingAnchor.constraint(equalTo: adviceWell.trailingAnchor, constant: -12),
            adviceScroll.topAnchor.constraint(equalTo: adviceWell.topAnchor, constant: 8),
            adviceScroll.bottomAnchor.constraint(equalTo: adviceWell.bottomAnchor, constant: -8),
            adviceScroll.heightAnchor.constraint(equalToConstant: 88),
            adviceDoc.widthAnchor.constraint(equalTo: adviceScroll.contentView.widthAnchor),
            adviceLabel.leadingAnchor.constraint(equalTo: adviceDoc.leadingAnchor),
            adviceLabel.trailingAnchor.constraint(equalTo: adviceDoc.trailingAnchor),
            adviceLabel.topAnchor.constraint(equalTo: adviceDoc.topAnchor),
            adviceLabel.bottomAnchor.constraint(equalTo: adviceDoc.bottomAnchor),
        ])

        let findMyTip = makeWrappingLabel(
            "验证定位请看本机「地图」蓝点；iPhone「查找 (Find My)」显示「在你身边 (With You)」是蓝牙近场感应，不代表定位失效。",
            size: 10.5,
            color: .panelTertiary
        )

        let quickRow = NSStackView()
        quickRow.orientation = .horizontal
        quickRow.alignment = .centerY
        quickRow.distribution = .fillEqually
        quickRow.spacing = 8

        let localeBtn = GlassPillButton(
            title: "一键切美区",
            symbol: "globe",
            style: .secondary,
            height: 32,
            fontSize: 11,
            target: self,
            action: #selector(quickLocaleActionClicked)
        )
        diagLocaleActionButton = localeBtn
        let clearGeoBtn = GlassPillButton(
            title: "重置地图缓存",
            symbol: "arrow.triangle.2.circlepath",
            style: .secondary,
            height: 32,
            fontSize: 11,
            target: self,
            action: #selector(clearGeoCacheClicked)
        )
        let refreshPCCBtn = GlassPillButton(
            title: "刷新 PCC 服务",
            symbol: "network",
            style: .secondary,
            height: 32,
            fontSize: 11,
            target: self,
            action: #selector(refreshPCCDaemonsClicked)
        )
        refreshPCCBtn.toolTip = "免管理员权限重启本机用户级 Siri/PCC 中继守护进程（privatecloudcomputed / networkserviceproxy / swtransparencyd），不删除证明库"
        let copyRulesBtn = GlassPillButton(
            title: "复制代理规则",
            symbol: "doc.on.doc",
            style: .secondary,
            height: 32,
            fontSize: 11,
            target: self,
            action: #selector(copyProxyRulesClicked)
        )
        quickRow.addArrangedSubview(localeBtn)
        quickRow.addArrangedSubview(clearGeoBtn)
        quickRow.addArrangedSubview(refreshPCCBtn)
        quickRow.addArrangedSubview(copyRulesBtn)

        let footerRow = NSStackView()
        footerRow.orientation = .horizontal
        footerRow.alignment = .centerY
        footerRow.spacing = 8

        let refreshBtn = GlassPillButton(
            title: "刷新检测",
            symbol: "arrow.clockwise",
            style: .secondary,
            height: 32,
            fontSize: 11.5,
            target: self,
            action: #selector(refreshDiagnosticsClicked)
        )
        let copyReportBtn = GlassPillButton(
            title: "复制报告",
            symbol: "square.and.arrow.up",
            style: .secondary,
            height: 32,
            fontSize: 11.5,
            target: self,
            action: #selector(copyDiagnosticsReportClicked)
        )
        let copyAIPromptBtn = GlassPillButton(
            title: "复制 AI 排障提示词",
            symbol: "sparkles",
            style: .secondary,
            height: 32,
            fontSize: 11.5,
            target: self,
            action: #selector(copyAIPromptFromDiagnosticsClicked)
        )
        copyAIPromptBtn.toolTip = "生成包含本机诊断信息的完整排障提示词（不含个人坐标），直接粘贴给电脑上的 AI Agent 自动排查并修复"
        let closeBtn = GlassPillButton(
            title: "完成",
            style: .primaryAccent,
            height: 32,
            fontSize: 12.5,
            target: self,
            action: #selector(closeDiagnosticsSheet)
        )
        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        footerRow.addArrangedSubview(refreshBtn)
        footerRow.addArrangedSubview(copyReportBtn)
        footerRow.addArrangedSubview(copyAIPromptBtn)
        footerRow.addArrangedSubview(spacer)
        footerRow.addArrangedSubview(closeBtn)
        NSLayoutConstraint.activate([
            refreshBtn.widthAnchor.constraint(equalToConstant: 90),
            copyReportBtn.widthAnchor.constraint(equalToConstant: 92),
            copyAIPromptBtn.widthAnchor.constraint(equalToConstant: 156),
            closeBtn.widthAnchor.constraint(equalToConstant: 76),
        ])

        stack.addArrangedSubview(titleRow)
        stack.addArrangedSubview(subtitleLabel)
        stack.addArrangedSubview(card)
        stack.addArrangedSubview(adviceWell)
        stack.addArrangedSubview(findMyTip)
        stack.addArrangedSubview(quickRow)
        stack.addArrangedSubview(footerRow)
        stack.setCustomSpacing(4, after: titleRow)
        stack.setCustomSpacing(8, after: findMyTip)
        stack.setCustomSpacing(8, after: quickRow)

        root.addSubview(stack)
        sheet.contentView = root
        let contentWidth = sheetWidth - 44
        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: sheetWidth),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stack.topAnchor.constraint(equalTo: root.topAnchor),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            subtitleLabel.widthAnchor.constraint(equalToConstant: contentWidth),
            card.widthAnchor.constraint(equalToConstant: contentWidth),
            adviceWell.widthAnchor.constraint(equalToConstant: contentWidth),
            findMyTip.widthAnchor.constraint(equalToConstant: contentWidth),
            quickRow.widthAnchor.constraint(equalToConstant: contentWidth),
            footerRow.widthAnchor.constraint(equalToConstant: contentWidth),
        ])

        activeDiagnosticsSheet = sheet
        refreshDiagnostics()

        root.layoutSubtreeIfNeeded()
        let fitted = root.fittingSize
        let maxHeight = max(520, (window.screen?.visibleFrame.height ?? 800) - 96)
        sheet.setContentSize(NSSize(width: sheetWidth, height: min(max(500, ceil(fitted.height)), maxHeight)))
        window.beginSheet(sheet) { [weak self] _ in
            self?.activeDiagTasks.forEach { $0.cancel() }
            self?.activeDiagTasks.removeAll()
            self?.activeDiagnosticsSheet = nil
            self?.diagLocaleValue = nil
            self?.diagLocaleBadge = nil
            self?.diagPepValue = nil
            self?.diagPepBadge = nil
            self?.diagGeoValue = nil
            self?.diagGeoBadge = nil
            self?.diagProxyValue = nil
            self?.diagProxyBadge = nil
            self?.diagCountrydValue = nil
            self?.diagCountrydBadge = nil
            self?.diagAdviceLabel = nil
            self?.diagLocaleActionButton = nil
            self?.refreshDiagnosticsButtonBadge()
        }
    }

    @objc private func refreshDiagnosticsClicked() {
        refreshDiagnostics()
    }

    private func refreshDiagnostics() {
        diagRefreshToken += 1
        let token = diagRefreshToken
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let proxyMode = SystemNetworkInspector.detectProxyMode()
            let initialSnap = RegionDiagnosticsReader.readLocalSnapshot(
                pepGcc: nil,
                mapsTileReachable: nil,
                siriReachable: nil,
                pccRelayReachable: nil,
                fakeIPDetected: false,
                proxyMode: proxyMode
            )
            DispatchQueue.main.async {
                guard let self, token == self.diagRefreshToken, self.activeDiagnosticsSheet != nil else { return }
                self.lastDiagnosticsSnapshot = initialSnap
                self.renderDiagnostics(initialSnap, probesLoading: true, pepError: nil)
            }
        }

        runNetworkProbes(timeout: 7.0, trackForDiagnostics: true) { [weak self] probes, pepErr in
            guard let self, token == self.diagRefreshToken, self.activeDiagnosticsSheet != nil else { return }
            self.activeDiagTasks.removeAll()
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let updated = RegionDiagnosticsReader.readLocalSnapshot(
                    pepGcc: probes.pepGcc,
                    mapsTileReachable: probes.mapsTileReachable,
                    siriReachable: probes.siriReachable,
                    pccRelayReachable: probes.pccRelayReachable,
                    chatgptReachable: probes.chatgptReachable,
                    fakeIPDetected: probes.fakeIPDetected,
                    proxyMode: probes.proxyMode
                )
                DispatchQueue.main.async {
                    guard let self, token == self.diagRefreshToken, self.activeDiagnosticsSheet != nil else { return }
                    self.lastDiagnosticsSnapshot = updated
                    self.renderDiagnostics(updated, probesLoading: false, pepError: pepErr)
                }
            }
        }
    }

    private func renderDiagnostics(_ snap: RegionDiagnosticsSnapshot, probesLoading: Bool, pepError: String?) {
        // 1. System locale
        let regionDisplay = snap.systemRegionCode.isEmpty ? "未知" : snap.systemRegionCode
        let hasLocaleBackup = SystemLocaleSwitcher.hasBackup(defaults: defaults)
        diagLocaleValue?.stringValue = "当前：\(snap.localeIdentifier)（地区：\(regionDisplay)）" + (hasLocaleBackup ? " · 可一键还原" : "")
        if RegionDiagnosticsReader.newsSupportedRegions.contains(snap.systemRegionCode) {
            diagLocaleBadge?.stringValue = "✓ 支持 News"
            diagLocaleBadge?.textColor = .panelGood
        } else if snap.systemRegionCode == "CN" {
            diagLocaleBadge?.stringValue = "⚠ 中国大陆"
            diagLocaleBadge?.textColor = .panelWarn
        } else {
            diagLocaleBadge?.stringValue = "• \(regionDisplay)"
            diagLocaleBadge?.textColor = .panelSecondary
        }
        switch RegionDiagnosticsReader.regionAction(region: snap.systemRegionCode, hasBackup: hasLocaleBackup) {
        case .restore: diagLocaleActionButton?.title = "还原原地区"
        case .openSettings: diagLocaleActionButton?.title = "系统地区设置"
        case .switchRegion: diagLocaleActionButton?.title = "一键切美区(保中文)"
        }

        // 2. Apple pep/gcc
        if probesLoading {
            diagPepValue?.stringValue = "正在请求 https://gspe1-ssl.ls.apple.com/pep/gcc …"
            diagPepBadge?.stringValue = "检测中…"
            diagPepBadge?.textColor = .panelSecondary
        } else if let cc = snap.pepGcc {
            diagPepValue?.stringValue = "返回国家码：\(cc)"
            if cc == "CN" {
                diagPepBadge?.stringValue = "⚠ CN 出口"
                diagPepBadge?.textColor = .panelWarn
            } else {
                diagPepBadge?.stringValue = "✓ \(cc) 出口"
                diagPepBadge?.textColor = .panelGood
            }
        } else {
            diagPepValue?.stringValue = "检测失败：\(pepError ?? "无法连接")"
            diagPepBadge?.stringValue = "✕ 失败"
            diagPepBadge?.textColor = .panelBad
        }

        // 3. International Maps & GeoServices cache
        let tileDesc: String
        switch snap.tileGroupStatus {
        case .international: tileDesc = "国际服瓦片已加载"
        case .chinaAutoNavi: tileDesc = "仍为高德国内服"
        case .missing: tileDesc = "瓦片配置未生成"
        case .unknown: tileDesc = "瓦片配置已生成"
        }
        let storeDesc = snap.geoServicesCountryCode.map { "缓存=\($0)" } ?? "缓存已清空"
        let mapsNetDesc: String
        if probesLoading {
            mapsNetDesc = "正在测速国际服…"
        } else if snap.mapsTileReachable == true {
            mapsNetDesc = "gspe19-ssl 连通"
        } else {
            mapsNetDesc = "gspe19-ssl 不可达"
        }
        diagGeoValue?.stringValue = "\(mapsNetDesc) · \(tileDesc) · \(storeDesc)"
        if snap.mapsTileReachable == false {
            diagGeoBadge?.stringValue = "✕ 国际服不通"
            diagGeoBadge?.textColor = .panelBad
        } else if snap.tileGroupStatus == .chinaAutoNavi || snap.geoServicesCountryCode == "CN" {
            diagGeoBadge?.stringValue = "⚠ 含 CN / 高德"
            diagGeoBadge?.textColor = .panelWarn
        } else if snap.tileGroupStatus == .international {
            diagGeoBadge?.stringValue = "✓ 国际服正常"
            diagGeoBadge?.textColor = .panelGood
        } else if snap.tileGroupStatus == .missing && snap.countrydLocked {
            diagGeoBadge?.stringValue = "⚠ 未拉到瓦片"
            diagGeoBadge?.textColor = .panelWarn
        } else {
            diagGeoBadge?.stringValue = probesLoading ? "检测中…" : "待地图重建"
            diagGeoBadge?.textColor = .panelSecondary
        }

        // 4. Proxy mode, Siri AI, PCC Relay & ChatGPT Extension
        let siriDesc: String
        let pccDesc: String
        let gptDesc: String
        if probesLoading {
            siriDesc = "正在测 Siri、PCC 与 ChatGPT…"
            pccDesc = ""
            gptDesc = ""
        } else {
            siriDesc = snap.siriReachable == true ? "Siri 连通" : "Siri 不可达"
            pccDesc = snap.pccRelayReachable == true ? " · PCC 连通" : " · PCC 不可达"
            gptDesc = snap.chatgptReachable == true ? " · ChatGPT 连通" : " · ChatGPT 不通"
        }
        let fakeIPDesc = (!probesLoading && snap.fakeIPDetected) ? " · Fake-IP" : ""
        diagProxyValue?.stringValue = "\(snap.proxyMode.label) · \(siriDesc)\(pccDesc)\(gptDesc)\(fakeIPDesc)"
        if snap.amfiBypassDetected {
            diagProxyBadge?.stringValue = "⚠ AMFI 异常"
            diagProxyBadge?.textColor = .panelBad
        } else if snap.proxyMode == .systemProxyOnly {
            diagProxyBadge?.stringValue = "⚠ 未开 TUN"
            diagProxyBadge?.textColor = .panelWarn
        } else if snap.siriReachable == false || snap.pccRelayReachable == false {
            diagProxyBadge?.stringValue = "⚠ Siri/PCC 不通"
            diagProxyBadge?.textColor = .panelWarn
        } else if snap.chatgptReachable == false {
            diagProxyBadge?.stringValue = "⚠ ChatGPT 不通"
            diagProxyBadge?.textColor = .panelWarn
        } else if probesLoading {
            diagProxyBadge?.stringValue = "检测中…"
            diagProxyBadge?.textColor = .panelSecondary
        } else if snap.fakeIPDetected {
            diagProxyBadge?.stringValue = "⚠ 含 Fake-IP"
            diagProxyBadge?.textColor = .panelWarn
        } else {
            let tunOK = (snap.proxyMode == .tunActive || snap.proxyMode == .tunAndSystemProxy)
            diagProxyBadge?.stringValue = tunOK ? "✓ TUN 正常" : "✓ 连通正常"
            diagProxyBadge?.textColor = .panelGood
        }

        // 5. countryd
        if !snap.countrydPresent {
            diagCountrydValue?.stringValue = "本机暂未找到 countryCodeCache.plist · macOS \(snap.osVersionString)"
            diagCountrydBadge?.stringValue = "未生成"
            diagCountrydBadge?.textColor = .panelSecondary
        } else {
            let comb = snap.countrydCombined.joined(separator: ",")
            diagCountrydValue?.stringValue = RegionDiagnosticsReader.countrydSummary(snap)
            if RegionDiagnosticsReader.countrydReportsChina(snap) {
                diagCountrydBadge?.stringValue = "⚠ 含 CN"
                diagCountrydBadge?.textColor = .panelWarn
            } else if snap.countrydLocked, defaults.dictionary(forKey: "lastOperation")?["countryRestoreFailed"] as? Bool == true {
                diagCountrydBadge?.stringValue = "⚠ \(comb) 待还原"
                diagCountrydBadge?.textColor = .panelWarn
            } else if !snap.countrydCombined.isEmpty {
                diagCountrydBadge?.stringValue = snap.countrydLocked ? "✓ 已锁定 \(comb)" : "✓ \(comb)"
                diagCountrydBadge?.textColor = .panelGood
            } else {
                diagCountrydBadge?.stringValue = "未知"
                diagCountrydBadge?.textColor = .panelSecondary
            }
        }

        diagAdviceLabel?.stringValue = RegionDiagnosticsReader.adviceText(for: snap)

        if let sheet = activeDiagnosticsSheet, let root = sheet.contentView {
            root.layoutSubtreeIfNeeded()
            let fitted = root.fittingSize
            let maxHeight = max(520, (window.screen?.visibleFrame.height ?? 800) - 96)
            let targetHeight = min(max(500, ceil(fitted.height)), maxHeight)
            if abs(sheet.frame.height - targetHeight) > 8 {
                sheet.setContentSize(NSSize(width: sheet.frame.width, height: targetHeight))
            }
        }
    }

    /// Restores the region this app changed earlier; the note is empty when there was nothing to restore.
    private func restoreSystemRegion() -> (region: String?, note: String) {
        if let region = SystemLocaleSwitcher.restoreIfBackedUp(defaults: defaults) {
            rememberPendingRestart(.region)
            return (region, "，系统地区已还原为 \(region)")
        }
        return (nil, SystemLocaleSwitcher.hasBackup(defaults: defaults) ? "，但系统地区没有还原成功（备份已保留，可在环境诊断中重试）" : "")
    }

    @objc private func quickLocaleActionClicked() {
        let current = SystemLocaleSwitcher.currentAppleLocale()
        let region = RegionDiagnosticsReader.extractRegionCode(from: current)
        switch RegionDiagnosticsReader.regionAction(region: region, hasBackup: SystemLocaleSwitcher.hasBackup(defaults: defaults)) {
        case .restore:
            guard let restored = SystemLocaleSwitcher.restoreIfBackedUp(defaults: defaults) else {
                showToast("系统地区没有还原成功，备份已保留，请重试")
                return
            }
            refreshDiagnostics()
            rememberPendingRestart(.region)
            setRestartRecommended(true)
            showToast("已还原系统地区为 \(restored)（重启后完全生效）")
            return
        case .openSettings:
            if let url = URL(string: "x-apple.systempreferences:com.apple.Localization-Settings.extension") {
                NSWorkspace.shared.open(url)
            }
            return
        case .switchRegion:
            break
        }
        guard !SystemActions.isPreview else {
            showToast("预览版不会更改系统地区")
            return
        }
        let targetRegion = (effectiveTargetCountryCode.flatMap { RegionDiagnosticsReader.newsSupportedRegions.contains($0) ? $0 : nil }) ?? "US"
        guard let res = SystemLocaleSwitcher.switchRegion(to: targetRegion, defaults: defaults) else {
            showToast("系统地区没有切换成功，请重试")
            return
        }
        refreshDiagnostics()
        rememberPendingRestart(.region)
        setRestartRecommended(true)
        showToast("已将系统地区切换为 \(res.updated)（保留中文界面，重启生效）")
    }

    @objc private func clearGeoCacheClicked() {
        showToast("正在清理地图缓存并刷新地理服务…")
        guard !SystemActions.isPreview else {
            showToast("预览版不会清理系统地图缓存")
            return
        }
        clearGeoServicesCacheAsync(terminateMaps: true) { [weak self] cleanup in
            guard let self else { return }
            self.refreshDiagnostics()
            let closedNote = cleanup.closedMaps ? "并已关闭苹果地图，" : ""
            if cleanup.failed > 0 || !cleanup.serviceRefreshed {
                self.showToast("地图缓存未完全重置\(cleanup.note)")
            } else if cleanup.removed > 0 {
                self.showToast("已清理 \(cleanup.removed) 项地图缓存，\(closedNote)重开地图即可刷新")
            } else {
                self.showToast("地图缓存已清空，\(closedNote)重开地图即可刷新")
            }
        }
    }

    @objc private func refreshPCCDaemonsClicked() {
        guard !SystemActions.isPreview else {
            showToast("预览版不会刷新系统服务")
            return
        }
        showToast("正在刷新本机 Siri / PCC 中继服务…")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let uid = getuid()
            let services = [
                "gui/\(uid)/com.apple.privatecloudcomputed",
                "gui/\(uid)/com.apple.networkserviceproxy",
                "gui/\(uid)/com.apple.swtransparencyd",
            ]
            var restarted = 0
            for svc in services {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/bin/launchctl")
                proc.arguments = ["kickstart", "-k", svc]
                proc.standardOutput = Pipe()
                proc.standardError = Pipe()
                if (try? proc.run()) != nil {
                    proc.waitUntilExit()
                    if proc.terminationStatus == 0 { restarted += 1 }
                }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.refreshDiagnostics()
                if restarted > 0 {
                    self.showToast("已刷新 \(restarted) 项 Siri/PCC 中继服务（如遇限流请稍等勿连点）")
                } else {
                    self.showToast("本机暂未找到可刷新的 PCC 服务（部分服务需 macOS 15/26+）")
                }
            }
        }
    }

    @objc private func copyProxyRulesClicked() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(RegionLocaleHelper.proxyRulesSnippet, forType: .string)
        showToast("已复制 Apple 地图/AI 代理规则（请记得同时开启 TUN 模式）")
    }

    @objc private func copyDiagnosticsReportClicked() {
        let snap = lastDiagnosticsSnapshot ?? RegionDiagnosticsReader.readLocalSnapshot(
            pepGcc: nil,
            proxyMode: SystemNetworkInspector.detectProxyMode()
        )
        let report = RegionDiagnosticsReader.diagnosticReportText(
            for: snap,
            appVersion: appVersionString,
            architecture: currentArchitectureName()
        )
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(report, forType: .string)
        showToast("已复制诊断报告（不含个人坐标与 IP）")
    }

    private func currentArchitectureName() -> String {
        #if arch(arm64)
        return "Apple Silicon (arm64)"
        #else
        return "Intel (x86_64)"
        #endif
    }

    private func makeAITroubleshootingContext(preflightWarnings: [String] = []) -> AITroubleshootingContext {
        let lastAction = defaults.dictionary(forKey: "lastOperation")?["action"] as? String
        return AITroubleshootingContext(
            appVersion: appVersionString,
            architecture: currentArchitectureName(),
            syncCountryEnabled: syncCountryCodeBeta,
            targetCountryPreference: countryCodePreference,
            resolvedTargetCountry: effectiveTargetCountryCode,
            lastOperationAction: lastAction,
            recentErrorTitle: lastErrorStatus?.title,
            recentErrorDetail: lastErrorStatus?.detail,
            preflightWarnings: preflightWarnings
        )
    }

    private func copyAITroubleshootingPrompt(
        existingSnapshot: RegionDiagnosticsSnapshot?,
        probes: NetworkProbeResults? = nil,
        preflightWarnings: [String] = [],
        toastMessage: String = "已复制 AI 排障提示词（不含个人坐标），直接粘贴给电脑上的 AI Agent 即可",
        onCopied: (() -> Void)? = nil
    ) {
        let context = makeAITroubleshootingContext(preflightWarnings: preflightWarnings)
        if let existingSnapshot {
            let prompt = RegionDiagnosticsReader.aiAgentTroubleshootingPrompt(for: existingSnapshot, context: context)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(prompt, forType: .string)
            showToast(toastMessage)
            onCopied?()
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let snap: RegionDiagnosticsSnapshot
            if let probes {
                snap = RegionDiagnosticsReader.readLocalSnapshot(
                    pepGcc: probes.pepGcc,
                    mapsTileReachable: probes.mapsTileReachable,
                    siriReachable: probes.siriReachable,
                    pccRelayReachable: probes.pccRelayReachable,
                    chatgptReachable: probes.chatgptReachable,
                    fakeIPDetected: probes.fakeIPDetected,
                    proxyMode: probes.proxyMode
                )
            } else {
                snap = RegionDiagnosticsReader.readLocalSnapshot(
                    pepGcc: nil,
                    proxyMode: SystemNetworkInspector.detectProxyMode()
                )
            }
            let prompt = RegionDiagnosticsReader.aiAgentTroubleshootingPrompt(for: snap, context: context)
            DispatchQueue.main.async {
                guard let self else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(prompt, forType: .string)
                self.showToast(toastMessage)
                onCopied?()
            }
        }
    }

    @objc private func copyAIPromptFromDiagnosticsClicked() {
        copyAITroubleshootingPrompt(
            existingSnapshot: lastDiagnosticsSnapshot,
            preflightWarnings: lastPreflightWarnings
        )
    }

    @objc private func copyAIPromptFromErrorClicked() {
        copyAITroubleshootingPrompt(
            existingSnapshot: nil,
            preflightWarnings: lastPreflightWarnings,
            toastMessage: "已复制 AI 排障提示词（含本次报错与脱敏环境信息），直接粘贴给电脑上的 AI Agent 即可"
        )
    }

    @objc private func copyAIPromptFromMenuClicked() {
        copyAITroubleshootingPrompt(
            existingSnapshot: lastDiagnosticsSnapshot,
            preflightWarnings: lastPreflightWarnings
        )
    }

    @objc private func copyPreflightAIPromptClicked(_ sender: NSButton) {
        copyAITroubleshootingPrompt(
            existingSnapshot: nil,
            probes: lastPreflightProbes,
            preflightWarnings: lastPreflightWarnings,
            toastMessage: "已复制 AI 排障提示词（含网络预检结果），粘贴给本机 AI Agent 即可自动修代理"
        ) {
            sender.title = "✓ 已复制 AI 排障提示词，可直接粘贴给 AI Agent"
            sender.sizeToFit()
        }
    }

    @objc private func closeDiagnosticsSheet() {
        guard let sheet = activeDiagnosticsSheet else { return }
        activeDiagTasks.forEach { $0.cancel() }
        activeDiagTasks.removeAll()
        window.endSheet(sheet)
        activeDiagnosticsSheet = nil
    }

    // MARK: - Follow Exit IP

    @objc func followIPClicked() {
        guard !busy, window.attachedSheet == nil else { return }
        let mode = SystemNetworkInspector.detectProxyMode()
        if IPFollowPolicy.isProtected(mode) {
            lookUpExitIP(startingMode: mode)
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "没有检测到 VPN 或代理"
        alert.informativeText = "此时出口 IP 很可能对应你的真实城市。继续会把真实 IP 发送给 ipapi.co、ipwho.is 和 ipinfo.io，并可能把选点设到你的真实位置附近。\n\n建议先连接 VPN 再试。如果 VPN 运行在路由器上，本机无法检测到，可以继续。"
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "仍然查询")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertSecondButtonReturn else { return }
            self?.lookUpExitIP(startingMode: mode)
        }
    }

    private func lookUpExitIP(startingMode: ProxyModeKind) {
        cancelSearch()
        hideResults()
        setBusy(true)
        setStatus(StatusMessage(title: "正在查询出口 IP 的位置…", detail: "正在向 \(IPLocationSource.names) 查询，并用苹果的出口检测核对国家。", tone: .busy))

        let group = DispatchGroup()
        // Kept in source order, so that a tie never depends on which answer arrives first.
        var results = [Result<IPLocationResult, IPLocationError>](repeating: .failure(.unavailable), count: IPLocationSource.allCases.count)
        var appleCountry: String?
        func fetch(_ url: URL, _ handle: @escaping (Int?, Data?) -> Void) -> URLSessionDataTask {
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
            request.setValue(appAgent, forHTTPHeaderField: "User-Agent")
            group.enter()
            return searchSession.dataTask(with: request) { data, response, _ in
                DispatchQueue.main.async {
                    handle((response as? HTTPURLResponse)?.statusCode, data)
                    group.leave()
                }
            }
        }
        activeIPTasks = IPLocationSource.allCases.enumerated().map { index, source in
            fetch(source.endpoint) { status, data in
                results[index] = IPLocationParser.parse(source, status: status, data: data)
            }
        } + [
            fetch(URL(string: "https://gspe1-ssl.ls.apple.com/pep/gcc")!) { status, data in
                guard status == 200, let data, data.count <= 64 else { return }
                let code = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                if code.count == 2, code.unicodeScalars.allSatisfy({ (65...90).contains($0.value) }) { appleCountry = code }
            },
        ]
        activeIPTasks.forEach { $0.resume() }
        // A slow server that keeps trickling bytes can outlive the idle timeout; cap the total wait.
        let tasks = activeIPTasks
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { tasks.forEach { $0.cancel() } }

        group.notify(queue: .main) { [weak self] in
            guard let self else { return }
            self.activeIPTasks = []
            self.setBusy(false)
            self.finishExitIPLookup(IPLocationConsensus.choose(results, appleCountry: appleCountry), appleCountry: appleCountry, startingMode: startingMode)
        }
    }

    private func finishExitIPLookup(_ result: Result<IPLocationConsensus.Choice, IPLocationError>, appleCountry: String?, startingMode: ProxyModeKind) {
        let mode = SystemNetworkInspector.detectProxyMode()
        switch result {
        case .failure(let error):
            setStatus(StatusMessage(title: "没有获取到出口 IP 的位置", detail: error.message + "选点没有改变。", tone: .error))
        case .success(let choice):
            let location = choice.location
            switch IPFollowPolicy.assess(before: startingMode, after: mode, countryCode: location.countryCode, appleCountryCode: appleCountry) {
            case .connectionDropped:
                setStatus(StatusMessage(title: "VPN 在查询时断开", detail: "结果可能是你的真实位置，已丢弃，选点没有改变。请重新连接 VPN 后再试。", tone: .error))
            case .ready(let note) where choice.others.isEmpty:
                selectExitIPLocation(choice, mode: mode, note: note)
            case .ready(let note):
                confirmExitIPLocation(choice, appleCountry: appleCountry, mode: mode, note: note)
            case .countryConflict:
                confirmExitIPLocation(choice, appleCountry: appleCountry, mode: mode, note: "与苹果检测到的国家不一致")
            }
        }
    }

    /// Different answers can mean that part of the traffic does not use the VPN, and then one of them is the real place.
    private func confirmExitIPLocation(_ choice: IPLocationConsensus.Choice, appleCountry: String?, mode: ProxyModeKind, note: String?) {
        let location = choice.location
        let sources = ["采用的结果：\(location.countryCode)（\(location.place)）"]
            + choice.others.map { "其他来源：\($0)" }
            + ["苹果出口检测：\(appleCountry ?? "没有返回结果")"]
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "各来源显示的位置不同"
        alert.informativeText = sources.joined(separator: "\n") + "\n\n可能是 VPN 对不同网站使用了不同线路，也可能是 IP 数据库有误。如果其中有你的真实位置，说明部分流量没有经过 VPN，请先核对 VPN 设置。"
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "仍使用 \(PlaceTitle(location.place).main)")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            if response == .alertSecondButtonReturn {
                self.selectExitIPLocation(choice, mode: mode, note: note)
            } else {
                self.setStatus(StatusMessage(title: "已取消", detail: "选点没有改变。", tone: .neutral))
            }
        }
    }

    /// Only fills in the selection. Writing the system location still needs the user's own click and authorization.
    private func selectExitIPLocation(_ choice: IPLocationConsensus.Choice, mode: ProxyModeKind, note: String?) {
        let location = choice.location
        let warning = [choice.warning, note].compactMap { $0 }.joined(separator: "；")
        countryCodePreference = CountryCodePreset.autoCode
        defaults.set(countryCodePreference, forKey: "countryCodePreference")
        applySelectionToUI(location.point, moveMap: true, fly: true, persist: true)
        // Prefer the country that came with the IP over a second, independent geocoder lookup.
        geocodeWorkItem?.cancel()
        countryGeocoder.cancelGeocode()
        geocodeGeneration += 1
        resolvedGeocodedISO = location.countryCode
        resolvedTimeZoneID = location.timeZoneID
        refreshCountrySyncUI()
        setRestartRecommended(false)
        setStatus(StatusMessage(title: "已按出口 IP 选点 · 尚未应用", detail: choice.summary + (warning.isEmpty ? "出口 IP 只能定位到城市，要更精确请在地图上点选。" : "请注意：\(warning)。"), tone: .neutral))
        showToast(!warning.isEmpty ? warning : "已选择 \(location.place)，请核对后点击「应用位置」")
        followedIPPoint = location.point
        followedIPProxyMode = mode
        startNetworkMonitorIfNeeded()
    }

    /// Reminds the user when the local network changes. It never queries the new IP or changes the selection.
    private func startNetworkMonitorIfNeeded() {
        guard networkMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] _ in
            // Tunnel interfaces settle shortly after the path callback.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self?.networkPathChanged() }
        }
        monitor.start(queue: DispatchQueue(label: "local.movepin.desktop.path"))
        networkMonitor = monitor
    }

    private func networkPathChanged() {
        // Not lost: setBusy(false) calls this again.
        guard !busy, let point = followedIPPoint, let previous = followedIPProxyMode else { return }
        guard sameCoordinates(point, selected) else {
            followedIPPoint = nil
            return
        }
        let mode = SystemNetworkInspector.detectProxyMode()
        guard mode != previous else { return }
        followedIPProxyMode = mode
        let isProtected = IPFollowPolicy.isProtected(mode)
        let message = isProtected
            ? "VPN 或代理状态已变化，选点可能与新的出口 IP 不一致。"
            : "VPN 似乎已断开，选点没有改变，请先重新连接。"
        // Stays visible in the panel; a toast alone is easy to miss.
        if let result = resultStatus {
            showResult(StatusMessage(title: result.title, detail: "\(message)\n\(result.detail)", tone: isProtected ? result.tone : .error))
            // The next change replaces this notice instead of adding to it.
            resultStatus = result
        } else {
            setStatus(StatusMessage(title: isProtected ? "网络出口可能已变化" : "VPN 似乎已断开", detail: message, tone: isProtected ? .neutral : .error))
        }
        showToast(message)
    }

    // MARK: - Search & Map Share Link Resolution

    private func submitSearch() {
        guard !busy else { return }
        stopSuggestions()
        switch LocationUILogic.classifySearchQuery(searchField.stringValue) {
        case .empty:
            return
        case .mapLink(let result):
            handleMapShareLink(result)
        case .localCoordinate(let lat, let lon):
            cancelSearch()
            hideResults()
            applySelectionToUI(LocationPoint(lat: lat, lon: lon, name: "坐标选点"), moveMap: true, fly: true, persist: true)
        case .outOfRangeCoordinate:
            cancelSearch()
            hideResults()
            showToast("坐标超出范围")
        case .malformedCoordinate:
            cancelSearch()
            hideResults()
            showToast("请输入一组有效的纬度和经度")
        case .placeName(let query):
            showResultsMessage("正在搜索地点…")
            performPlaceSearch(query)
        }
    }

    private func handleMapShareLink(_ result: ShareLinkParseResult) {
        cancelSearch()
        switch result {
        case .parsed(let point, let converted, let source):
            hideResults()
            applySelectionToUI(point, moveMap: true, fly: true, persist: true)
            searchField.stringValue = point.name
            updateSearchAccessoryVisibility()
            showToast(converted ? "已解析\(source)链接（已自动转为 WGS-84）" : "已解析\(source)链接")
        case .needsRedirectResolution(let url, let fallbackName):
            showResultsMessage("正在解析高德分享链接…")
            resolveAmapShortLink(url, fallbackName: fallbackName)
        case .unsupportedLink:
            showResultsMessage("这个链接里读不到坐标。如果是 Google 或苹果地图的短链接，请先在浏览器中打开，再复制地址栏里的完整链接；也可以直接搜索地名或输入坐标。")
        }
    }

    private func resolveAmapShortLink(_ url: URL, fallbackName: String?) {
        let id = searchID
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        request.setValue("https://www.amap.com/", forHTTPHeaderField: "Referer")

        let task = linkSession.dataTask(with: request) { [weak self] data, response, error in
            DispatchQueue.main.async {
                guard let self, id == self.searchID, !self.busy else { return }
                self.activeLinkTask = nil
                guard error == nil, let finalURL = response?.url else {
                    self.showResultsMessage("暂时无法打开高德短链接，请检查网络，或直接在这里搜索地名。")
                    return
                }
                let html = data.flatMap { d -> String? in
                    let slice = d.prefix(250_000)
                    return String(data: slice, encoding: .utf8)
                }
                if case .parsed(let point, let converted, let source) = MapShareLinkParser.parseResolvedAmap(
                    finalURL: finalURL,
                    htmlBody: html,
                    fallbackName: fallbackName
                ) {
                    self.hideResults()
                    self.applySelectionToUI(point, moveMap: true, fly: true, persist: true)
                    self.searchField.stringValue = point.name
                    self.updateSearchAccessoryVisibility()
                    self.showToast(converted ? "已解析\(source)链接（已自动转为 WGS-84）" : "已解析\(source)链接")
                } else if let fallbackName, !fallbackName.isEmpty {
                    // Fallback: if the short link only carried a POI ID without coordinates, search the extracted place name automatically!
                    self.showResultsMessage("该短链接未直接包含坐标，正在自动搜索「\(fallbackName)」…")
                    self.performPlaceSearch(fallbackName)
                } else {
                    self.showResultsMessage("该高德链接未直接包含坐标。你可以直接在这里搜索该地点名称，或在高德网页版复制带坐标的链接。")
                }
            }
        }
        activeLinkTask = task
        task.resume()
    }

    private func performPlaceSearch(_ query: String) {
        switch currentSearchEngine {
        case .appleMaps:
            performAppleMapsSearch(query)
        case .nominatim:
            performNominatimSearch(query)
        }
    }

    private func performNominatimSearch(_ query: String) {
        activeLocalSearch?.cancel()
        activeLocalSearch = nil
        activeSearchTask?.cancel()
        searchID += 1
        let id = searchID
        let cacheKey = "\(MapSearchEngine.nominatim.rawValue):\(query.lowercased())"
        searchCache = searchCache.filter { Date().timeIntervalSince($0.value.date) < 86400 }
        if let hit = searchCache[cacheKey] {
            showSearchResults(hit.items, source: .nominatim)
            return
        }

        var comps = URLComponents(string: "https://nominatim.openstreetmap.org/search")!
        comps.queryItems = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "format", value: "jsonv2"),
            URLQueryItem(name: "limit", value: "6"),
            URLQueryItem(name: "accept-language", value: "zh-CN,zh,en"),
        ]
        guard let url = comps.url else {
            showSearchResults([], error: "无法构造搜索请求，请重试。")
            return
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.setValue(appAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let task = searchSession.dataTask(with: request) { [weak self] data, response, error in
            DispatchQueue.main.async {
                guard let self, id == self.searchID else { return }
                self.activeSearchTask = nil
                guard error == nil,
                      let http = response as? HTTPURLResponse,
                      (200...299).contains(http.statusCode),
                      let data else {
                    self.showSearchResults([], error: "无法连接 OpenStreetMap 搜索服务，请检查网络或切换为 Apple 地图搜索。")
                    return
                }
                let items = NominatimSearchParser.parse(data: data, fallbackQuery: query)
                if self.searchCache.count >= 50, let oldest = self.searchCache.min(by: { $0.value.date < $1.value.date }) {
                    self.searchCache.removeValue(forKey: oldest.key)
                }
                self.searchCache[cacheKey] = (Date(), items)
                self.showSearchResults(items, source: .nominatim)
            }
        }
        activeSearchTask = task
        task.resume()
    }

    private func performAppleMapsSearch(_ query: String) {
        activeLocalSearch?.cancel()
        activeSearchTask?.cancel()
        activeSearchTask = nil
        searchID += 1
        let cacheKey = "\(MapSearchEngine.appleMaps.rawValue):\(query.lowercased())"
        searchCache = searchCache.filter { Date().timeIntervalSince($0.value.date) < 86400 }
        if let hit = searchCache[cacheKey] {
            showSearchResults(hit.items, appleQuery: query)
            return
        }

        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        startAppleSearch(request, fallbackName: query) { [weak self] items in
            guard let self else { return }
            if self.searchCache.count >= 50, let oldest = self.searchCache.min(by: { $0.value.date < $1.value.date }) {
                self.searchCache.removeValue(forKey: oldest.key)
            }
            self.searchCache[cacheKey] = (Date(), items)
            self.showSearchResults(items, appleQuery: query)
        }
    }

    private func startAppleSearch(_ request: MKLocalSearch.Request, fallbackName: String, completion: @escaping ([SearchResultItem]) -> Void) {
        let id = searchID
        let search = MKLocalSearch(request: request)
        activeLocalSearch = search
        search.start { [weak self] response, error in
            DispatchQueue.main.async {
                guard let self, id == self.searchID else { return }
                self.activeLocalSearch = nil
                // Apple reports "no such place" as an error.
                if (error as? MKError)?.code == .placemarkNotFound {
                    completion([])
                    return
                }
                guard error == nil, let mapItems = response?.mapItems else {
                    self.showSearchResults([], error: "暂时无法搜索，请检查网络、直接点击地图选点或粘贴高德链接。")
                    return
                }
                completion(mapItems.prefix(6).compactMap { Self.searchResult(from: $0, fallbackName: fallbackName) })
            }
        }
    }

    private static func searchResult(from item: MKMapItem, fallbackName: String) -> SearchResultItem? {
        let coord: CLLocationCoordinate2D
        let detail: String
        if #available(macOS 26.0, *) {
            coord = item.location.coordinate
            detail = item.address?.shortAddress ?? item.address?.fullAddress ?? ""
        } else {
            coord = item.placemark.coordinate
            var parts: [String] = []
            for text in [
                item.placemark.country,
                item.placemark.administrativeArea,
                item.placemark.locality,
                item.placemark.subLocality,
                item.placemark.thoroughfare,
            ].compactMap({ $0 }) where !text.isEmpty && !parts.contains(text) {
                parts.append(text)
            }
            detail = parts.joined(separator: " · ")
        }
        guard LocationUILogic.isValidCoordinate(lat: coord.latitude, lon: coord.longitude) else { return nil }
        return SearchResultItem(name: String((item.name ?? fallbackName).prefix(160)), detail: detail, lat: coord.latitude, lon: coord.longitude)
    }

    // MARK: - History Clear & Privileged Authorization

    private func confirmClearHistory() {
        let alert = NSAlert()
        alert.messageText = "清除本机记录？"
        alert.informativeText = "这会清除选点、常用收藏与位置记录、地图图钉标记、上次操作和本次搜索缓存。系统定位和用于恢复的备份不受影响。"
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "清除记录")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertSecondButtonReturn, let self else { return }
            self.cancelSearch()
            self.searchCache.removeAll()
            self.tileURLCache.removeAllCachedResponses()
            self.savedPlaces.removeAll()
            self.deletionUndos.forEach { self.window.undoManager?.removeAllActions(withTarget: $0) }
            self.deletionUndos.removeAll()
            self.toastPill.isHidden = true
            for key in ["selection", "recents", "savedPlaces", "lastOperation", "searchCache"] {
                self.defaults.removeObject(forKey: key)
            }
            if self.recentsExpanded { self.toggleRecents() }
            self.renderSavedPlacesUI()
            self.searchField.stringValue = ""
            self.updateSearchAccessoryVisibility()
            self.hideResults()
            self.setRestartRecommended(false)
            self.updateDriftMonitor()
            self.applySelectionToUI(.defaultApplePark, moveMap: true, fly: false, persist: false, resetStatus: false)
            self.setStatus(StatusMessage(title: "本机记录已清除", detail: "此次没有更改系统定位。", tone: .neutral))
        }
    }

    private func resolveCountryForApply(
        point: LocationPoint,
        timeout: TimeInterval = 2.5,
        completion: @escaping (_ iso: String?, _ timeZoneID: String?) -> Void
    ) {
        let lock = NSLock()
        var finished = false
        let geocoder = CLGeocoder()
        let finish: (String?, String?) -> Void = { iso, timeZoneID in
            lock.lock()
            if finished {
                lock.unlock()
                return
            }
            finished = true
            lock.unlock()
            DispatchQueue.main.async {
                completion(iso, timeZoneID)
            }
        }

        let loc = CLLocation(latitude: point.lat, longitude: point.lon)
        geocoder.reverseGeocodeLocation(loc) { placemarks, _ in
            let iso = placemarks?.first?.isoCountryCode?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .uppercased()
            finish((iso?.count == 2) ? iso : nil, placemarks?.first?.timeZone?.identifier)
        }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout) {
            geocoder.cancelGeocode()
            finish(nil, nil)
        }
    }

    private func authorize(_ action: String, point: LocationPoint) {
        lastPreflightWarnings = []
        if action == "restore" {
            presentActionConfirmation(
                action: "restore",
                point: point,
                countryAction: .restore,
                countryRestoreReason: nil,
                probes: nil
            )
            return
        }

        if !syncCountryCodeBeta {
            presentActionConfirmation(
                action: "apply",
                point: point,
                countryAction: .restore,
                countryRestoreReason: RegionDiagnosticsReader.countryFile().locked
                    ? "已关闭海外地区同步：本次将解锁并还原先前锁定的国家码缓存" : nil,
                probes: nil
            )
            return
        }

        if !defaults.bool(forKey: "acknowledgedCountrySyncBetaNotice") {
            let notice = NSAlert()
            notice.messageText = "首次使用「海外地区同步」说明"
            notice.informativeText = """
            开启后，除了修改系统 GPS 定位，还会备份并锁定系统国家码缓存（/private/var/db/com.apple.countryd/countryCodeCache.plist）并清理 GeoServices 旧缓存，以解决苹果地图出现高德标、Apple News 不可用的问题。

            • 点击「恢复定位」可随时一键解锁并还原原始备份
            • 进行 macOS 大版本更新前，建议先点「恢复定位」解除锁定
            """
            notice.addButton(withTitle: "了解并继续同步")
            notice.addButton(withTitle: "改为仅修改 GPS")
            notice.addButton(withTitle: "取消")
            notice.beginSheetModal(for: window) { [weak self] response in
                guard let self else { return }
                switch response {
                case .alertFirstButtonReturn:
                    self.defaults.set(true, forKey: "acknowledgedCountrySyncBetaNotice")
                    self.authorizeApplyWithCountrySync(point: point)
                case .alertSecondButtonReturn:
                    self.syncCountryCodeBeta = false
                    self.defaults.set(false, forKey: "syncCountryCodeBetaV2")
                    self.defaults.set(false, forKey: "syncCountryCodeBeta")
                    self.refreshCountrySyncUI()
                    self.authorize("apply", point: point)
                default:
                    self.setStatus(StatusMessage(title: "已取消", detail: "此次没有更改系统定位设置。", tone: .neutral))
                }
            }
            return
        }

        authorizeApplyWithCountrySync(point: point)
    }

    private func authorizeApplyWithCountrySync(point: LocationPoint) {
        if resolvedGeocodedISO == nil {
            setBusy(true)
            setStatus(StatusMessage(title: "正在识别坐标所属国家…", detail: "正在通过逆地理编码确认目标国家码，最多等待 2.5 秒。", tone: .busy))
            resolveCountryForApply(point: point, timeout: 2.5) { [weak self] iso, timeZoneID in
                guard let self else { return }
                self.setBusy(false)
                self.resolvedTimeZoneID = timeZoneID ?? self.resolvedTimeZoneID
                if let iso {
                    self.resolvedGeocodedISO = iso
                    self.refreshCountrySyncUI()
                }
                self.confirmCountryThenApply(point: point)
            }
            return
        }
        confirmCountryThenApply(point: point)
    }

    /// Asks before syncing a country that contradicts the point or that could only be guessed offline.
    private func confirmCountryThenApply(point: LocationPoint) {
        let resolver = CoordinateCountryResolver.self
        let decide: () -> CoordinateCountryResolver.SyncTargetDecision = { [self] in
            resolver.evaluateSyncTarget(
                preference: countryCodePreference, geocodedISO: resolvedGeocodedISO, lat: point.lat, lon: point.lon
            )
        }
        let decision = decide()
        let cancelled = StatusMessage(title: "已取消", detail: "此次没有更改系统定位设置。", tone: .neutral)

        if let actual = resolver.manualConflict(
            preference: countryCodePreference, geocodedISO: resolvedGeocodedISO, lat: point.lat, lon: point.lon
        ) {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "目标国家与所选位置不一致"
            alert.informativeText = "你手动选择了 \(countryCodePreference)，但所选位置看起来在 \(actual)。两者不同会让国家码与定位互相矛盾。"
            alert.addButton(withTitle: "改为自动（\(actual)）")
            alert.addButton(withTitle: "取消")
            alert.addButton(withTitle: "仍使用 \(countryCodePreference)")
            alert.beginSheetModal(for: window) { [weak self] response in
                guard let self else { return }
                switch response {
                case .alertFirstButtonReturn:
                    self.countryCodePreference = CountryCodePreset.autoCode
                    self.defaults.set(self.countryCodePreference, forKey: "countryCodePreference")
                    self.refreshCountrySyncUI()
                    self.confirmCountryThenApply(point: point)
                case .alertThirdButtonReturn:
                    self.continueApply(point: point, decision: decision)
                default:
                    self.setStatus(cancelled)
                }
            }
            return
        }

        if case .sync(let guess) = decision, resolver.isUnconfirmedGuess(
            preference: countryCodePreference, geocodedISO: resolvedGeocodedISO, lat: point.lat, lon: point.lon
        ) {
            let alert = NSAlert()
            alert.messageText = "暂时无法确认该位置属于哪个国家"
            alert.informativeText = "没有取得在线识别结果。按坐标粗略估计是 \(guess)，靠近国界时可能不准。"
            alert.addButton(withTitle: "仅修改 GPS（保持原国家码）")
            alert.addButton(withTitle: "取消")
            alert.addButton(withTitle: "按 \(guess) 同步")
            alert.beginSheetModal(for: window) { [weak self] response in
                guard let self else { return }
                switch response {
                case .alertFirstButtonReturn:
                    self.presentActionConfirmation(
                        action: "apply", point: point, countryAction: .keep, countryRestoreReason: nil, probes: nil
                    )
                case .alertThirdButtonReturn:
                    self.continueApply(point: point, decision: decision)
                default:
                    self.setStatus(cancelled)
                }
            }
            return
        }
        continueApply(point: point, decision: decision)
    }

    private func continueApply(point: LocationPoint, decision: CoordinateCountryResolver.SyncTargetDecision) {
        switch decision {
        case .sync(let targetCC):
            runPreflightAndConfirm(point: point, targetCC: targetCC)
        case .skipMainlandChina:
            let guessed = resolvedGeocodedISO == nil ? "（没有在线识别结果，按坐标估计，边境附近可能不准）" : ""
            presentActionConfirmation(
                action: "apply",
                point: point,
                countryAction: .restore,
                countryRestoreReason: RegionDiagnosticsReader.countryFile().locked
                    ? "目标位于中国大陆\(guessed)：本次仅修改 GPS，并用本 App 的备份解锁还原国家码缓存"
                    : "目标位于中国大陆\(guessed)：本次仅修改 GPS 定位，不锁定国家码",
                probes: nil
            )
        case .unknown:
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = "无法自动识别该坐标所属国家"
            alert.informativeText = "当前网络未返回逆地理结果，且该坐标不在内置国家边界内。你可以先仅修改 GPS（保持现有国家码设置不变），或在「目标国家」中手动选择后再应用。"
            alert.addButton(withTitle: "仅修改 GPS（保持原国家码）")
            alert.addButton(withTitle: "取消")
            alert.beginSheetModal(for: window) { [weak self] response in
                guard let self else { return }
                switch response {
                case .alertFirstButtonReturn:
                    self.presentActionConfirmation(
                        action: "apply",
                        point: point,
                        countryAction: .keep,
                        countryRestoreReason: nil,
                        probes: nil
                    )
                default:
                    self.setStatus(StatusMessage(title: "已取消", detail: "可在「目标国家」中手动选择后再应用。", tone: .neutral))
                }
            }
        }
    }

    private func runPreflightAndConfirm(point: LocationPoint, targetCC: String) {
        setBusy(true)
        setStatus(StatusMessage(title: "正在预检网络与代理环境…", detail: "核对 Apple 出口、国际地图连通性与代理模式，防止地图变黑格。", tone: .busy))
        runNetworkProbes(timeout: 5.0) { [weak self] probes, _ in
            guard let self else { return }
            self.setBusy(false)
            switch RegionDiagnosticsReader.assessPreflight(targetCountry: targetCC, probes: probes) {
            case .safe:
                self.presentActionConfirmation(
                    action: "apply",
                    point: point,
                    countryAction: .apply(targetCC),
                    countryRestoreReason: nil,
                    probes: probes
                )
            case .risky(let reasons):
                self.presentPreflightWarning(point: point, targetCountry: targetCC, reasons: reasons, probes: probes)
            }
        }
    }

    private func presentPreflightWarning(
        point: LocationPoint,
        targetCountry: String,
        reasons: [String],
        probes: NetworkProbeResults
    ) {
        lastPreflightWarnings = reasons
        lastPreflightProbes = probes
        let alert = NSAlert()
        alert.alertStyle = .warning
        let exitMismatchOnly = RegionDiagnosticsReader.isExitMismatchOnly(targetCountry: targetCountry, probes: probes)
        alert.messageText = exitMismatchOnly ? "VPN 出口与目标国家不一致" : "当前网络环境可能导致苹果地图黑格或 Siri 不可用"
        let bulletText = reasons.map { "• \($0)" }.joined(separator: "\n")
        alert.informativeText = exitMismatchOnly ? bulletText : """
        \(bulletText)

        建议先在代理软件开启 TUN / 增强模式并接管 *.ls.apple.com。为避免地图加载不出，你可以先仅修改 GPS 定位（不改动现有国家码状态）、打开环境诊断，或复制 AI 排障提示词交给本机 AI Agent 帮你自动修好代理配置。
        """
        let aiBtn = NSButton(
            title: "复制 AI 排障提示词（发给本机 AI Agent 自动修代理）",
            target: self,
            action: #selector(copyPreflightAIPromptClicked(_:))
        )
        if let img = NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil) {
            img.isTemplate = true
            aiBtn.image = img
            aiBtn.imagePosition = .imageLeading
        }
        aiBtn.bezelStyle = .rounded
        aiBtn.controlSize = .small
        aiBtn.font = .systemFont(ofSize: 11.5, weight: .medium)
        aiBtn.sizeToFit()
        alert.accessoryView = aiBtn
        enum Choice { case cancel, gpsOnly, diagnose, sync }
        // With only the exit country differing, GPS alone would add a third mismatch, so changing the VPN comes first.
        let choices: [(String, Choice)] = exitMismatchOnly
            ? [("取消，先换 VPN", .cancel), ("仍同步到 \(targetCountry)", .sync), ("仅修改 GPS", .gpsOnly)]
            : [("仅修改 GPS", .gpsOnly), ("打开环境诊断", .diagnose), ("仍同步到 \(targetCountry)", .sync), ("取消", .cancel)]
        for (title, choice) in choices {
            let button = alert.addButton(withTitle: title)
            if choice == .cancel, !exitMismatchOnly { button.keyEquivalent = "\u{1b}" }
        }
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
            switch choices.indices.contains(index) ? choices[index].1 : .cancel {
            case .cancel:
                self.setStatus(StatusMessage(title: "已取消", detail: "此次没有更改系统定位设置。", tone: .neutral))
            case .gpsOnly:
                self.presentActionConfirmation(
                    action: "apply",
                    point: point,
                    countryAction: .keep,
                    countryRestoreReason: nil,
                    probes: probes
                )
            case .diagnose:
                self.setStatus(StatusMessage(title: "已暂停应用", detail: "请先在「环境诊断」中核对代理规则与 TUN 模式。", tone: .neutral))
                self.openDiagnosticsClicked()
            case .sync:
                self.presentActionConfirmation(
                    action: "apply",
                    point: point,
                    countryAction: .apply(targetCountry),
                    countryRestoreReason: nil,
                    probes: probes
                )
            }
        }
    }

    private func presentActionConfirmation(
        action: String,
        point: LocationPoint,
        countryAction: PrivilegedAction.CountryAction,
        countryRestoreReason: String?,
        probes: NetworkProbeResults?
    ) {
        let alert = NSAlert()
        alert.messageText = action == "apply" ? "应用这个位置？" : "恢复原来的定位与地区设置？"
        var localeCheckbox: NSButton?
        let applyingCountryCode: String?
        if case .apply(let cc) = countryAction {
            applyingCountryCode = cc
        } else {
            applyingCountryCode = nil
        }

        if action == "apply" {
            if let cc = applyingCountryCode {
                let probeLine: String
                let unchecked = resolvedGeocodedISO == nil
                probeLine = (probes.map { RegionDiagnosticsReader.preflightSummary(targetCountry: cc, probes: $0) + "\n" } ?? "")
                    + (unchecked ? "⚠ 没能联网核对这个坐标属于哪个国家，请自行确认与 \(cc) 一致。\n" : "")
                alert.informativeText = String(
                    format: "%@\n纬度 %.6f · 经度 %.6f\n海外地区同步：%@（备份并锁定 countryd 缓存 + 清理地图缓存）\n%@\n确认后由 macOS 请求管理员授权。定位和国家码会自动生效，通常不用重启；定位可能中断几秒。",
                    point.name, point.lat, point.lon, cc, probeLine
                )
                let currentLocale = SystemLocaleSwitcher.currentAppleLocale()
                let currentRegion = RegionDiagnosticsReader.extractRegionCode(from: currentLocale)
                if RegionDiagnosticsReader.newsSupportedRegions.contains(cc),
                   !RegionDiagnosticsReader.newsSupportedRegions.contains(currentRegion) {
                    let cb = NSButton(
                        checkboxWithTitle: "同时将系统地区改为 \(cc)（保留中文界面，解锁 Apple News；恢复时自动还原）",
                        target: nil,
                        action: nil
                    )
                    cb.state = .on
                    cb.font = .systemFont(ofSize: 11.5)
                    cb.sizeToFit()
                    alert.accessoryView = cb
                    localeCheckbox = cb
                } else if currentRegion != cc, SystemLocaleSwitcher.hasBackup(defaults: defaults) {
                    alert.informativeText += "\n\n系统地区仍是本 App 之前改成的 \(currentRegion)，这次不会改动；点「恢复定位」会还原。"
                }
            } else {
                let lockedCountry = countryAction == .keep && RegionDiagnosticsReader.countryFile().locked
                    ? defaults.dictionary(forKey: "lastOperation")?["countryCode"] as? String : nil
                let note = countryRestoreReason ?? (lockedCountry.map { "仅修改定位，国家码仍锁定为 \($0)" } ?? "仅修改系统 GPS 定位，保持当前国家码状态不变")
                alert.informativeText = String(
                    format: "%@\n纬度 %.6f · 经度 %.6f\n（%@）\n\n确认后由 macOS 请求管理员授权。定位服务会自动刷新，定位可能中断几秒，通常不用重启。",
                    point.name, point.lat, point.lon, note
                )
            }
            if countryAction == .restore, SystemLocaleSwitcher.hasBackup(defaults: defaults) {
                alert.informativeText += "\n\n先前由本 App 改过的系统地区（AppleLocale）也会一并还原。"
            }
            if let reminder = TimeZoneAdvice.reminder(
                system: .current, targetID: resolvedTimeZoneID, now: Date(),
                automatic: TimeZoneAdvice.isAutomatic(settings: try? Data(contentsOf: URL(fileURLWithPath: "/Library/Preferences/com.apple.timezone.auto.plist")))
            ) {
                alert.informativeText += "\n\n" + reminder
            }
        } else {
            let localeNote = SystemLocaleSwitcher.hasBackup(defaults: defaults) ? "与系统地区（AppleLocale）" : ""
            alert.informativeText = "将还原首次应用前备份的系统定位配置、国家码缓存\(localeNote)，解除锁定并清理地图缓存。定位和国家码会自动刷新，定位可能中断几秒；系统地区要重启 Mac 后才完全还原。"
        }

        alert.addButton(withTitle: action == "apply" ? "应用位置" : "恢复设置")
        alert.addButton(withTitle: "取消")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            guard response == .alertFirstButtonReturn else {
                self.setStatus(StatusMessage(title: "已取消", detail: "此次没有更改系统定位设置。", tone: .neutral))
                return
            }
            let shouldSwitchLocale = (action == "apply") && (localeCheckbox?.state == .on) && (applyingCountryCode != nil)
            self.setBusy(true)
            self.setStatus(StatusMessage(
                title: applyingCountryCode != nil ? "正在更改定位与海外地区…" : "正在更改定位…",
                detail: "请完成系统授权。",
                tone: .busy
            ))
            let recordBefore = self.defaults.dictionary(forKey: "lastOperation")
            self.defaults.set(OperationResult.started(action, previous: recordBefore), forKey: "lastOperation")
            DispatchQueue.global(qos: .userInitiated).async {
                let run: HelperRun
                do {
                    let (status, text) = try PrivilegedAction.run(
                        action,
                        lat: point.lat,
                        lon: point.lon,
                        countryAction: countryAction
                    )
                    run = HelperRun(status: status, text: text)
                } catch {
                    // Thrown only before the authorization is asked for.
                    run = .notStarted(LocationUILogic.cleanPrivilegedError(error.localizedDescription))
                }
                DispatchQueue.main.async {
                    guard case .finished(let outcome) = run else {
                        return self.operationStopped(run, action: action, recordBefore: recordBefore)
                    }
                    if outcome.baseAction == "applied" {
                        self.savedPlaces = LocationUILogic.mergeSavedPlace(self.savedPlaces, inserting: point)
                        self.persistSavedPlaces()
                        self.renderSavedPlacesUI()
                    }

                    var restoredLocaleText: String?
                    var restoredLocaleNote = ""
                    if RegionRestorePolicy.shouldRestoreRegion(
                        action: action,
                        baseAction: outcome.baseAction,
                        countryRestoreRequested: countryAction == .restore,
                        country: outcome.country
                    ) {
                        (restoredLocaleText, restoredLocaleNote) = self.restoreSystemRegion()
                    }
                    let lockedWithoutBackup = countryAction == .restore && outcome.country == .none && !SystemActions.isPreview
                        && RegionDiagnosticsReader.countryFile().locked

                    var notes = OperationResult.Notes()
                    notes.region = restoredLocaleNote
                    notes.regionChanged = restoredLocaleText != nil
                    if lockedWithoutBackup { notes.locked = "。注意：国家码文件仍被锁定，但没有本 App 的备份，因此没有还原" }
                    if shouldSwitchLocale, outcome.baseAction == "applied", case .applied(let appliedCC) = outcome.country {
                        let switched = SystemLocaleSwitcher.switchRegion(to: appliedCC, defaults: self.defaults)
                        notes.region = switched.map { "，系统地区已设为 \($0.updated)（保留中文）" } ?? "，但系统地区没有切换成功（可在环境诊断中重试）"
                        notes.regionChanged = switched != nil
                    }

                    let request: OperationResult.CountryRequest
                    switch countryAction {
                    case .apply(let code): request = .apply(code)
                    case .keep: request = .keep
                    case .restore: request = .restore
                    }
                    if let record = OperationResult.record(
                        outcome, request: request, lockedWithoutBackup: lockedWithoutBackup, previous: recordBefore
                    ) {
                        var last = point.toDictionary()
                        last["date"] = ISO8601DateFormatter().string(from: Date())
                        last["osVersion"] = ProcessInfo.processInfo.operatingSystemVersionString
                        // An unconfirmed restore keeps the place and date of the operation it was meant to undo.
                        self.defaults.set(last.merging(record) { $1 }, forKey: "lastOperation")
                    } else {
                        self.defaults.removeObject(forKey: "lastOperation")
                    }

                    let finish: (String) -> Void = { cacheNote in
                        notes.cache = cacheNote
                        self.setBusy(false)
                        self.refreshDiagnosticsButtonBadge()
                        if SystemActions.isPreview {
                            self.showResult(StatusMessage(
                                title: action == "restore" ? "预览：模拟恢复成功" : "预览：模拟应用成功",
                                detail: "没有修改这台 Mac 的定位或国家码，不需要重启。",
                                tone: .success
                            ))
                            return
                        }
                        let summary = OperationResult.summary(outcome, notes: notes)
                        let pending = PendingRestart.update(self.pendingRestart(), after: outcome, regionChanged: notes.regionChanged)
                        self.defaults.set(PendingRestart.stored(pending, date: Date()), forKey: "pendingRestart")
                        self.setRestartRecommended(summary.needsRestart)
                        self.showResult(self.addingDriftNote(StatusMessage(
                            title: summary.status.title,
                            detail: summary.status.detail + (summary.needsRestart ? "" : PendingRestart.note(pending)),
                            tone: summary.status.tone
                        )))
                        self.driftState = .matching
                        self.updateDriftMonitor()
                    }

                    let shouldClearGeoCache: Bool
                    switch outcome.country {
                    case .applied, .restored:
                        shouldClearGeoCache = true
                    default:
                        shouldClearGeoCache = (outcome.baseAction == "restored")
                    }
                    if shouldClearGeoCache {
                        self.setStatus(StatusMessage(title: "正在清理地图缓存并刷新地理服务…", detail: "即将完成。", tone: .busy))
                        self.clearGeoServicesCacheAsync(terminateMaps: true) { cleanup in finish(cleanup.note) }
                    } else {
                        finish("")
                    }
                }
            }
        }
    }

    /// Every run without a result ends here, so that the record, the buttons and the drift alert always agree.
    private func operationStopped(_ run: HelperRun, action: String, recordBefore: [String: Any]?) {
        defaults.set(OperationResult.stopped(run, action: action, previous: recordBefore), forKey: "lastOperation")
        setBusy(false)
        switch run {
        case .notStarted(nil), .finished:
            setStatus(StatusMessage(title: "已取消", detail: "此次没有更改系统定位设置。", tone: .neutral))
        case .notStarted(let message?), .failed(let message):
            // The system region needs no helper, so a restore puts it back on its own.
            let region = action == "restore" ? restoreSystemRegion().note : ""
            setRestartRecommended(false)
            showResult(addingDriftNote(StatusMessage(title: "操作未完成", detail: OperationResult.adding(region, to: message), tone: .error)))
        }
        updateDriftMonitor()
        refreshDiagnosticsButtonBadge()
    }
}

/// One deleted place. Each has its own undo entry, so the button in the message never undoes unrelated typing.
final class DeletionUndo {
    let place: SavedPlace
    let index: Int
    init(place: SavedPlace, index: Int) {
        self.place = place
        self.index = index
    }
}

/// Reads the current system location once and reports nil when access is refused or nothing arrives.
final class OneShotLocationProbe: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var operation: PostRestartCheck.Operation?
    private var earliest = Date()
    private var latest: CLLocation?
    private var completion: ((CLLocation?) -> Void)?

    func start(for operation: PostRestartCheck.Operation, completion: @escaping (CLLocation?) -> Void) {
        self.operation = operation
        // A location cached from before the change would say nothing about the current state.
        earliest = max(Date().addingTimeInterval(-60), operation.date)
        self.completion = completion
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        manager.delegate = self // reports the current authorization right away
        // Long enough for the user to answer the permission dialog.
        DispatchQueue.main.asyncAfter(deadline: .now() + 45) { [weak self] in self?.finish() }
    }

    func cancel() {
        completion = nil
        manager.stopUpdatingLocation()
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard completion != nil else { return }
        switch manager.authorizationStatus {
        case .notDetermined: manager.requestWhenInUseAuthorization()
        case .denied, .restricted: finish()
        default: manager.startUpdatingLocation()
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard completion != nil, let operation,
              let location = locations.last(where: { $0.horizontalAccuracy >= 0 && $0.timestamp >= earliest }) else { return }
        let isFirst = latest == nil
        latest = location
        if PostRestartCheck.isNear(operation.point, lat: location.coordinate.latitude, lon: location.coordinate.longitude) {
            finish()
        } else if isFirst {
            // A service that has just started may need a moment, so one reading elsewhere is not the verdict.
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in self?.finish() }
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        if (error as? CLError)?.code == .locationUnknown { return }
        finish()
    }

    private func finish() {
        manager.stopUpdatingLocation()
        let done = completion
        completion = nil
        done?(latest)
    }
}

private extension NSView {
    func frameIn(_ ancestor: NSView) -> NSRect {
        convert(bounds, to: ancestor)
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
