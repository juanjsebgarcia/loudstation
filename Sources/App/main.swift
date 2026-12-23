import AppKit
import CoreAudio
import CoreGraphics
import Foundation
import UserNotifications

// LoudStation: menu bar front end to Sources/Core. Checks every display's audio on display, wake
// and output changes (and the watched display on a timer); fixes only the display with the
// user's monitor speakers automatically, because cycling one display can knock out another
// display's audio link (see docs/). Every user-facing string goes through L(); log lines stay
// in English.

let bundleID = Bundle.main.bundleIdentifier ?? "io.github.juanjsebgarcia.loudstation"
let launchAgentURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/LaunchAgents/\(bundleID).plist")

enum PanelHealth {
    case checking
    case working
    case noSound
    case unknown
}

struct PanelState {
    let output: DisplayAudioOutput
    var health: PanelHealth
    var lastProbe: Date?
}

enum Tone: String {
    case green, orange, red, blue, grey

    var color: NSColor {
        switch self {
        case .green: return .systemGreen
        case .orange: return .systemOrange
        case .red: return .systemRed
        case .blue: return .systemBlue
        case .grey: return .secondaryLabelColor
        }
    }
}

final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    private var statusItem: NSStatusItem?
    private let menu = NSMenu()
    private let work = DispatchQueue(label: "loudstation.work")
    private let defaults = UserDefaults.standard

    private var panels: [PanelState] = []
    private var soundOutputUID: String?
    private var manualRoute = ManualRoute()
    private var busy = false
    private var fixingUID: String?
    private var quitAfterFix = false
    private var note: String?
    private var lastLoggedNote: String?
    private var lastCheck: Date?
    private var timer: Timer?
    private var pending: DispatchWorkItem?
    // When the current burst of display events began; cleared when a check starts.
    private var burstStarted: Date?
    private var recheck: DispatchWorkItem?
    // When automatic fixing may act: settling, confirmation, rate limits and give-ups (Core).
    private var policy = AutoFixPolicy(now: Date())
    private var deferredUID: String?
    private var displaysAsleep = false
    private var sessionActive = true
    private var recoveryAttempts = 0
    private var strandedRetryPending = false
    private var fixIsAutomatic = false
    // Our own fix reconfigures displays and moves outputs; those events are ignored for a moment.
    private var ignoreEventsUntil = Date.distantPast
    private var recheckWhenDone = false
    private var lastTopology = ""
    private var glyphs: [Tone: NSImage] = [:]
    private var lastRendered = ""
    private var updateTimer: Timer?
    private var aboutWindow: NSWindow?
    private var helpWindow: NSWindow?
    private var checkingForUpdates = false
    private var updateFailureLogged = false
    // Ephemeral: no cookies, no cache and no credentials are kept between update checks.
    private let updateSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForResource = 30
        return URLSession(configuration: configuration)
    }()

    // A healthy probe gets callbacks within milliseconds; a stuck one blocks ~10s regardless.
    private let probeSeconds = 1.0
    // How soon after a display event to check. Checking early is harmless: fixing still waits
    // for the policy's settle time and for two silent verdicts.
    private let probeAfterEvent = 5.0
    private let longestEventDelay = 10.0
    private let deferralRecheck = 30.0

    private lazy var routing = RoutingPolicy(
        enabled: defaults.bool(forKey: "automaticAudioRouting"),
        savedFallback: defaults.stringArray(forKey: "playbackFallback")
    ) {
        didSet {
            if routing.savedFallback != oldValue.savedFallback {
                defaults.set(routing.savedFallback, forKey: "playbackFallback")
            }
        }
    }

    private var autoFix: Bool {
        get { defaults.bool(forKey: "autoFix") }
        set { defaults.set(newValue, forKey: "autoFix") }
    }

    // On: automatic fixing waits while any app uses a microphone. Off by default, since silent
    // monitor speakers already spoil a call through them, and dictation counts as microphone use.
    private var pauseForMicrophone: Bool {
        get { defaults.bool(forKey: "pauseForMicrophone") }
        set { defaults.set(newValue, forKey: "pauseForMicrophone") }
    }

    // Off: the icon follows only the monitor speakers (green or red), never orange for the others.
    private var warnAboutOtherDisplays: Bool {
        get { defaults.bool(forKey: "warnAboutOtherDisplays") }
        set { defaults.set(newValue, forKey: "warnAboutOtherDisplays") }
    }

    private var checkForUpdates: Bool {
        get { defaults.bool(forKey: "checkForUpdates") }
        set { defaults.set(newValue, forKey: "checkForUpdates") }
    }

    // The newest release seen by the last successful check, offered only while it is newer
    // than this copy, so the menu item disappears by itself after updating.
    private var availableRelease: AvailableRelease? {
        guard let version = defaults.string(forKey: "latestVersion").flatMap(ReleaseVersion.init),
              let page = defaults.string(forKey: "latestReleasePage").flatMap(URL.init(string:)),
              isProjectReleasePage(page) else { return nil }
        return newerRelease(AvailableRelease(version: version, pageURL: page), than: toolVersion)
    }

    private var interval: Int {
        get {
            let stored = defaults.integer(forKey: "interval")
            return stored <= 0 ? 0 : max(10, stored)
        }
        set { defaults.set(newValue, forKey: "interval") }
    }

    // nil means "follow the sound output".
    private var pinnedUID: String? {
        get { defaults.string(forKey: "watchedUID") }
        set { defaults.set(newValue, forKey: "watchedUID") }
    }

    private var watchedUID: String? { pinnedUID ?? soundOutputUID }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if runningAsRoot {
            NSApp.terminate(nil)
            return
        }
        takeOverFromStaleCopies(since: Date())
    }

    private func otherCopies() -> [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && !$0.isTerminated }
    }

    // Only one copy runs. A newly opened copy asks stale copies (an older version still running
    // after an update) to quit and starts once they have gone; their quit waits for a fix in
    // progress. Once it has asked, it waits for as long as that takes, since giving up could
    // leave no copy running at all. If another current copy started first, the newcomer quits.
    private func takeOverFromStaleCopies(since: Date, asked: Date? = nil, loggedWait: Bool = false) {
        let me = NSRunningApplication.current
        let myStart = processStartTime(me.processIdentifier)
        let others = otherCopies()
        let stale = others.filter { other in
            let executable = other.executableURL?.resolvingSymlinksInPath()
            let modified = executable.flatMap { (try? FileManager.default.attributesOfItem(atPath: $0.path))?[.modificationDate] as? Date }
            let diskVersion = other.bundleURL.flatMap { Bundle(url: $0) }?.infoDictionary?["CFBundleShortVersionString"] as? String
            return isStaleCopy(executableModified: modified, launched: processStartTime(other.processIdentifier),
                               diskVersion: diskVersion, ownVersion: toolVersion)
        }
        let current = others.filter { other in !stale.contains { $0.processIdentifier == other.processIdentifier } }
        if current.contains(where: { startedFirst((processStartTime($0.processIdentifier), $0.processIdentifier), before: (myStart, me.processIdentifier)) }) {
            NSApp.terminate(nil)
            return
        }
        guard !stale.isEmpty else {
            start()
            return
        }
        // The request is repeated every 5 s in case one is lost; a copy finishing a fix just
        // keeps waiting for it.
        var lastAsked = asked
        if asked == nil || Date().timeIntervalSince(asked!) >= 5 {
            if asked == nil { say("Asking the running \(appName) to quit so this version (\(toolVersion)) can take over.", echo: false) }
            stale.forEach { $0.terminate() }
            lastAsked = Date()
        }
        var logged = loggedWait
        if !logged, Date().timeIntervalSince(since) > 30 {
            say("Still waiting for the older \(appName) to quit.", echo: false)
            logged = true
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.takeOverFromStaleCopies(since: since, asked: lastAsked, loggedWait: logged) }
    }

    private func start() {
        defaults.register(defaults: ["autoFix": true, "checkForUpdates": true, "interval": 60, "pauseForMicrophone": false, "warnAboutOtherDisplays": true])
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem?.menu = menu
        UNUserNotificationCenter.current().delegate = self
        render()
        if !defaults.bool(forKey: "launchAtLoginConfigured") {
            setLaunchAtLogin(true)
            defaults.set(true, forKey: "launchAtLoginConfigured")
        } else {
            repairLaunchAgent()
        }
        if !defaults.bool(forKey: "welcomed") { welcome() }
        observeEvents()
        lastTopology = topology()
        rescheduleTimer()
        startUpdateChecks()
        say("\(appName) \(toolVersion) started (auto-fix \(autoFix ? "on" : "off"), every \(interval)s).", echo: false)
        recoverStranded()
        // Fill the menu with every display straight away, then check them all at once. Automatic
        // fixing still waits for the policy's settle time, since displays may still be coming up at login.
        check(reason: "launch", manual: false)
    }

    // A fix switches a screen off for a few seconds; quitting then would leave it off until
    // logout, so quitting waits for the fix to finish.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard fixingUID != nil else { return .terminateNow }
        quitAfterFix = true
        note = L("note.quitting")
        render()
        return .terminateLater
    }

    private func welcome() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = L("welcome.title", appName)
        alert.informativeText = L("welcome.body")
        alert.addButton(withTitle: L("welcome.fix_automatically"))
        alert.addButton(withTitle: L("welcome.status_only"))
        autoFix = alert.runModal() == .alertFirstButtonReturn
        defaults.set(true, forKey: "welcomed")
        say("Welcome answered: auto-fix \(autoFix ? "on" : "off").", echo: false)
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            say("Notifications \(granted ? "allowed" : "not allowed").", echo: false)
        }
    }

    // MARK: Icon and menu

    private func overall() -> (tone: Tone, headline: String) {
        if let fixingUID {
            return (.blue, L("headline.fixing", label(for: fixingUID)))
        }
        if panels.isEmpty {
            return (.grey, L("headline.none"))
        }
        let silent = panels.filter { $0.health == .noSound }
        if let watchedUID, silent.contains(where: { $0.output.uid == watchedUID }) {
            return (.red, L("headline.speakers_silent"))
        }
        // Other displays left out of the icon: only the monitor speakers' own state counts.
        if !warnAboutOtherDisplays {
            guard let speakers = panels.first(where: { $0.output.uid == watchedUID }) else {
                return (.green, L("headline.sound_not_on_display"))
            }
            switch speakers.health {
            case .working: return (.green, L("headline.speakers_working"))
            case .checking: return (.grey, L("headline.checking"))
            case .unknown: return (.grey, L("headline.speakers_couldnt_check"))
            case .noSound: return (.red, L("headline.speakers_silent"))
            }
        }
        if !silent.isEmpty {
            return (.orange, L("headline.others_silent", silent.count))
        }
        if panels.contains(where: { $0.health == .checking }) {
            return (.grey, L("headline.checking"))
        }
        if panels.contains(where: { $0.health == .unknown }) {
            return (.grey, L("headline.couldnt_check"))
        }
        return (.green, L("headline.all_working"))
    }

    // Redraws the status item only when its state actually changed.
    private func render() {
        guard let button = statusItem?.button else { return }
        let look = overall()
        let key = "\(look.tone.rawValue)|\(look.headline)"
        guard key != lastRendered else { return }
        lastRendered = key
        button.image = statusGlyph(look.tone)
        button.toolTip = look.headline
        button.setAccessibilityLabel(L("accessibility.status", appName, look.headline))
    }

    // The app icon's mark, drawn for the menu bar: a display outline with a sawtooth wave on its
    // screen, in the colour of the current state. Coordinates follow the icon's 100-unit grid.
    // One image per tone is enough: drawing-handler images resolve dynamic colours when drawn.
    private func statusGlyph(_ tone: Tone) -> NSImage {
        if let cached = glyphs[tone] { return cached }
        let color = tone.color
        let image = NSImage(size: NSSize(width: 21, height: 18), flipped: true) { rect in
            let scale = min(rect.width / 92, rect.height / 80)
            let left = (rect.width - 92 * scale) / 2
            func point(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: left + (x - 4) * scale, y: (y - 10) * scale) }
            color.setStroke()
            color.setFill()
            let screen = NSBezierPath(roundedRect: NSRect(origin: point(12, 20), size: NSSize(width: 76 * scale, height: 50 * scale)),
                                      xRadius: 7 * scale, yRadius: 7 * scale)
            screen.lineWidth = 7 * scale
            screen.stroke()
            NSBezierPath(rect: NSRect(origin: point(44, 70), size: NSSize(width: 12 * scale, height: 9 * scale))).fill()
            NSBezierPath(roundedRect: NSRect(origin: point(30, 79), size: NSSize(width: 40 * scale, height: 6 * scale)),
                         xRadius: 3 * scale, yRadius: 3 * scale).fill()
            let wave = NSBezierPath()
            let teeth: [(CGFloat, CGFloat)] = [(18, 45), (18, 56), (39.33, 34), (39.33, 56), (60.67, 34), (60.67, 56), (82, 34), (82, 45)]
            wave.move(to: point(teeth[0].0, teeth[0].1))
            teeth.dropFirst().forEach { wave.line(to: point($0.0, $0.1)) }
            wave.lineWidth = 7 * scale
            wave.lineCapStyle = .round
            wave.lineJoinStyle = .round
            wave.stroke()
            return true
        }
        image.isTemplate = false
        glyphs[tone] = image
        return image
    }

    private func symbol(_ name: String, _ color: NSColor, size: CGFloat) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: size, weight: .regular)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config)
        image?.isTemplate = false
        return image
    }

    // Local aliases override the connection and position labels, not the Core Audio name.
    private func label(for panelUID: String) -> String {
        guard let panel = panels.first(where: { $0.output.uid == panelUID }) else { return L("display.fallback") }
        if let custom = displayLabel(panel.output.name, uid: panelUID, aliases: displayAliases) { return custom }
        return diagnosticLabel(for: panelUID)
    }

    // Diagnostic logs may be shared publicly. Never include a user-defined alias.
    private func diagnosticLabel(for panelUID: String) -> String {
        guard let panel = panels.first(where: { $0.output.uid == panelUID }) else { return L("display.fallback") }
        let sameName = panels.filter { $0.output.name == panel.output.name }
        if sameName.count == 1 { return panel.output.name }
        let connection = panel.output.transport == "display" ? L("display.connection_generic") : panel.output.transport
        let sameTransport = sameName.filter { $0.output.transport == panel.output.transport }
        if sameTransport.count == 1 { return L("display.with_connection", panel.output.name, connection) }
        let position = (sameTransport.firstIndex { $0.output.uid == panelUID } ?? 0) + 1
        return L("display.with_connection_number", panel.output.name, connection, position)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let look = overall()
        menu.addItem(info(look.headline))
        if look.tone == .red, let watchedUID { menu.addItem(info(L("headline.speakers_on", label(for: watchedUID)))) }
        if let note { menu.addItem(info(note)) }
        if let summary = fixSummary() { menu.addItem(info(summary)) }
        if let release = availableRelease {
            menu.addItem(item(L("menu.update_available", appName, release.version.description), #selector(showAvailableUpdate), enabled: true))
        }
        menu.addItem(.separator())

        // The monitor speakers' display comes first under its own heading, so it is easy to find;
        // the others keep their order below it, so identical monitors never swap places.
        let speakerPanels = panels.filter { $0.output.uid == watchedUID }
        let otherPanels = panels.filter { $0.output.uid != watchedUID }
        let sections: [(heading: String?, panels: [PanelState])] = speakerPanels.isEmpty
            ? [(nil, panels)]
            : [(L("menu.section.speakers"), speakerPanels), (L("menu.section.other_displays"), otherPanels)]
        for section in sections where !section.panels.isEmpty {
            if let heading = section.heading { menu.addItem(sectionHeading(heading)) }
            for panel in section.panels {
                let panelUID = panel.output.uid
                let isWatched = panelUID == watchedUID
                var tags: [String] = []
                if isWatched { tags.append(L("row.tag.speakers")) }
                if panelUID == soundOutputUID && pinnedUID != nil { tags.append(L("row.tag.sound_output")) }
                let look: (word: String, symbol: String, color: NSColor) = {
                    if fixingUID == panelUID { return (L("status.fixing"), "arrow.triangle.2.circlepath", .systemBlue) }
                    switch panel.health {
                    case .working: return (L("status.working"), "checkmark.circle.fill", .systemGreen)
                    case .noSound: return (L("status.no_sound"), isWatched ? "xmark.circle.fill" : "exclamationmark.circle.fill", isWatched ? .systemRed : .systemOrange)
                    case .checking: return (L("status.checking"), "circle.dotted", .secondaryLabelColor)
                    case .unknown: return (L("status.couldnt_check"), "questionmark.circle.fill", .secondaryLabelColor)
                    }
                }()
                let title = tags.isEmpty
                    ? L("row.plain", label(for: panelUID), look.word)
                    : L("row.with_tags", label(for: panelUID), localizedList(tags), look.word)
                let row = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                row.image = symbol(look.symbol, look.color, size: 12)
                let sub = NSMenu()
                sub.autoenablesItems = false
                let here = item(L("submenu.speakers_here"), #selector(watchDisplay(_:)), enabled: true)
                here.representedObject = panelUID
                here.state = pinnedUID == panelUID ? .on : .off
                sub.addItem(here)
                let rename = item(L("submenu.rename"), #selector(renameDisplay(_:)), enabled: true)
                rename.representedObject = panelUID
                sub.addItem(rename)
                let fix = item(isWatched ? L("submenu.fix_now") : L("submenu.fix_now_confirm"), #selector(fixDisplay(_:)), enabled: !busy)
                fix.representedObject = panelUID
                sub.addItem(fix)
                sub.addItem(info(L("submenu.hint_blackout")))
                if !isWatched { sub.addItem(info(L("submenu.hint_others"))) }
                if let counts = stats(for: panelUID) { sub.addItem(info(counts)) }
                if let lastProbe = panel.lastProbe { sub.addItem(info(L("submenu.checked", relativeTime(lastProbe)))) }
                row.submenu = sub
                menu.addItem(row)
            }
        }
        menu.addItem(.separator())

        menu.addItem(item(L("menu.check_now"), #selector(checkNow), key: "r", enabled: !busy))
        let follow = item(L("menu.follow_sound_output"), #selector(followSoundOutput), enabled: true)
        follow.state = pinnedUID == nil ? .on : .off
        menu.addItem(follow)
        let auto = item(L("menu.fix_automatically"), #selector(toggleAutoFix), enabled: true)
        auto.state = autoFix ? .on : .off
        menu.addItem(auto)
        let microphone = item(L("menu.pause_for_microphone"), #selector(togglePauseForMicrophone), enabled: true)
        microphone.state = pauseForMicrophone ? .on : .off
        menu.addItem(microphone)
        let warn = item(L("menu.warn_other_displays"), #selector(toggleWarnAboutOtherDisplays), enabled: true)
        warn.state = warnAboutOtherDisplays ? .on : .off
        menu.addItem(warn)
        let every = NSMenuItem(title: L("menu.check_every"), action: nil, keyEquivalent: "")
        let choices = NSMenu()
        choices.autoenablesItems = false
        for seconds in [10, 20, 60, 0] {
            let title = seconds == 0 ? L("menu.interval.events_only") : (seconds == 60 ? L("menu.interval.minute") : L("menu.interval.seconds", seconds))
            let choice = item(title, #selector(chooseInterval(_:)), enabled: true)
            choice.tag = seconds
            choice.state = interval == seconds ? .on : .off
            choices.addItem(choice)
        }
        every.submenu = choices
        menu.addItem(every)
        let login = item(L("menu.open_at_login"), #selector(toggleLaunchAtLogin), enabled: true)
        login.state = FileManager.default.fileExists(atPath: launchAgentURL.path) ? .on : .off
        menu.addItem(login)
        menu.addItem(.separator())
        if let lastCheck { menu.addItem(info(L("menu.last_checked", relativeTime(lastCheck)))) }
        // The two update items sit together.
        menu.addItem(item(L("menu.check_updates"), #selector(checkForUpdatesNow), enabled: !checkingForUpdates))
        let updates = item(L("menu.check_updates_automatically"), #selector(toggleUpdateChecks), enabled: true)
        updates.state = checkForUpdates ? .on : .off
        menu.addItem(updates)
        menu.addItem(item(L("menu.show_log"), #selector(openLog), key: "l", enabled: true))
        menu.addItem(.separator())
        menu.addItem(item(L("menu.help", appName), #selector(showHelp), key: "?", enabled: true))
        menu.addItem(item(L("menu.about", appName), #selector(showAbout), enabled: true))
        menu.addItem(item(fixingUID == nil ? L("menu.quit", appName) : L("menu.quit_after_fix"), #selector(quit), key: "q", enabled: true))
    }

    // macOS 14's section header, or a plain disabled line before it.
    private func sectionHeading(_ title: String) -> NSMenuItem {
        if #available(macOS 14, *) { return NSMenuItem.sectionHeader(title: title) }
        return info(title)
    }

    private func info(_ title: String) -> NSMenuItem {
        let entry = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        entry.isEnabled = false
        return entry
    }

    private func item(_ title: String, _ action: Selector, key: String = "", enabled: Bool) -> NSMenuItem {
        let entry = NSMenuItem(title: title, action: action, keyEquivalent: key)
        entry.target = self
        entry.isEnabled = enabled
        return entry
    }

    // MARK: Fault counts

    private func record(_ panelUID: String, fixed: Bool) {
        var all = defaults.dictionary(forKey: "stats") ?? [:]
        var entry = all[panelUID] as? [String: Any] ?? [:]
        if fixed {
            entry["fixed"] = (entry["fixed"] as? Int ?? 0) + 1
            entry["lastFixed"] = Date()
        } else {
            entry["noSound"] = (entry["noSound"] as? Int ?? 0) + 1
        }
        all[panelUID] = entry
        defaults.set(all, forKey: "stats")
    }

    private func stats(for panelUID: String) -> String? {
        guard let entry = defaults.dictionary(forKey: "stats")?[panelUID] as? [String: Any] else { return nil }
        let silent = entry["noSound"] as? Int ?? 0
        let fixed = entry["fixed"] as? Int ?? 0
        guard silent + fixed > 0 else { return nil }
        return L("submenu.counts", silent, fixed)
    }

    private func fixSummary() -> String? {
        let entries = (defaults.dictionary(forKey: "stats") ?? [:]).values.compactMap { $0 as? [String: Any] }
        let fixed = entries.reduce(0) { $0 + ($1["fixed"] as? Int ?? 0) }
        guard fixed > 0, let last = entries.compactMap({ $0["lastFixed"] as? Date }).max() else { return nil }
        return L("menu.fix_summary", fixed, relativeTime(last))
    }

    // MARK: Notifications

    private func notify(_ title: String, _ body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list])
    }

    // MARK: Actions

    // Only a deliberate action from the user resets the fix history and lifts a latched pause.
    private func userActed() {
        policy.userActed()
    }

    @objc private func checkNow() {
        userActed()
        check(reason: "manual", manual: true)
    }

    private var displayAliases: [String: String] {
        defaults.dictionary(forKey: "displayAliases") as? [String: String] ?? [:]
    }

    @objc private func renameDisplay(_ sender: NSMenuItem) {
        guard let uid = sender.representedObject as? String else { return }
        let alert = NSAlert()
        alert.messageText = L("submenu.rename")
        alert.informativeText = label(for: uid)
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.stringValue = displayAliases[uid] ?? ""
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.addButton(withTitle: L("update.button.ok"))
        alert.addButton(withTitle: L("confirm.cancel"))
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        var aliases = displayAliases
        let value = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        aliases[uid] = value.isEmpty ? nil : value
        defaults.set(aliases, forKey: "displayAliases")
        render()
    }

    @objc private func watchDisplay(_ sender: NSMenuItem) {
        guard let panelUID = sender.representedObject as? String else { return }
        manualRoute = ManualRoute()
        let alreadySelected = defaultOutputDevice().flatMap(uid(of:)) == panelUID
        pinnedUID = pinnedUID == panelUID && (!routing.enabled || alreadySelected) ? nil : panelUID
        say("Monitor speakers set to \(pinnedUID.map { diagnosticLabel(for: $0) } ?? "follow the sound output").", echo: false)
        // Setting a display as the speaker output also makes it the Mac's sound output, so the
        // menu item does what it says. Going back to following the sound output changes nothing.
        if let pinned = pinnedUID, let dev = device(withUID: pinned), dev != defaultOutputDevice() {
            let switched = setDefaultOutputDevice(dev)
            say(switched ? "Sound output switched to \(diagnosticLabel(for: pinned))." : "Could not switch the sound output to \(diagnosticLabel(for: pinned)).", echo: false)
            if switched { note = L("note.output_switched", label(for: pinned)) }
        }
        if routing.enabled, pinnedUID == panelUID {
            manualRoute.select(panelUID)
            schedule(after: 1, reason: "manual selection")
        }
        render()
    }

    @objc private func followSoundOutput() {
        manualRoute = ManualRoute()
        pinnedUID = nil
        say("Watching the sound output.", echo: false)
        render()
    }

    @objc private func fixDisplay(_ sender: NSMenuItem) {
        guard let panelUID = sender.representedObject as? String else { return }
        if panelUID != watchedUID {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = L("confirm.title", label(for: panelUID))
            alert.informativeText = L("confirm.body", label(for: panelUID))
            alert.addButton(withTitle: L("confirm.fix"))
            alert.addButton(withTitle: L("confirm.cancel"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        guard !busy else {
            note = L("note.busy")
            render()
            return
        }
        userActed()
        fix(panelUID, reason: "manual", automatic: false, confirmFirst: false)
    }

    @objc private func toggleAutoFix() {
        autoFix.toggle()
        say("Auto-fix turned \(autoFix ? "on" : "off").", echo: false)
        if autoFix {
            userActed()
            check(reason: "auto-fix enabled", manual: true)
        } else {
            note = nil
            render()
        }
    }

    @objc private func chooseInterval(_ sender: NSMenuItem) {
        interval = sender.tag
        rescheduleTimer()
    }

    @objc private func toggleLaunchAtLogin() {
        setLaunchAtLogin(!FileManager.default.fileExists(atPath: launchAgentURL.path))
    }

    // Revealed in Finder rather than opened, so a swapped file can never be launched by it.
    @objc private func openLog() { NSWorkspace.shared.activateFileViewerSelecting([logURL]) }

    @objc private func quit() { NSApp.terminate(nil) }

    // MARK: About and help

    // A small About window: the icon, name and version, a line on what the app does, a link to
    // the project, and the copyright from Info.plist, which names the author. Built by hand
    // because the standard panel is cramped and its credits text is tiny.
    @objc private func showAbout() {
        NSApp.activate(ignoringOtherApps: true)
        if let aboutWindow {
            aboutWindow.makeKeyAndOrderFront(nil)
            return
        }
        let icon = NSImageView(image: NSApp.applicationIconImage)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([icon.widthAnchor.constraint(equalToConstant: 128), icon.heightAnchor.constraint(equalToConstant: 128)])
        let name = aboutLine(appName, font: .systemFont(ofSize: 22, weight: .semibold))
        let version = aboutLine(L("about.version", toolVersion), font: .systemFont(ofSize: 13), color: .secondaryLabelColor)
        let tagline = aboutLine(L("about.tagline"), font: .systemFont(ofSize: 13))
        let link = NSButton(title: "", target: self, action: #selector(openProjectPage))
        link.isBordered = false
        link.attributedTitle = NSAttributedString(string: projectPageURL.host! + projectPageURL.path, attributes: [
            .font: NSFont.systemFont(ofSize: 13),
            .foregroundColor: NSColor.linkColor,
        ])
        let copyright = Bundle.main.object(forInfoDictionaryKey: "NSHumanReadableCopyright") as? String ?? ""
        let notice = aboutLine(copyright, font: .systemFont(ofSize: 11), color: .secondaryLabelColor)
        let stack = NSStackView(views: [icon, name, version, tagline, link, notice])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 6
        stack.setCustomSpacing(14, after: icon)
        stack.setCustomSpacing(16, after: version)
        stack.setCustomSpacing(12, after: tagline)
        stack.setCustomSpacing(16, after: link)
        stack.edgeInsets = NSEdgeInsets(top: 28, left: 44, bottom: 24, right: 44)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 400),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        window.contentView = stack
        window.setContentSize(stack.fittingSize)
        window.center()
        window.makeKeyAndOrderFront(nil)
        aboutWindow = window
    }

    // Text in the About window wraps well inside its edges.
    private let aboutTextWidth: CGFloat = 272

    private func aboutLine(_ text: String, font: NSFont, color: NSColor = .labelColor) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = font
        field.textColor = color
        field.alignment = .center
        field.isSelectable = false
        field.preferredMaxLayoutWidth = aboutTextWidth
        field.widthAnchor.constraint(lessThanOrEqualToConstant: aboutTextWidth).isActive = true
        return field
    }

    // A small window explaining what the app does, the icon's colours and each menu item. The
    // item names come from the menu's own strings, so the two can never disagree.
    @objc private func showHelp() {
        NSApp.activate(ignoringOtherApps: true)
        if let helpWindow {
            helpWindow.makeKeyAndOrderFront(nil)
            return
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 600),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = L("help.title", appName)
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 380, height: 300)
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        if let text = scroll.documentView as? NSTextView {
            text.isEditable = false
            text.drawsBackground = false
            text.textContainerInset = NSSize(width: 18, height: 16)
            text.textStorage?.setAttributedString(helpText())
        }
        let button = NSButton(title: L("help.button.project"), target: self, action: #selector(openProjectPage))
        button.bezelStyle = .rounded
        button.keyEquivalent = "\r"
        button.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(scroll)
        content.addSubview(button)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: content.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            button.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 12),
            button.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            button.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
        ])
        window.contentView = content
        window.center()
        window.makeKeyAndOrderFront(nil)
        helpWindow = window
    }

    private func helpText() -> NSAttributedString {
        let spaced = NSMutableParagraphStyle()
        spaced.paragraphSpacing = 8
        spaced.lineSpacing = 2
        let headed = NSMutableParagraphStyle()
        headed.paragraphSpacingBefore = 10
        headed.paragraphSpacing = 6
        let body: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor, .paragraphStyle: spaced]
        let tight = NSMutableParagraphStyle()
        tight.paragraphSpacing = 1
        var name = body
        name[.font] = NSFont.boldSystemFont(ofSize: 13)
        name[.paragraphStyle] = tight
        var code = body
        code[.font] = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let heading: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: 15), .foregroundColor: NSColor.labelColor, .paragraphStyle: headed]
        let result = NSMutableAttributedString()
        let add = { (text: String, attributes: [NSAttributedString.Key: Any]) in
            result.append(NSAttributedString(string: text, attributes: attributes))
        }

        add(L("help.what.heading") + "\n", heading)
        add(L("help.what.body", appName) + "\n", body)

        add(L("help.how.heading") + "\n", heading)
        add(L("help.how.body") + "\n", body)

        add(L("help.icon.heading") + "\n", heading)
        let colours: [(Tone, String)] = [
            (.green, L("help.icon.green")), (.orange, L("help.icon.orange", L("menu.warn_other_displays"))),
            (.red, L("help.icon.red")), (.blue, L("help.icon.blue")), (.grey, L("help.icon.grey")),
        ]
        for (tone, text) in colours {
            var dot = body
            dot[.foregroundColor] = tone.color
            add("●  ", dot)
            add(text + "\n", body)
        }

        add(L("help.menu.heading") + "\n", heading)
        let items: [(String, String)] = [
            (L("menu.section.speakers"), L("help.item.speakers")),
            (L("menu.section.other_displays"), L("help.item.others", L("submenu.speakers_here"))),
            (L("menu.check_now"), L("help.item.check_now")),
            (L("menu.follow_sound_output"), L("help.item.follow")),
            (L("menu.fix_automatically"), L("help.item.fix_automatically")),
            (L("menu.pause_for_microphone"), L("help.item.pause_for_microphone")),
            (L("menu.warn_other_displays"), L("help.item.warn_other_displays")),
            (L("menu.check_every"), L("help.item.check_every")),
            (L("menu.open_at_login"), L("help.item.open_at_login", appName)),
            (L("menu.check_updates"), L("help.item.check_updates")),
            (L("menu.check_updates_automatically"), L("help.item.check_updates_automatically")),
            (L("menu.show_log"), L("help.item.show_log")),
        ]
        for (title, explanation) in items {
            add(title + "\n", name)
            add(explanation + "\n", body)
        }

        add(L("help.terminal.heading") + "\n", heading)
        // Backticked commands are shown in a monospaced font, without the backticks.
        for (index, part) in (L("help.terminal.body", commandName, "\(commandName) fix", "\(commandName) --help") + "\n").components(separatedBy: "`").enumerated() {
            add(part, index.isMultiple(of: 2) ? body : code)
        }
        add(L("help.more"), body)
        return result
    }

    @objc private func openProjectPage() { NSWorkspace.shared.open(projectPageURL) }

    // MARK: Updates

    // The first check waits a minute or so after launch, so a login does not start with network
    // traffic; after that an hourly tick asks the schedule whether a day has passed.
    private func startUpdateChecks() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 45 + Double.random(in: 0...45)) { [weak self] in self?.checkForUpdatesIfDue() }
        let next = Timer(timeInterval: 3600, repeats: true) { [weak self] _ in self?.checkForUpdatesIfDue() }
        next.tolerance = 600
        RunLoop.main.add(next, forMode: .common)
        updateTimer = next
    }

    private func checkForUpdatesIfDue() {
        guard checkForUpdates, sessionActive,
              UpdateSchedule().isDue(lastChecked: defaults.object(forKey: "lastUpdateCheck") as? Date, now: Date()) else { return }
        fetchLatestRelease(manual: false)
    }

    @objc private func checkForUpdatesNow() {
        fetchLatestRelease(manual: true)
    }

    @objc private func togglePauseForMicrophone() {
        pauseForMicrophone.toggle()
        say("Pausing fixes while a microphone is in use turned \(pauseForMicrophone ? "on" : "off").", echo: false)
        // A fix held for the microphone goes ahead at the next confirming check.
        if !pauseForMicrophone, deferredUID != nil { scheduleRecheck(after: 0.5) }
        render()
    }

    @objc private func toggleWarnAboutOtherDisplays() {
        warnAboutOtherDisplays.toggle()
        say("Warnings about other displays turned \(warnAboutOtherDisplays ? "on" : "off").", echo: false)
        render()
    }

    @objc private func toggleUpdateChecks() {
        checkForUpdates.toggle()
        say("Automatic update checks turned \(checkForUpdates ? "on" : "off").", echo: false)
        if checkForUpdates { checkForUpdatesIfDue() }
    }

    // One unauthenticated GET of the public "latest release" endpoint. GitHub sees the IP
    // address, the app's version and standard headers; the language is fixed to English.
    private func fetchLatestRelease(manual: Bool) {
        guard !checkingForUpdates else { return }
        checkingForUpdates = true
        var request = URLRequest(url: latestReleaseURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("\(appName)/\(toolVersion)", forHTTPHeaderField: "User-Agent")
        // Fixed, so the user's language list is not sent along with the request.
        request.setValue("en", forHTTPHeaderField: "Accept-Language")
        request.httpShouldHandleCookies = false
        updateSession.dataTask(with: request) { data, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode
            // 404 means the project has no published release yet, which is not a failure.
            let answered = status == 200 || status == 404
            let release = status == 200 ? data.flatMap(parseLatestRelease) : nil
            let problem: String?
            if let error {
                problem = error.localizedDescription
            } else if !answered {
                problem = "HTTP \(status ?? 0)"
            } else if status == 200 && release == nil {
                problem = "the latest release could not be read"
            } else {
                problem = nil
            }
            DispatchQueue.main.async { self.finishUpdateCheck(release: release, problem: problem, manual: manual) }
        }.resume()
    }

    private func finishUpdateCheck(release: AvailableRelease?, problem: String?, manual: Bool) {
        checkingForUpdates = false
        if let problem {
            // Offline Macs retry hourly; the failure is logged once until a check succeeds.
            if manual || !updateFailureLogged { say("Update check failed: \(problem).", echo: false) }
            updateFailureLogged = true
            if manual { showUpdateAlert(title: L("update.failed.title"), body: L("update.failed.body")) }
            return
        }
        updateFailureLogged = false
        defaults.set(Date(), forKey: "lastUpdateCheck")
        let newer = newerRelease(release, than: toolVersion)
        if let newer {
            if defaults.string(forKey: "latestVersion") != newer.version.description {
                say("Update available: \(appName) \(newer.version).", echo: false)
            }
            defaults.set(newer.version.description, forKey: "latestVersion")
            defaults.set(newer.pageURL.absoluteString, forKey: "latestReleasePage")
        } else {
            defaults.removeObject(forKey: "latestVersion")
            defaults.removeObject(forKey: "latestReleasePage")
        }
        guard manual else { return }
        if newer != nil {
            showAvailableUpdate()
        } else {
            showUpdateAlert(title: L("update.current.title", appName), body: L("update.current.body", toolVersion))
        }
    }

    private func showUpdateAlert(title: String, body: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = body
        alert.addButton(withTitle: L("update.button.ok"))
        alert.runModal()
    }

    // Says how to update this copy: Homebrew's command, or `make install` for a source build.
    // Nothing is downloaded or run by the app itself.
    @objc private func showAvailableUpdate() {
        guard let release = availableRelease else { return }
        let homebrew = isHomebrewInstall(bundlePath: Bundle.main.bundlePath)
        let command = homebrew ? homebrewUpgradeCommand : sourceUpgradeCommand
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = L("update.available.title", appName, release.version.description)
        alert.informativeText = L(homebrew ? "update.available.body_homebrew" : "update.available.body_source", toolVersion, appName, command)
        if homebrew { alert.addButton(withTitle: L("update.button.copy")) }
        alert.addButton(withTitle: L("update.button.release_notes"))
        alert.addButton(withTitle: L("update.button.later"))
        let answer = alert.runModal()
        if homebrew && answer == .alertFirstButtonReturn {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(command, forType: .string)
        } else if answer == (homebrew ? .alertSecondButtonReturn : .alertFirstButtonReturn) {
            NSWorkspace.shared.open(release.pageURL)
        }
    }

    // MARK: Login item

    // The login item runs this app through a guard that exits successfully when the app is gone
    // (after `brew uninstall`, say), so launchd neither relaunches nor logs failures for ever.
    private func launchAgentArguments() -> [String]? {
        guard let executable = Bundle.main.executablePath.map(stablePath) else { return nil }
        return ["/bin/sh", "-c", "[ -x \"$0\" ] && exec \"$0\"; exit 0", executable]
    }

    // A per-user LaunchAgent: works for an ad-hoc signed app, needs no privileges, and takes
    // effect at the next login. Not loaded now, so it never starts a second copy.
    private func setLaunchAtLogin(_ enabled: Bool) {
        if !enabled {
            try? FileManager.default.removeItem(at: launchAgentURL)
            say("Launch at login turned off.", echo: false)
            return
        }
        guard let arguments = launchAgentArguments() else { return }
        let agent: [String: Any] = [
            "Label": bundleID,
            "ProgramArguments": arguments,
            "RunAtLoad": true,
            "KeepAlive": ["SuccessfulExit": false],
            "ThrottleInterval": 60,
            "LimitLoadToSessionType": "Aqua",
        ]
        do {
            try FileManager.default.createDirectory(at: launchAgentURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try PropertyListSerialization.data(fromPropertyList: agent, format: .xml, options: 0)
            try data.write(to: launchAgentURL, options: .atomic)
            say("Launch at login turned on (\(launchAgentURL.path)).", echo: false)
        } catch {
            say("Could not write the launch agent: \(error.localizedDescription)", echo: false)
        }
    }

    // An existing login item that does not run this copy the expected way (a vanished or
    // versioned Homebrew path, an older format, an edited command) is rewritten.
    private func repairLaunchAgent() {
        guard FileManager.default.fileExists(atPath: launchAgentURL.path),
              let expected = launchAgentArguments() else { return }
        let data = try? Data(contentsOf: launchAgentURL)
        let agent = data.flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }
        let arguments = agent?["ProgramArguments"] as? [String] ?? []
        // Another copy that still exists (Homebrew's or ~/Applications) keeps the login item; only a
        // missing or versioned path, or an older format, is rewritten to this copy.
        let recorded = arguments.last ?? ""
        let oldFormat = arguments.first != expected.first || arguments.count != expected.count || agent?["ThrottleInterval"] == nil
        let broken = !FileManager.default.fileExists(atPath: recorded) || recorded.contains("/Cellar/")
        guard oldFormat || broken else { return }
        say("Login item was \(oldFormat ? "in an older format" : "pointing at a missing or versioned path"); rewriting it.", echo: false)
        setLaunchAtLogin(true)
    }

    // A display a fix left switched off (a crash, a failed re-enable) is switched back on,
    // retrying every 5 seconds for a minute.
    private func recoverStranded() {
        guard fixingUID == nil, !strandedRetryPending, strandedDisplay() != nil else { return }
        work.async {
            let recovered = recoverStrandedDisplay()
            DispatchQueue.main.async {
                guard !recovered else {
                    self.recoveryAttempts = 0
                    return
                }
                self.recoveryAttempts += 1
                self.note = L("note.stranded")
                self.render()
                if self.recoveryAttempts < 12 {
                    self.strandedRetryPending = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                        self.strandedRetryPending = false
                        self.recoverStranded()
                    }
                } else if self.recoveryAttempts == 12 {
                    self.notify(L("notify.stranded.title"), L("notify.stranded.body", appName))
                }
            }
        }
    }

    // MARK: Triggers

    private func observeEvents() {
        let center = NSWorkspace.shared.notificationCenter
        for sleep in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification] {
            center.addObserver(forName: sleep, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                self.displaysAsleep = true
                self.timer?.invalidate()
                self.timer = nil
            }
        }
        for wake in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            center.addObserver(forName: wake, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                self.displaysAsleep = false
                self.policy.displaysMaySettle(now: Date())
                self.rescheduleTimer()
                self.schedule(after: self.probeAfterEvent, reason: "wake")
            }
        }
        // Fast user switching: a session in the background must not probe or touch displays.
        center.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.sessionActive = false
        }
        center.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.sessionActive = true
            self.policy.displaysMaySettle(now: Date())
            self.schedule(after: self.probeAfterEvent, reason: "session active")
        }
        CGDisplayRegisterReconfigurationCallback({ display, flags, context in
            guard !flags.contains(.beginConfigurationFlag), let context else { return }
            let controller = Unmanaged<AppController>.fromOpaque(context).takeUnretainedValue()
            DispatchQueue.main.async { controller.displaysChanged(display: display, flags: flags) }
        }, Unmanaged.passUnretained(self).toOpaque())
        // A display's sound device appearing or going is the event that matters most here.
        var devices = address(kAudioHardwarePropertyDevices)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &devices, DispatchQueue.main) { [weak self] _, _ in
            self?.audioDevicesChanged()
        }
        var addr = address(kAudioHardwarePropertyDefaultOutputDevice)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, DispatchQueue.main) { [weak self] _, _ in
            guard let self, self.fixingUID == nil, Date() >= self.ignoreEventsUntil else { return }
            self.routing.outputChanged(to: defaultOutputDevice().flatMap(uid(of:)))
            self.schedule(after: 2, reason: "output changed")
        }
    }

    // Which displays and display-audio devices exist; a change means a real replug or new monitor.
    private func topology() -> String {
        onlineDisplays().sorted().map(String.init).joined(separator: ",") + "|" + displayAudioEngineUIDs().sorted().joined(separator: ",")
    }

    // Our own fixes reconfigure displays too; those are ignored. Only a real topology change
    // (a replug, a new monitor) lifts a latched pause and the per-display give-up; mode,
    // arrangement and wake events do not. A change during a check is remembered, not lost.
    private func displaysChanged(display: CGDirectDisplayID, flags: CGDisplayChangeSummaryFlags) {
        guard Date() >= ignoreEventsUntil else { return }
        // During our own fix the reconfiguration is ours; a re-check after it covers a real replug too.
        if fixingUID != nil {
            recheckWhenDone = true
            return
        }
        say("Display \(display) event: \(describeDisplayEvent(flags)).", echo: false)
        // Any display event, not only a replug, means macOS is still arranging screens, so no
        // fix may start until it has been quiet for the settle time.
        policy.displaysMaySettle(now: Date())
        recoverStranded()
        // Mode, position and main-screen changes do not start (or put off) a check; a screen or
        // a display sound device arriving or leaving does.
        let changed = topologyChanged()
        guard changed || isArrivalOrDeparture(flags) else { return }
        scheduleEventCheck()
    }

    private func audioDevicesChanged() {
        guard Date() >= ignoreEventsUntil, fixingUID == nil, topologyChanged() else { return }
        scheduleEventCheck()
    }

    // Notes a real replug or new monitor, which lifts a latched pause and the per-display give-up.
    private func topologyChanged() -> Bool {
        let now = topology()
        guard now != lastTopology else { return false }
        lastTopology = now
        policy.topologyChanged(now: Date())
        say("Display topology changed.", echo: false)
        return true
    }

    // One check per burst of events: each event restarts a short wait, up to a deadline.
    private func scheduleEventCheck() {
        if busy {
            recheckWhenDone = true
            return
        }
        let started = burstStarted ?? Date()
        burstStarted = started
        schedule(after: eventCheckDelay(now: Date(), burstStarted: started, delay: probeAfterEvent, longest: longestEventDelay),
                 reason: "displays changed")
    }

    // Timer ticks re-check only the display with the monitor speakers: the fault starts at link
    // setup, which raises events that re-check everything. Ticks are skipped in Low Power Mode,
    // and the timer stops while the displays sleep.
    private func rescheduleTimer() {
        timer?.invalidate()
        timer = nil
        guard interval > 0, !displaysAsleep else { return }
        let next = Timer(timeInterval: Double(interval), repeats: true) { [weak self] _ in
            guard let self, self.sessionActive, !ProcessInfo.processInfo.isLowPowerModeEnabled else { return }
            self.recoverStranded()
            self.check(reason: "timer", manual: false)
        }
        next.tolerance = Double(interval) * 0.15
        RunLoop.main.add(next, forMode: .common)
        timer = next
    }

    private func schedule(after seconds: Double, reason: String) {
        pending?.cancel()
        let next = DispatchWorkItem { [weak self] in self?.check(reason: reason, manual: false) }
        pending = next
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: next)
    }

    // Re-probes the watched display after a wait, so the next decision rests on a fresh result.
    private func scheduleRecheck(after seconds: Double) {
        recheck?.cancel()
        let next = DispatchWorkItem { [weak self] in self?.check(reason: "confirm", manual: false) }
        recheck = next
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.5, seconds), execute: next)
    }

    // MARK: Checking and fixing

    private func check(reason: String, manual: Bool) {
        guard !busy else {
            // A check that is not a routine tick is remembered and run after the current one.
            if reason != "timer" { recheckWhenDone = true }
            return
        }
        if (displaysAsleep || !sessionActive) && !manual { return }
        burstStarted = nil
        busy = true
        // Capture the request before leaving the main queue. A later selection supersedes it.
        let selection = manualRoute.id
        let route = routing
        let routeTick = route.enabled && reason == "timer" && selection == nil
        let pin = pinnedUID
        let watched = watchedUID
        let skip: Set<String>
        switch reason {
        case _ where selection != nil: skip = []
        case "timer": skip = Set(panels.filter { $0.output.uid != watched || $0.health == .noSound }.map { $0.output.uid })
        case "confirm" where routing.enabled: skip = []
        case "confirm": skip = Set(panels.filter { $0.output.uid != watched }.map { $0.output.uid })
        default: skip = []
        }
        let seconds = probeSeconds
        let before = Dictionary(panels.map { ($0.output.uid, $0.health) }, uniquingKeysWith: { first, _ in first })
        work.async {
            let outputs = displayAudioOutputs()
            let sound = defaultOutputDevice().flatMap { dev in outputs.first { $0.device == dev }?.uid }
            // Listing is instant, so the menu shows every display before any probe finishes.
            DispatchQueue.main.async { self.showOutputs(outputs, sound: sound) }
            let lock = NSLock()
            var results: [String: Bool?] = [:]
            var finishedAt: [String: Date] = [:]

            func checkOutput(_ output: DisplayAudioOutput) {
                let result = probe(output.device, seconds: seconds, log: manual)
                lock.lock()
                results[output.uid] = result
                finishedAt[output.uid] = Date()
                lock.unlock()
                DispatchQueue.main.async { self.showResult(output.uid, result) }
            }

            // Preserve the normal pinned-display check alongside the live output.
            // A confirmation needs every alternative, without serial timeout costs.
            let probed: [DisplayAudioOutput]
            if let sound, selection != nil {
                probed = outputs.filter { $0.uid == sound }
            } else if routeTick, let sound {
                probed = outputs.filter { output in
                    route.awaitingConfirmation || output.uid == sound ||
                        (output.uid == pin && route.shouldProbePin(output.uid, current: sound))
                }
            } else {
                probed = outputs.filter { !skip.contains($0.uid) }
            }
            DispatchQueue.concurrentPerform(iterations: probed.count) { checkOutput(probed[$0]) }
            DispatchQueue.main.async {
                switch self.manualRoute.consume(selection) {
                case .superseded:
                    self.busy = false
                    self.schedule(after: 1, reason: "new selection")
                    return
                case .recover(let uid):
                    if self.routing.enabled, self.sessionActive, !self.displaysAsleep,
                       sound == uid, self.pinnedUID == uid,
                       requestDisplayClockRestart(uid, health: results[uid] ?? nil) {
                        self.busy = false
                        self.schedule(after: 2, reason: "verify manual recovery")
                        return
                    }
                case .none:
                    break
                }
                self.finishCheck(outputs, sound: sound, results: results, finishedAt: finishedAt, before: before, reason: reason)
            }
        }
    }

    // New displays appear as Checking…; displays already known keep their last state.
    private func showOutputs(_ outputs: [DisplayAudioOutput], sound: String?) {
        soundOutputUID = sound
        panels = outputs.map { output in
            panels.first { $0.output.uid == output.uid } ?? PanelState(output: output, health: .checking, lastProbe: nil)
        }
        render()
    }

    private func showResult(_ panelUID: String, _ result: Bool?) {
        guard let index = panels.firstIndex(where: { $0.output.uid == panelUID }) else { return }
        panels[index].health = result == true ? .working : (result == false ? .noSound : .unknown)
        panels[index].lastProbe = Date()
        render()
    }

    private func finishCheck(_ outputs: [DisplayAudioOutput], sound: String?, results: [String: Bool?], finishedAt: [String: Date],
                             before: [String: PanelHealth], reason: String) {
        busy = false
        lastCheck = Date()
        soundOutputUID = sound
        panels = outputs.map { output in
            if let result = results[output.uid] {
                let health: PanelHealth = result == true ? .working : (result == false ? .noSound : .unknown)
                return PanelState(output: output, health: health, lastProbe: Date())
            }
            return panels.first { $0.output.uid == output.uid } ?? PanelState(output: output, health: .checking, lastProbe: nil)
        }
        for panel in panels {
            let panelUID = panel.output.uid
            if let result = results[panelUID] {
                if result == true { policy.observedWorking(panelUID, isWatched: panelUID == watchedUID) }
                if result == false { policy.observedSilent(panelUID, now: finishedAt[panelUID] ?? Date()) }
            }
            guard before[panelUID] != panel.health, panel.health != .checking else { continue }
            let word = panel.health == .working ? "working" : (panel.health == .noSound ? "has no sound" : "could not be checked")
            say("\(diagnosticLabel(for: panelUID)) \(panel.health == .working ? "is " : "")\(word) (\(reason)).", echo: false)
            if panel.health == .noSound { record(panelUID, fixed: false) }
        }
        if let watchedUID, panels.first(where: { $0.output.uid == watchedUID })?.health == .working {
            deferredUID = nil
        }
        note = nil
        if let watchedUID, pinnedUID != nil, !panels.contains(where: { $0.output.uid == watchedUID }) {
            note = L("note.speakers_missing")
        }
        if recheckWhenDone {
            recheckWhenDone = false
            schedule(after: probeAfterEvent, reason: "recheck")
        }
        // A different output may have been selected while the app was closed.
        if let replacement = routing.savedFallback?.last,
           let current = defaultOutputDevice().flatMap(uid(of:)), current != replacement {
            routing.outputChanged(to: current)
        }
        if routing.enabled, sessionActive, !displaysAsleep, outputs.count > 1,
           let sound, let finished = finishedAt[sound], defaultOutputDevice().flatMap(uid(of:)) == sound {
            let decision = routing.observe(selected: sound, health: results[sound] ?? nil, finished: finished,
                                           quietUntil: policy.quietUntil, gap: policy.timing.confirmationGap)
            switch decision {
            case .wait(let deadline):
                scheduleRecheck(after: max(0.5, deadline.timeIntervalSinceNow))
                render()
                return
            case .confirmed:
                // A timer can reach the deadline before the scheduled full check.
                if !results.keys.contains(where: { $0 != sound }) {
                    scheduleRecheck(after: 0.5)
                    render()
                    return
                }
                if let next = fallbackOutput(selected: sound, current: defaultOutputDevice().flatMap(uid(of:)),
                                             candidates: outputs.map(\.uid), results: results),
                   let device = device(withUID: next), defaultOutputDevice().flatMap(uid(of:)) == sound,
                   setDefaultOutputDevice(device) {
                    routing.didSwitch(from: sound, to: next)
                    soundOutputUID = next
                    deferredUID = nil
                    say("Switched playback from silent \(diagnosticLabel(for: sound)) to working \(diagnosticLabel(for: next)).", echo: false)
                    render()
                    return
                }
            case .none:
                break
            }
        }
        considerAutoFix(reason: reason)
        render()
    }

    // Decides whether to fix the monitor speakers' display now, later, or not at all, and says
    // why. The rules live in AutoFixPolicy (Core), where they are unit-tested.
    private func considerAutoFix(reason: String) {
        guard autoFix, !busy, !displaysAsleep, sessionActive, let watchedUID,
              panels.first(where: { $0.output.uid == watchedUID })?.health == .noSound else { return }
        guard routing.allowsRepair(watched: watchedUID, current: defaultOutputDevice().flatMap(uid(of:))) else { return }
        let target = label(for: watchedUID)
        let display = display(forAudioUID: watchedUID)
        let blocker = display.map { cycleBlocker($0) } ?? "its screen cannot be identified"
        let limit = policy.timing.maximumFixesPerWindow
        switch policy.decide(watchedUID, now: Date(), blocker: blocker) {
        case .blocked(.gaveUp):
            setNote(L("note.gave_up"), log: "Auto-fix stopped for \(diagnosticLabel(for: watchedUID)) after \(policy.timing.maximumFailedFixes) failed fixes.")
        case .blocked(.cannotFix(let why)):
            setNote(L("note.cant_autofix"), log: "Cannot fix \(diagnosticLabel(for: watchedUID)) automatically: \(why).")
        case .blocked(.paused(let justPaused)):
            setNote(L("note.paused", limit), log: "Auto-fix paused after \(limit) tries.")
            if justPaused { notify(L("notify.paused.title"), L("notify.paused.body", limit, target)) }
        case .wait(.tooSoon, let seconds):
            setNote(L("note.too_soon"), log: "Auto-fix waiting: the last fix was under a minute ago.")
            scheduleRecheck(after: seconds + 1)
        case .wait(.confirming, let seconds):
            setNote(L("note.confirming"), log: "Waiting to confirm \(diagnosticLabel(for: watchedUID)) is silent before fixing.")
            scheduleRecheck(after: seconds + 0.5)
        case .fix:
            guard let display else { return }
            if let deferral = deferralReason(for: display) {
                switch deferral {
                case .pointer:
                    scheduleRecheck(after: 5)
                case .call, .fullScreen:
                    let inCall = deferral == .call
                    setNote(L(inCall ? "note.waiting_call" : "note.waiting_full_screen"),
                            log: "Auto-fix waiting while \(inCall ? "a microphone is in use" : "something is full screen on it").")
                    if deferredUID != watchedUID {
                        deferredUID = watchedUID
                        notify(L("notify.waiting.title"), L(inCall ? "notify.waiting_call.body" : "notify.waiting_full_screen.body", target))
                    }
                    scheduleRecheck(after: deferralRecheck)
                }
                return
            }
            deferredUID = nil
            fix(watchedUID, reason: "auto, \(reason)", automatic: true, confirmFirst: policy.needsFinalProbe(watchedUID, now: Date()))
        }
    }

    private enum Deferral {
        case call
        case fullScreen
        case pointer
    }

    // A fix blanks the display, so it waits out calls, full-screen use on that display, and a
    // drag in progress.
    private func deferralReason(for display: CGDirectDisplayID) -> Deferral? {
        if NSEvent.pressedMouseButtons != 0 { return .pointer }
        if pauseForMicrophone && microphoneInUse() { return .call }
        if fullScreenWindowCovers(display) { return .fullScreen }
        return nil
    }

    // Shows a localised note and logs its English equivalent once.
    private func setNote(_ text: String, log: String) {
        note = text
        if log != lastLoggedNote {
            lastLoggedNote = log
            say(log, echo: false)
        }
    }

    private func fix(_ panelUID: String, reason: String, automatic: Bool, confirmFirst: Bool) {
        guard !busy, let dev = device(withUID: panelUID) else { return }
        busy = true
        fixingUID = panelUID
        lastLoggedNote = nil
        note = L("note.fixing", label(for: panelUID))
        render()
        policy.fixStarted(now: Date(), automatic: automatic)
        fixIsAutomatic = automatic
        say("Fix of \(diagnosticLabel(for: panelUID)) started (\(reason)).", echo: false)
        let workingOthers = Set(panels.filter { $0.output.uid != panelUID && $0.health == .working }.map { $0.output.uid })
        work.async {
            // An automatic fix whose silent verdict is not fresh probes once more first, so a
            // display that recovered meanwhile is left alone.
            if confirmFirst, probe(dev, seconds: self.probeSeconds, log: false) != false {
                DispatchQueue.main.async { self.cancelFix(panelUID) }
                return
            }
            let outcome = repair(dev, probeSeconds: 2, hold: 3, settle: 4, othersToCheck: workingOthers)
            DispatchQueue.main.async { self.finishFix(panelUID, outcome) }
        }
    }

    private func cancelFix(_ panelUID: String) {
        busy = false
        fixingUID = nil
        policy.fixCancelled(panelUID)
        note = nil
        say("\(diagnosticLabel(for: panelUID)) recovered before the fix; leaving it alone.", echo: false)
        if quitAfterFix {
            NSApp.reply(toApplicationShouldTerminate: true)
            return
        }
        schedule(after: 1, reason: "recovered")
        render()
    }

    private func finishFix(_ panelUID: String, _ outcome: RepairOutcome) {
        let automatic = fixIsAutomatic
        fixIsAutomatic = false
        busy = false
        fixingUID = nil
        ignoreEventsUntil = Date().addingTimeInterval(5)
        let target = label(for: panelUID)
        if let index = panels.firstIndex(where: { $0.output.uid == panelUID }) {
            panels[index].health = outcome.status == .fixed ? .working : .noSound
            panels[index].lastProbe = Date()
        }
        let collateral = outcome.collateral.isEmpty ? nil : localizedList(outcome.collateral)
        switch outcome.status {
        case .fixed:
            record(panelUID, fixed: true)
            note = collateral.map { L("note.collateral", target, $0) }
            if automatic {
                notify(L("notify.fixed.title"), collateral.map { L("notify.fixed.body_collateral", target, $0) } ?? L("notify.fixed.body", target))
            }
        case .stillStuck:
            note = outcome.message
            if automatic { notify(L("notify.still_silent.title"), L("notify.still_silent.body", target)) }
        case .noDisplay, .notAttempted:
            note = outcome.message
        case .cycleFailed:
            note = outcome.message
            recoveryAttempts = 0
            recoverStranded()
        }
        let result: AutoFixPolicy.FixResult
        switch outcome.status {
        case .fixed: result = .fixed
        case .stillStuck, .cycleFailed: result = .stillSilent
        case .noDisplay, .notAttempted: result = .notAttempted
        }
        policy.fixFinished(panelUID, result: result)
        lastTopology = topology()
        render()
        if quitAfterFix {
            NSApp.reply(toApplicationShouldTerminate: true)
            return
        }
        // The cycle may have knocked others out; re-check everything shortly to show it. This also
        // covers a real replug that arrived during the fix.
        recheckWhenDone = false
        schedule(after: 6, reason: "after fix")
    }
}

let application = NSApplication.shared
let controller = AppController()
application.delegate = controller
application.setActivationPolicy(.accessory)
application.run()
