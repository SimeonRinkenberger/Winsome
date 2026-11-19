import Cocoa
import ImageIO

// RedQuitsTile — one of these runs for every open window while "Dock Icon
// per Window" is on. Its only job is to be a Dock tile: it shows the window's
// app icon and title, and when clicked (or picked in ⌘-Tab) asks RedQuits to
// bring that window forward. It has no windows of its own and does nothing
// without RedQuits, which spawns it, keeps its title fresh, and ends it when
// the window closes.

let notificationPrefix = "com.simeonrinkenberger.redquits.tile."

/// Renames this process as LaunchServices (and so the Dock's hover label,
/// ⌘-Tab and the menu bar) sees it. Private API, the same one Java and
/// Chromium use to name their processes; harmless when unavailable.
enum ProcessDisplayName {
    private typealias SetItemFn = @convention(c) (Int32, UnsafeRawPointer?, CFString, CFString, UnsafeMutablePointer<CFDictionary?>?) -> OSStatus
    private typealias CurrentASNFn = @convention(c) () -> UnsafeRawPointer?

    private static let api: (set: SetItemFn, asn: CurrentASNFn, key: CFString)? = {
        let path = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/LaunchServices"
        guard let handle = dlopen(path, RTLD_LAZY),
              let set = dlsym(handle, "_LSSetApplicationInformationItem"),
              let asn = dlsym(handle, "_LSGetCurrentApplicationASN"),
              let key = dlsym(handle, "_kLSDisplayNameKey") else { return nil }
        return (unsafeBitCast(set, to: SetItemFn.self),
                unsafeBitCast(asn, to: CurrentASNFn.self),
                key.assumingMemoryBound(to: CFString.self).pointee)
    }()

    static func set(_ name: String) {
        guard let api, !name.isEmpty else { return }
        _ = api.set(-2, api.asn(), api.key, name as CFString, nil)
    }
}

struct Options {
    var windowID: UInt32 = 0
    var pid: pid_t = 0
    var parent: pid_t = getppid()
    var title = ""
    var appName = "App"
    var profile = ""
    var colorSlot: Int?
    var headline = ""
    var detail = ""
    var active = false
    var renderIconPath = ""
    var iconApp = ""

    static func parse(_ arguments: [String]) -> Options {
        var options = Options()
        var iterator = arguments.dropFirst().makeIterator()
        while let flag = iterator.next() {
            let value = iterator.next() ?? ""
            switch flag {
            case "--window": options.windowID = UInt32(value) ?? 0
            case "--pid": options.pid = pid_t(value) ?? 0
            case "--parent": options.parent = pid_t(value) ?? options.parent
            case "--title": options.title = value
            case "--app": options.appName = value
            case "--profile": options.profile = value
            case "--color": options.colorSlot = Int(value)
            case "--headline": options.headline = value
            case "--detail": options.detail = value
            case "--active": options.active = value == "1"
            case "--render-icon": options.renderIconPath = value
            case "--icon-app": options.iconApp = value
            default: break
            }
        }
        return options
    }
}

/// The Dock tile: a card with the app's icon on top and the window title in
/// large type underneath (dimmed while the window is minimized). With no
/// title, the icon fills the tile.
final class TileView: NSView {
    var icon: NSImage?
    var appName = ""
    var dimmed = false
    var title = "" {
        didSet { display = TileView.trimmed(title, appName: appName) }
    }
    private(set) var display = ""
    var profile = ""
    var colorSlot: Int?
    var headline = ""
    var detail = ""
    var highlighted = false

