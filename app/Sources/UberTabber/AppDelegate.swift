import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let history = History()
    private let server = ExtensionServer()
    private let log = EventLog()
    private let icons = IconStore()
    private let profiles = ProfileStore()
    private let hotKey = HotKey()
    private let switcher = SwitcherPanel()
    private let voice = Voice()
    private var statusItem: NSStatusItem!

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = NSImage(systemSymbolName: "rectangle.stack", accessibilityDescription: "UberTabber")
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self?.log.write(["type": "appActivated", "bundleId": app.bundleIdentifier ?? "", "name": app.localizedName ?? ""])
            self?.history.appActivated(app)
        }
        center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self?.log.write(["type": "appTerminated", "bundleId": app.bundleIdentifier ?? "", "name": app.localizedName ?? ""])
            self?.history.appTerminated(app)
        }

        // Accessibility calls to other apps run on the main thread, which also
        // runs the keyboard event tap. A hung app would otherwise stall every
        // keystroke system-wide for up to the 6 s default.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.25)

        server.onMessage = { [weak self] in self?.handle($0) }
        server.onRejected = { [weak self] origin in
            self?.log.write(["type": "extensionRejected", "origin": origin])
        }
        server.onConnectionChange = { [weak self] connected in
            self?.log.write(["type": connected ? "extensionConnected" : "extensionDisconnected"])
        }
        do {
            try server.start()
        } catch {
            print("Could not start extension server: \(error)")
        }

        center.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self?.history.appLaunched(app)
        }

        history.seed()
        print("UberTabber running. Logging to \(log.url.path)")

        hotKey.onShow = { [weak self] reverse in self?.showSwitcher(reverse: reverse) }
        hotKey.onKey = { [weak self] key in self?.handleKey(key) }
        hotKey.onCommit = { [weak self] in self?.commitSwitcher() }
        hotKey.useCommand = UserDefaults.standard.bool(forKey: Self.useCommandKey)
        hotKey.start()

        switcher.model.onClick = { [weak self] index in
            self?.hotKey.dismiss()
            self?.switcher.model.selected = index
            self?.commitSwitcher()
        }
        voice.onTranscript = { [weak self] text in self?.heard(text) }
        voice.requestPermission()
    }

    // MARK: Switcher

    private func showSwitcher(reverse: Bool) {
        var entries = history.allItems().map(entry)
        // Chrome's New Tab always takes the strip's last tile (after 7 recent
        // items), so there's somewhere to go to make a tab you didn't find.
        let hasNewTab = Self.chromeURL != nil
        if hasNewTab { entries.insert(entry(for: .newTab), at: min(SwitcherModel.stripCount - 1, entries.count)) }
        guard !entries.isEmpty else { return }
        let stripCount = min(entries.count, SwitcherModel.stripCount)
        // Backward starts on the last recent item, not on New Tab.
        let last = max(stripCount - (hasNewTab ? 2 : 1), 0)
        let selected = entries.count < 2 ? 0 : (reverse ? last : 1)
        switcher.open(entries, selected: selected)
        // The strip appears after 0.15 s; the list follows after a further pause.
        scheduleList(after: 0.15 + Self.listDelay)
    }

    /// The list drops down once you pause on the strip (you're looking, not
    /// tabbing); every key press restarts the wait.
    private static let listDelay = 0.5
    private var listTimer: DispatchWorkItem?

    private func scheduleList(after delay: TimeInterval) {
        listTimer?.cancel()
        guard !switcher.model.listVisible else { return }
        let work = DispatchWorkItem { [weak self] in self?.revealList() }
        listTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func handleKey(_ key: HotKey.Key) {
        let model = switcher.model
        switcher.present()
        scheduleList(after: Self.listDelay)
        switch key {
        case .tab(let reverse): move(reverse ? -1 : 1)
        case .left: move(-1)
        case .right: move(1)
        case .down:
            revealList()
            if model.selected < SwitcherModel.stripCount {
                if !model.rows.isEmpty { model.selected = SwitcherModel.stripCount }
            } else {
                move(1)
            }
        case .up:
            if model.selected >= SwitcherModel.stripCount { move(-1) }
        case .escape:
            if model.searching {
                stopSearching()
            } else {
                hotKey.dismiss()
                closeSwitcher()
            }
        case .delete:
            guard model.searching else { break }
            model.query.removeLast()
            if model.searching { model.selected = SwitcherModel.stripCount } else { stopSearching() }
        case .enter:
            hotKey.dismiss()
            commitSwitcher()
        case .close:
            closeSelected()
        case .newTab:
            hotKey.dismiss()
            closeSwitcher()
            switchTo(.newTab)
        case .character(let text):
            revealList()
            hotKey.sticky = true
            model.query += text.lowercased()
            model.selected = SwitcherModel.stripCount  // the best match, first row
        }
    }

    /// Command-W or Command-Q: close the selected tab or window, or quit a
    /// windowless app. The switcher stays open with the item gone.
    private func closeSelected() {
        let model = switcher.model
        guard let entry = model.entry(at: model.selected), entry.item != .newTab else { return }
        switch entry.item {
        case .tab(let id):
            guard let tab = history.tabs[id] else { return }
            server.send(["cmd": "close", "tabId": id, "profile": tab.profile])
        case .window(_, let id):
            history.windows.close(id)
        case .app(let pid):
            // Finder can't really quit; it would just come back.
            guard let app = NSRunningApplication(processIdentifier: pid),
                  app.bundleIdentifier != "com.apple.finder" else { return }
            app.terminate()
        case .newTab:
            return
        }
        let selected = model.selected
        model.all.removeAll { $0.item == entry.item }
        let order = model.selectable
        guard !order.isEmpty else {
            hotKey.dismiss()
            closeSwitcher()
            return
        }
        // Stay in the same slot (the next item slides in), or step back at the end.
        model.selected = order.contains(selected) ? selected : (order.last { $0 < selected } ?? order[0])
    }

    /// Back to browsing: selection returns to the strip.
    private func stopSearching() {
        let model = switcher.model
        model.query = ""
        model.selected = min(1, model.strip.count - 1)
    }

    private func move(_ delta: Int) {
        let model = switcher.model
        let order = model.selectable
        guard !order.isEmpty else { return }
        let position = order.firstIndex(of: model.selected) ?? 0
        // Browsing wraps around; results stop at the ends.
        let next = model.searching
            ? min(max(position + delta, 0), order.count - 1)
            : (position + delta + order.count) % order.count
        model.selected = order[next]
    }

    private func revealList() {
        let model = switcher.model
        guard !model.listVisible else { return }
        model.listVisible = true
        voice.start(hints: model.all.map(\.label))
        model.listening = voice.isListening
    }

    /// Voice highlights the best match wherever it is (or among typed results);
    /// it never switches.
    private func heard(_ text: String) {
        let model = switcher.model
        guard model.listVisible else { return }
        if model.searching {
            if let row = Matcher.best(model.rows, text) { model.selected = SwitcherModel.stripCount + row }
        } else if let index = Matcher.best(model.all, text) {
            // Unfiltered, index i in `all` is tile i or row i - 8, which is selection index i.
            model.selected = index
        }
    }

    private func closeSwitcher() {
        listTimer?.cancel()
        voice.stop()
        switcher.model.listening = false
        switcher.hide()
    }

    private func commitSwitcher() {
        let chosen = switcher.model.entry(at: switcher.model.selected)
        closeSwitcher()
        if let chosen { switchTo(chosen.item) }
    }

    private func entry(for item: HistoryItem) -> Entry {
        switch item {
        case .app(let pid):
            let app = NSRunningApplication(processIdentifier: pid)
            let name = app?.localizedName ?? ""
            return Entry(item: item, label: name, title: name, subtitle: "No open windows", icon: .app(app?.icon),
                         names: [name], rest: "")
        case .window(let pid, let id):
            let app = NSRunningApplication(processIdentifier: pid)
            let name = app?.localizedName ?? ""
            let title = history.windows.windows[id]?.title ?? ""
            // "History.swift — UberTabber" is called "History.swift" (or by its app).
            let firstPart = title.replacingOccurrences(of: " [-–—|] .*", with: "", options: .regularExpression)
            // Like a tab, a window's tile shows its own name; the icon says which app.
            let label = firstPart.isEmpty ? name : firstPart
            return Entry(item: item, label: label, title: title.isEmpty ? name : title, subtitle: name, icon: .app(app?.icon),
                         names: [firstPart, name], rest: title)
        case .tab(let id):
            let tab = history.tabs[id]
            return Entry(item: item,
                         label: tab?.shortTitle ?? "Tab",
                         title: tab.map { $0.title.isEmpty ? $0.url : $0.title } ?? "Tab",
                         subtitle: tab?.host ?? "",
                         icon: .tab(large: icons.largeIcon(favicon: tab?.favIconUrl),
                                    favicon: icons.favicon(tab?.favIconUrl),
                                    tint: icons.tint(tab?.favIconUrl),
                                    badge: tab.flatMap { profiles.badge(for: $0.profile) }),
                         names: [tab?.shortTitle ?? ""],
                         rest: "\(tab?.title ?? "") \(tab?.host ?? "")")
        case .newTab:
            return Entry(item: item, label: "New Tab", title: "New Tab", subtitle: "Google Chrome",
                         icon: .app(Self.chromeURL.map { NSWorkspace.shared.icon(forFile: $0.path) }),
                         names: ["New Tab", "Chrome"], rest: "")
        }
    }

    private func switchTo(_ item: HistoryItem) {
        switch item {
        case .app(let pid):
            // No visible window: open it like a Dock click, which also sends
            // the "reopen" event apps like Granola need to show their window.
            if let url = NSRunningApplication(processIdentifier: pid)?.bundleURL {
                NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
            } else {
                bringToFront(pid)
            }
        case .window(let pid, let id):
            bringToFront(pid) { [weak self] in self?.history.windows.raise(id) }
        case .tab(let id):
            guard let tab = history.tabs[id] else { return }
            // The URL lets the extension find the tab if Chrome has given it a new ID.
            log.write(["type": "activateTab", "tabId": tab.id, "url": tab.url])
            server.send(["cmd": "activate", "tabId": tab.id, "windowId": tab.windowId, "url": tab.url,
                         "profile": tab.profile])
            if let chrome = NSRunningApplication.runningApplications(withBundleIdentifier: History.chromeBundleID).first {
                bringToFront(chrome.processIdentifier)
            }
        case .newTab:
            openNewTab()
        }
    }

    private static let chromeURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: History.chromeBundleID)

    /// A new tab in the most recent tab's window and profile. With Chrome not
    /// running (or no tabs known), just open Chrome, which makes a window.
    private func openNewTab() {
        let chrome = NSRunningApplication.runningApplications(withBundleIdentifier: History.chromeBundleID).first
        if let chrome, server.isConnected, let target = history.newTabTarget() {
            server.send(["cmd": "newTab", "windowId": target.windowId, "profile": target.profile])
            bringToFront(chrome.processIdentifier)
        } else if let url = Self.chromeURL {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    /// NSRunningApplication.activate() is unreliable from a background app on
    /// macOS 14+, so ask Accessibility to make the app frontmost instead. A
    /// hidden app un-hides asynchronously and ignores the frontmost request
    /// meanwhile, so open it like a Dock click, which does both at once.
    /// `then` runs once the app is forward (to raise a specific window).
    private func bringToFront(_ pid: pid_t, then: (() -> Void)? = nil) {
        if let app = NSRunningApplication(processIdentifier: pid), app.isHidden, let url = app.bundleURL {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { _, _ in
                DispatchQueue.main.async { then?() }
            }
            return
        }
        AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid), kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        then?()
    }

    private func handle(_ msg: [String: Any]) {
        guard let type = msg["type"] as? String, type != "ping" else { return }
        var entry = msg
        entry["source"] = "chrome"
        log.write(entry)

        if let tab = TabInfo(msg["tab"]) { icons.prefetchFavicon(tab.favIconUrl) }

        switch type {
        case "snapshot":
            let tabs = (msg["tabs"] as? [Any] ?? []).compactMap(TabInfo.init)
            tabs.forEach { icons.prefetchFavicon($0.favIconUrl) }
            let profile = msg["profile"] as? String ?? ""
            profiles.register(profile, email: msg["email"] as? String ?? "")
            history.snapshot(tabs, profile: profile, lastFocusedWindowId: msg["lastFocusedWindowId"] as? Int)
        case "siteIcon":
            if let favicon = msg["favIconUrl"] as? String, let url = msg["iconUrl"] as? String {
                icons.siteIcon(favicon: favicon, url: url)
            }
        case "tabActivated":
            if let tab = TabInfo(msg["tab"]) { history.tabActivated(tab) }
        case "windowFocused":
            if let tab = TabInfo(msg["tab"]) { history.windowFocused(tab) }
        case "tabUpdated":
            if let tab = TabInfo(msg["tab"]) { history.tabUpdated(tab) }
        case "tabReplaced":
            if let old = msg["oldTabId"] as? Int, let tab = TabInfo(msg["tab"]) { history.tabReplaced(old, with: tab) }
        case "tabRemoved", "activateFailed":
            // A tab that can't be switched to is gone; a fresh snapshot follows.
            if let id = msg["tabId"] as? Int { history.tabRemoved(id) }
        default:
            break
        }
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let status = server.isConnected ? "Chrome extension connected" : "Chrome extension not connected"
        menu.addItem(NSMenuItem(title: status, action: nil, keyEquivalent: ""))
        menu.addItem(.separator())

        for (index, item) in history.items.prefix(20).enumerated() {
            let entry = entry(for: item)
            let menuItem = NSMenuItem(title: String(entry.title.prefix(60)) + "  —  \(entry.subtitle)",
                                      action: #selector(select(_:)), keyEquivalent: "")
            menuItem.target = self
            menuItem.tag = index
            if case .app(let icon?) = entry.icon {
                let small = icon.copy() as! NSImage
                small.size = NSSize(width: 16, height: 16)
                menuItem.image = small
            } else {
                menuItem.image = NSImage(systemSymbolName: "globe", accessibilityDescription: nil)
            }
            menu.addItem(menuItem)
        }

        menu.addItem(.separator())
        let shortcut = NSMenuItem(title: "Use Command-Tab instead of Option-Tab",
                                  action: #selector(toggleShortcut), keyEquivalent: "")
        shortcut.target = self
        shortcut.state = hotKey.useCommand ? .on : .off
        menu.addItem(shortcut)
        let reveal = NSMenuItem(title: "Show Log in Finder", action: #selector(revealLog), keyEquivalent: "")
        reveal.target = self
        menu.addItem(reveal)
        menu.addItem(NSMenuItem(title: "Quit UberTabber", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    @objc private func select(_ sender: NSMenuItem) {
        guard sender.tag < history.items.count else { return }
        switchTo(history.items[sender.tag])
    }

    private static let useCommandKey = "useCommandTab"

    @objc private func toggleShortcut() {
        hotKey.useCommand.toggle()
        UserDefaults.standard.set(hotKey.useCommand, forKey: Self.useCommandKey)
    }

    @objc private func revealLog() {
        NSWorkspace.shared.activateFileViewerSelecting([log.url])
    }
}