    /// Deep enough that white text stays readable on every one.
    private static let profileColors: [NSColor] = [
        NSColor(srgbRed: 0.11, green: 0.31, blue: 0.85, alpha: 1), // blue
        NSColor(srgbRed: 0.02, green: 0.47, blue: 0.34, alpha: 1), // green
        NSColor(srgbRed: 0.75, green: 0.07, blue: 0.24, alpha: 1), // red
        NSColor(srgbRed: 0.43, green: 0.16, blue: 0.85, alpha: 1), // violet
        NSColor(srgbRed: 0.71, green: 0.33, blue: 0.04, alpha: 1), // orange
        NSColor(srgbRed: 0.64, green: 0.11, blue: 0.69, alpha: 1), // magenta
        NSColor(srgbRed: 0.28, green: 0.33, blue: 0.41, alpha: 1), // slate
    ]

    /// Browsers and others append the app name to every title ("Page -
    /// Google Chrome - Profile"); the icon already says which app it is.
    static func trimmed(_ title: String, appName: String) -> String {
        guard !appName.isEmpty else { return title }
        for separator in [" - ", " — ", " – "] {
            if let range = title.range(of: separator + appName) {
                let trimmed = title[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return title
    }

    override func draw(_ dirtyRect: NSRect) {
        drawContent()
        guard highlighted else { return }
        // The window you're in gets a bright outline.
        let side = min(bounds.width, bounds.height)
        let outline = NSBezierPath(roundedRect: bounds.insetBy(dx: side * 0.045, dy: side * 0.045),
                                   xRadius: side * 0.18, yRadius: side * 0.18)
        outline.lineWidth = side * 0.05
        NSColor.white.setStroke()
        outline.stroke()
    }

    private func drawContent() {
        let side = min(bounds.width, bounds.height)
        let alpha: CGFloat = dimmed ? 0.45 : 1
        if !headline.isEmpty {
            drawHeadlineCard(side: side, alpha: alpha)
            return
        }
        guard !display.isEmpty else {
            icon?.draw(in: bounds.insetBy(dx: side * 0.04, dy: side * 0.04), from: .zero,
                       operation: .sourceOver, fraction: alpha)
            return
        }
        let card = bounds.insetBy(dx: side * 0.02, dy: side * 0.02)
        NSColor(calibratedWhite: 0.13, alpha: 0.9).setFill()
        NSBezierPath(roundedRect: card, xRadius: side * 0.2, yRadius: side * 0.2).fill()

        let iconSize = side * 0.44
        let iconRect = NSRect(x: (bounds.width - iconSize) / 2, y: bounds.height - side * 0.06 - iconSize,
                              width: iconSize, height: iconSize)
        icon?.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: alpha)

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byTruncatingTail
        paragraph.maximumLineHeight = side * 0.2
        paragraph.minimumLineHeight = side * 0.2
        let text = NSAttributedString(string: display, attributes: [
            .font: NSFont.systemFont(ofSize: side * 0.175, weight: .bold),
            .foregroundColor: NSColor.white.withAlphaComponent(alpha),
            .paragraphStyle: paragraph,
        ])
        let textArea = NSRect(x: side * 0.06, y: side * 0.06, width: bounds.width - side * 0.12, height: side * 0.42)
        let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
        let needed = text.boundingRect(with: textArea.size, options: options)
        let height = min(needed.height, textArea.height)
        text.draw(with: NSRect(x: textArea.minX, y: textArea.midY - height / 2,
                               width: textArea.width, height: height), options: options)
    }

    /// A tile with a short name to show: large enough to read at a small Dock
    /// size. Chrome windows fill the whole card with their profile's color.
    private func drawHeadlineCard(side: CGFloat, alpha: CGFloat) {
        let card = bounds.insetBy(dx: side * 0.02, dy: side * 0.02)
        let colors = TileView.profileColors
        let fill = colorSlot.map { colors[$0 % colors.count].withAlphaComponent(dimmed ? 0.55 : 1) }
            ?? NSColor(calibratedWhite: 0.13, alpha: 0.9)
        fill.setFill()
        NSBezierPath(roundedRect: card, xRadius: side * 0.2, yRadius: side * 0.2).fill()

        let iconSize = side * 0.36
        icon?.draw(in: NSRect(x: (bounds.width - iconSize) / 2, y: bounds.height - side * 0.07 - iconSize,
                              width: iconSize, height: iconSize),
                   from: .zero, operation: .sourceOver, fraction: alpha)

        drawLine(headline, fontSize: side * 0.25, weight: .heavy, color: .white, alpha: alpha,
                 centeredAt: side * (detail.isEmpty ? 0.28 : 0.34), width: side * 0.9)
        if !detail.isEmpty {
            drawLine(detail, fontSize: side * 0.13, weight: .medium, color: .white, alpha: alpha * 0.85,
                     centeredAt: side * 0.12, width: side * 0.84)
        }
    }

    /// Writes the tile, as it looks with no window, as an app icon file. This
    /// is the pinned icon the Dock shows while the profile is closed.
    static func writeIcon(to path: String, options: Options) {
        let sizes = [128, 256, 512, 1024]
        guard let destination = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL,
                                                                "com.apple.icns" as CFString, sizes.count, nil) else { return }
        for size in sizes {
            let view = TileView(frame: NSRect(x: 0, y: 0, width: size, height: size))
            view.icon = NSWorkspace.shared.icon(forFile: options.iconApp)
            view.headline = options.headline
            view.colorSlot = options.colorSlot
            guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
                                             bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                             colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
                  let context = NSGraphicsContext(bitmapImageRep: rep) else { continue }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            view.draw(view.bounds)
            NSGraphicsContext.restoreGraphicsState()
            if let image = rep.cgImage { CGImageDestinationAddImage(destination, image, nil) }
        }
        CGImageDestinationFinalize(destination)
    }

    /// One centered line of text, shrunk to fit if it would overflow.
    private func drawLine(_ string: String, fontSize: CGFloat, weight: NSFont.Weight, color: NSColor,
                          alpha: CGFloat, centeredAt y: CGFloat, width: CGFloat) {
        func attributes(_ size: CGFloat) -> [NSAttributedString.Key: Any] {
            [.font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color.withAlphaComponent(alpha)]
        }
        let natural = (string as NSString).size(withAttributes: attributes(fontSize))
        let size = natural.width > width ? max(fontSize * 0.7, fontSize * width / natural.width) : fontSize
        let text = NSAttributedString(string: string, attributes: attributes(size))
        let height = text.size().height
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byTruncatingTail
        let centered = NSMutableAttributedString(attributedString: text)
        centered.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: centered.length))
        centered.draw(in: NSRect(x: (bounds.width - width) / 2, y: y - height / 2, width: width, height: height))
    }
}

final class TileDelegate: NSObject, NSApplicationDelegate {
    private let options: Options
    private let tileView = TileView()
    private let launchedAt = Date()
    private var minimized = false
    private var lastRaise: CFAbsoluteTime = 0
    private var tabsReply: (titles: [String], selected: Int)?
    private var windowList: [(id: Int, title: String)] = []
    private var currentWindow = 0

    init(options: Options) {
        self.options = options
    }

    private var target: NSRunningApplication? {
        NSRunningApplication(processIdentifier: options.pid)
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Launched as a UI element (so nothing activates on launch), then
        // promoted: this is what makes the Dock tile appear.
        NSApp.setActivationPolicy(.regular)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let icon = target?.icon ?? NSWorkspace.shared.icon(for: .application)
        NSApp.applicationIconImage = icon
        tileView.icon = icon
        tileView.appName = options.appName
        tileView.title = options.title
        tileView.profile = options.profile
        tileView.colorSlot = options.colorSlot
        tileView.headline = options.headline
        tileView.detail = options.detail
        tileView.highlighted = options.active
        NSApp.dockTile.contentView = tileView
        NSApp.dockTile.display()
        updateDisplayName()

        let center = DistributedNotificationCenter.default()
        center.addObserver(self, selector: #selector(handleUpdate(_:)),
                           name: Notification.Name(notificationPrefix + "update"), object: nil)
        center.addObserver(self, selector: #selector(handleQuit(_:)),
                           name: Notification.Name(notificationPrefix + "quit"), object: nil)
        center.addObserver(self, selector: #selector(handleTabs(_:)),
                           name: Notification.Name(notificationPrefix + "tabs"), object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(appTerminated(_:)),
            name: NSWorkspace.didTerminateApplicationNotification, object: nil)

        // Never outlive RedQuits or the window's app.
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [options] _ in
            if kill(options.parent, 0) != 0 && errno == ESRCH { exit(0) }
            if NSRunningApplication(processIdentifier: options.pid) == nil { exit(0) }
        }
    }

    // A click on the tile (or ⌘-Tab to it) activates this process; hand the
    // activation straight on to the window's app and have RedQuits raise the
    // window itself.
    func applicationDidBecomeActive(_ notification: Notification) {
        guard Date().timeIntervalSince(launchedAt) > 1 else { return }
        raiseWindow()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if NSApp.isActive { raiseWindow() }
        return false
    }

    private func raiseWindow() {
        // A Dock click arrives as both an activation and a reopen; act once.
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastRaise > 0.3 else { return }
        lastRaise = now
        post("raise")
        target?.activate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            if NSApp.isActive { NSApp.hide(nil) }
        }
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        if !tileView.profile.isEmpty {
            let newWindow = NSMenuItem(title: "New Window in This Profile", action: #selector(openNewWindow), keyEquivalent: "")
            newWindow.target = self
            menu.addItem(newWindow)
            menu.addItem(.separator())
            let (titles, selected) = fetchTabs()
            if windowList.count > 1 {
                for window in windowList {
                    let item = NSMenuItem(title: TileDelegate.shortened(window.title), action: #selector(selectWindow(_:)), keyEquivalent: "")
                    item.target = self
                    item.tag = window.id
                    item.state = window.id == currentWindow ? .on : .off
                    menu.addItem(item)
                }
                menu.addItem(.separator())
            }
            for (index, title) in titles.prefix(30).enumerated() {
                let item = NSMenuItem(title: TileDelegate.shortened(title), action: #selector(selectTab(_:)), keyEquivalent: "")
                item.target = self
                item.tag = index
                item.representedObject = title
                item.state = index == selected ? .on : .off
                menu.addItem(item)
            }
            if !titles.isEmpty { menu.addItem(.separator()) }
        }
        let toggle = NSMenuItem(title: minimized ? "Restore Window" : "Minimize Window",
                                action: #selector(toggleMinimize), keyEquivalent: "")
        toggle.target = self
        menu.addItem(toggle)
        let close = NSMenuItem(title: "Close Window", action: #selector(closeWindow), keyEquivalent: "")
        close.target = self
        menu.addItem(close)
        return menu
    }

    /// "Quit" on the tile means close this window. Quits that carry a reason
    /// (logout, shutdown, restart) just end the process.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let quitReason: AEKeyword = 0x7768_793F // 'why?', keyAEQuitReason
        if let event = NSAppleEventManager.shared().currentAppleEvent,
           event.attributeDescriptor(forKeyword: quitReason) != nil {
            return .terminateNow
        }
        post("close")
        return .terminateNow
    }

    @objc private func toggleMinimize() {
        post(minimized ? "raise" : "minimize")
    }

    @objc private func closeWindow() {
        post("close")
    }

    @objc private func openNewWindow() {
        post("newWindow")
    }

    @objc private func selectTab(_ sender: NSMenuItem) {
        post("tab", extra: ["index": sender.tag, "target": currentWindow,
                            "tabTitle": sender.representedObject as? String ?? sender.title])
    }

    @objc private func selectWindow(_ sender: NSMenuItem) {
        post("window", extra: ["target": sender.tag])
    }

    private static func shortened(_ title: String) -> String {
        title.count > 60 ? title.prefix(59) + "…" : title
    }

    /// Asks RedQuits for this window's tabs and waits briefly for the answer:
    /// the Dock needs the menu now, and tabs change too often to keep a copy.
    private func fetchTabs() -> (titles: [String], selected: Int) {
        tabsReply = nil
        post("tabs")
        let deadline = Date().addingTimeInterval(0.4)
        while tabsReply == nil, Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return tabsReply ?? ([], -1)
    }

    @objc private func handleTabs(_ notification: Notification) {
        guard let info = notification.userInfo, (info["window"] as? Int) == Int(options.windowID) else { return }
        let titles = info["windowTitles"] as? [String] ?? []
        let ids = info["windowIDs"] as? [Int] ?? []
        windowList = zip(ids, titles).map { (id: $0, title: $1) }
        currentWindow = info["current"] as? Int ?? 0
        tabsReply = (info["titles"] as? [String] ?? [], info["selected"] as? Int ?? -1)
    }

    private func post(_ action: String, extra: [String: Any] = [:]) {
        var info: [String: Any] = ["window": Int(options.windowID), "action": action, "tile": Int(getpid())]
        info.merge(extra) { _, new in new }
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name(notificationPrefix + "action"), object: nil,
            userInfo: info, deliverImmediately: true)
    }

    @objc private func handleUpdate(_ notification: Notification) {
        guard let info = notification.userInfo, (info["window"] as? Int) == Int(options.windowID) else { return }
        if let title = info["title"] as? String { tileView.title = title }
        tileView.profile = info["profile"] as? String ?? ""
        tileView.colorSlot = info["color"] as? Int
        tileView.headline = info["headline"] as? String ?? ""
        tileView.detail = info["detail"] as? String ?? ""
        tileView.highlighted = info["active"] as? Bool ?? false
        if let isMinimized = info["minimized"] as? Bool {
            minimized = isMinimized
            tileView.dimmed = isMinimized
        }
        NSApp.dockTile.display()
        updateDisplayName()
    }

    /// Names this process after its window in LaunchServices. The Dock's hover
    /// label ignores this and uses the bundle's name (see DockTiles.bundleURL).
    private func updateDisplayName() {
        let name = tileView.display.isEmpty ? options.appName : tileView.display
        ProcessDisplayName.set(tileView.profile.isEmpty ? name : "\(tileView.profile) · \(name)")
    }

    @objc private func handleQuit(_ notification: Notification) {
        guard let info = notification.userInfo, (info["window"] as? Int) == Int(options.windowID) else { return }
        exit(0)
    }

    @objc private func appTerminated(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              app.processIdentifier == options.pid else { return }
        exit(0)
    }
}

let options = Options.parse(CommandLine.arguments)
if !options.renderIconPath.isEmpty {
    TileView.writeIcon(to: options.renderIconPath, options: options)
    exit(0)
}
// Launched from a Dock pin with no window behind it: this copy is a launcher.
if options.windowID == 0, let profile = Bundle.main.object(forInfoDictionaryKey: "RQProfile") as? String {
    let redQuits = "com.simeonrinkenberger.redquits"
    if NSRunningApplication.runningApplications(withBundleIdentifier: redQuits).isEmpty,
       let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: redQuits) {
        NSWorkspace.shared.openApplication(at: url, configuration: .init())
        RunLoop.current.run(until: Date().addingTimeInterval(3))
    }
    DistributedNotificationCenter.default().postNotificationName(
        Notification.Name(notificationPrefix + "action"), object: nil,
        userInfo: ["action": "openProfile", "profile": profile], deliverImmediately: true)
    RunLoop.current.run(until: Date().addingTimeInterval(0.2))
    exit(0)
}
guard options.windowID != 0, options.pid != 0 else {
    FileHandle.standardError.write("usage: RedQuitsTile --window <id> --pid <pid> [--parent <pid>] [--title <t>] [--app <name>]\n".data(using: .utf8)!)
    exit(2)
}
let application = NSApplication.shared
let delegate = TileDelegate(options: options)
application.delegate = delegate
application.run()
