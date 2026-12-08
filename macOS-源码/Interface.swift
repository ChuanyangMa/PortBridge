import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSComboBoxDelegate {
    private let forwarder = Forwarder()
    private let sidebar = ForwardingSidebar(frame: .zero)
    private let defaultPagePath: String
    private let store: ForwardingStore
    private var saveError: String?
    private var sleeping = false
    private var powerObservers: [NSObjectProtocol] = []
    private var rules: [ForwardingRule]
    private var selected: ForwardingRule
    private var window: NSWindow!
    private let host = NSComboBox()
    private let local = NSTextField()
    private let remote = NSTextField()
    private let page = NSTextField()
    private let summary = StatusDetailField(wrappingLabelWithString: "")
    private let hostSource = NSTextField(labelWithString: "")
    private let status = NSTextField(labelWithString: "")
    private let dot = NSImageView()
    private let openPage = NSButton(title: "打开网页", target: nil, action: nil)
    private let connect = ActionButton(title: "连接转发", target: nil, action: nil)
    override convenience init() {
        self.init(configurationURL: SavedForwardings.fileURL)
    }

    init(configurationURL: URL) {
        store = ForwardingStore(url: configurationURL)
        let defaults = BridgeSettings.defaults()
        defaultPagePath = defaults.pagePath
        let saved: SavedForwardings?
        do {
            saved = try store.load()
        } catch {
            saved = nil
            saveError = "无法读取转发配置，已暂停保存。请修复或移走 Forwardings.json 后重新打开。"
        }
        if let saved {
            rules = saved.rules
            selected = rules[rules.indices.contains(saved.selectedIndex) ? saved.selectedIndex : 0]
            for rule in rules { rule.detail = rule.idleHint }
        } else {
            let rule = ForwardingRule(host: defaults.host, pagePath: defaults.pagePath)
            rules = [rule]
            selected = rule
        }
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMenus()
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 400),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = "PortBridge"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentMinSize = NSSize(width: 635, height: 320)
        setupWindow()
        showSelectedRule()
        let powerEvents = NSWorkspace.shared.notificationCenter
        powerObservers = [NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification].map { event in
            powerEvents.addObserver(forName: event, object: nil, queue: .main) { [weak self] notice in
                MainActor.assumeIsolated { self?.sleepStateChanged(notice) }
            }
        }
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(window.initialFirstResponder)
        NSApp.activate(ignoringOtherApps: true)
        readHosts()
    }

    private func setupMenus() {
        if NSApp.mainMenu != nil { return }
        let menu = NSMenu()
        let app = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "退出 PortBridge", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        app.submenu = appMenu
        menu.addItem(app)
        let file = NSMenuItem()
        let fileMenu = NSMenu(title: "文件")
        fileMenu.addItem(withTitle: "新增转发", action: #selector(addRule), keyEquivalent: "n").target = self
        file.submenu = fileMenu
        menu.addItem(file)
        let edit = NSMenuItem()
        let editMenu = NSMenu(title: "编辑")
        for (name, action, key) in [
            ("撤销", Selector(("undo:")), "z"), ("剪切", #selector(NSText.cut(_:)), "x"),
            ("拷贝", #selector(NSText.copy(_:)), "c"), ("粘贴", #selector(NSText.paste(_:)), "v"),
            ("全选", #selector(NSText.selectAll(_:)), "a")
        ] { editMenu.addItem(withTitle: name, action: action, keyEquivalent: key) }
        edit.submenu = editMenu
        menu.addItem(edit)
        NSApp.mainMenu = menu
    }

    private func caption(_ text: String) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = .systemFont(ofSize: 12, weight: .semibold)
        field.textColor = .labelColor
        return field
    }

    private func installStatus() {
        let accessory = NSTitlebarAccessoryViewController()
        accessory.layoutAttribute = .right
        let holder = NSView(frame: NSRect(x: 0, y: 0, width: 88, height: 30))
        let plate = NSBox()
        plate.boxType = .custom
        plate.titlePosition = .noTitle
        plate.cornerRadius = 9
        plate.borderWidth = 0
        plate.fillColor = .labelColor.withAlphaComponent(0.055)
        plate.contentViewMargins = .zero
        let contents = NSView()
        plate.contentView = contents
        dot.image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)
        dot.symbolConfiguration = .init(pointSize: 6, weight: .bold)
        dot.imageScaling = .scaleProportionallyDown
        status.font = .systemFont(ofSize: 11, weight: .medium)
        status.textColor = .secondaryLabelColor
        status.setAccessibilityIdentifier("State")
        for v in [plate, dot, status] { v.translatesAutoresizingMaskIntoConstraints = false }
        holder.addSubview(plate)
        contents.addSubview(dot)
        contents.addSubview(status)
        NSLayoutConstraint.activate([
            plate.trailingAnchor.constraint(equalTo: holder.trailingAnchor, constant: -13),
            plate.centerYAnchor.constraint(equalTo: holder.centerYAnchor),
            plate.heightAnchor.constraint(equalToConstant: 19),
            dot.leadingAnchor.constraint(equalTo: contents.leadingAnchor, constant: 7),
            dot.widthAnchor.constraint(equalToConstant: 7),
            dot.heightAnchor.constraint(equalToConstant: 7),
            dot.centerYAnchor.constraint(equalTo: contents.centerYAnchor),
            status.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 4),
            status.trailingAnchor.constraint(equalTo: contents.trailingAnchor, constant: -7),
            status.centerYAnchor.constraint(equalTo: contents.centerYAnchor)
        ])
        accessory.view = holder
        window.addTitlebarAccessoryViewController(accessory)
    }

    private func setupWindow() {
        guard let root = window.contentView else { return }
        let content = NSView()
        let divider = NSBox()
        divider.boxType = .separator
        for view in [sidebar, divider, content] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        NSLayoutConstraint.activate([
            sidebar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sidebar.widthAnchor.constraint(equalToConstant: 200),
            sidebar.topAnchor.constraint(equalTo: root.topAnchor),
            sidebar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            divider.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            divider.widthAnchor.constraint(equalToConstant: 1),
            divider.topAnchor.constraint(equalTo: root.topAnchor),
            divider.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: divider.trailingAnchor),
            content.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            content.topAnchor.constraint(equalTo: root.topAnchor),
            content.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])
        sidebar.onSelect = { [weak self] rule in self?.selectRule(rule) }
        sidebar.onAdd = { [weak self] in self?.addRule() }
        sidebar.onRemove = { [weak self] in self?.removeRule() }
        let hostTitle = caption("SSH 主机")
        let pageTitle = caption("网页地址")
        hostSource.font = .systemFont(ofSize: 11, weight: .regular)
        hostSource.textColor = .secondaryLabelColor

        host.completes = false
        host.isEditable = true
        host.delegate = self
        host.controlSize = .large
        host.font = .monospacedSystemFont(ofSize: 14, weight: .medium)
        host.placeholderString = "选择或输入 SSH 主机"
        host.setAccessibilityLabel("SSH 主机")
        host.setAccessibilityIdentifier("Host")
        host.toolTip = "选择 SSH 配置中的主机，或直接输入 user@hostname。"
        for (field, name, identifier) in [(local, "本地端口", "LocalPort"), (remote, "远端端口", "RemotePort"), (page, "网页地址", "PagePath")] {
            field.delegate = self
            field.setAccessibilityLabel(name)
            field.setAccessibilityIdentifier(identifier)
        }

        let route = RoutePanel(local: local, remote: remote)
        page.controlSize = .large
        page.bezelStyle = .roundedBezel
        page.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        page.placeholderString = "路径或 HTTP(S) 网址"
        page.toolTip = "通过本地转发端口打开这个路径或网址。"

        openPage.target = self
        openPage.action = #selector(launchPage)
        openPage.bezelStyle = .rounded
        openPage.controlSize = .regular
        openPage.image = NSImage(systemSymbolName: "arrow.up.right.square", accessibilityDescription: nil)
        openPage.symbolConfiguration = .init(pointSize: 12, weight: .regular)
        openPage.imagePosition = .imageLeading
        openPage.setAccessibilityLabel("打开网页")
        openPage.setAccessibilityIdentifier("OpenPage")
        openPage.toolTip = "连接后在浏览器中打开网页"

        connect.target = self
        connect.action = #selector(connectOrStop)
        connect.isBordered = false
        connect.focusRingType = .exterior
        connect.font = .systemFont(ofSize: 13, weight: .semibold)
        connect.setAccessibilityIdentifier("Connect")

        summary.font = .systemFont(ofSize: 12)
        summary.textColor = .secondaryLabelColor
        summary.lineBreakMode = .byWordWrapping
        summary.maximumNumberOfLines = 3
        summary.cell?.truncatesLastVisibleLine = true
        summary.setAccessibilityIdentifier("Detail")
        let rule = NSBox()
        rule.boxType = .separator

        for view in [hostTitle, hostSource, host, route, pageTitle, page, openPage, rule, summary, connect] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        let portGap = NSLayoutGuide()
        let pageGap = NSLayoutGuide()
        let footerGap = NSLayoutGuide()
        for gap in [portGap, pageGap, footerGap] { content.addLayoutGuide(gap) }
        let balancedFooter = footerGap.heightAnchor.constraint(equalTo: portGap.heightAnchor)
        balancedFooter.priority = .fittingSizeCompression
        let margin: CGFloat = 24
        NSLayoutConstraint.activate([
            hostTitle.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: margin + 2),
            hostTitle.topAnchor.constraint(equalTo: content.topAnchor, constant: 22),
            hostSource.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -margin - 2),
            hostSource.firstBaselineAnchor.constraint(equalTo: hostTitle.firstBaselineAnchor),
            host.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: margin),
            host.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -margin),
            host.topAnchor.constraint(equalTo: hostTitle.bottomAnchor, constant: 5),
            host.heightAnchor.constraint(equalToConstant: 30),

            portGap.topAnchor.constraint(equalTo: host.bottomAnchor),
            portGap.bottomAnchor.constraint(equalTo: route.topAnchor),
            portGap.heightAnchor.constraint(greaterThanOrEqualToConstant: 16),
            portGap.heightAnchor.constraint(lessThanOrEqualToConstant: 48),
            route.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            route.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            route.heightAnchor.constraint(equalToConstant: 51),

            pageTitle.leadingAnchor.constraint(equalTo: hostTitle.leadingAnchor),
            pageGap.topAnchor.constraint(equalTo: route.bottomAnchor),
            pageGap.bottomAnchor.constraint(equalTo: pageTitle.topAnchor),
            pageGap.heightAnchor.constraint(equalTo: portGap.heightAnchor),
            page.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            page.topAnchor.constraint(equalTo: pageTitle.bottomAnchor, constant: 5),
            page.heightAnchor.constraint(equalToConstant: 30),
            openPage.leadingAnchor.constraint(equalTo: page.trailingAnchor, constant: 8),
            openPage.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            openPage.centerYAnchor.constraint(equalTo: page.centerYAnchor),
            openPage.widthAnchor.constraint(equalToConstant: 84),

            rule.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            rule.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            footerGap.topAnchor.constraint(equalTo: page.bottomAnchor),
            footerGap.bottomAnchor.constraint(equalTo: rule.topAnchor),
            footerGap.heightAnchor.constraint(greaterThanOrEqualToConstant: 16),
            balancedFooter,
            rule.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -64),
            connect.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -margin),
            connect.centerYAnchor.constraint(equalTo: rule.bottomAnchor, constant: 32),
            connect.widthAnchor.constraint(equalToConstant: 104),
            connect.heightAnchor.constraint(equalToConstant: 32),
            summary.leadingAnchor.constraint(equalTo: hostTitle.leadingAnchor),
            summary.trailingAnchor.constraint(equalTo: connect.leadingAnchor, constant: -12),
            summary.centerYAnchor.constraint(equalTo: connect.centerYAnchor)
        ])
        window.initialFirstResponder = selected.host.isEmpty ? host : local
        sidebar.show(rules, selected: selected)
        installStatus()
        window.recalculateKeyViewLoop()
    }

    private func readHosts() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let hosts = BridgeSettings.hosts()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.host.addItems(withObjectValues: hosts)
                if self.host.currentEditor() == nil { self.syncHostSelection() }
                self.host.numberOfVisibleItems = min(12, max(1, hosts.count))
                self.hostSource.stringValue = hosts.isEmpty ? "可手动输入主机" : "\(hosts.count) 个已配置主机"
            }
        }
    }

    private func saveFields() {
        guard selected.phase != .removing else { return }
        if !selected.phase.isActive {
            selected.host = host.stringValue
            selected.local = local.stringValue
            selected.remote = remote.stringValue
        }
        selected.pagePath = page.stringValue
    }

    private func finishEditing() {
        if [host, local, remote, page].contains(where: { $0.currentEditor() != nil }) {
            window.makeFirstResponder(nil)
        }
        saveFields()
    }

    private func persistRules() {
        guard store.writable, let index = rules.firstIndex(where: { $0 === selected }) else { return }
        let previousError = saveError
        do {
            try store.save(SavedForwardings(rules: rules, selectedIndex: index))
            saveError = nil
        } catch {
            saveError = store.writable
                ? "配置保存失败：" + error.localizedDescription
                : "转发配置已在外部更改。请重新打开以载入最新配置。"
        }
        if previousError != saveError { updateControls() }
    }

    private func showSelectedRule() {
        host.stringValue = selected.host
        syncHostSelection()
        local.stringValue = selected.local
        remote.stringValue = selected.remote
        page.stringValue = selected.pagePath
        updateControls()
    }

    private func syncHostSelection() {
        let name = host.stringValue
        let match = host.indexOfItem(withObjectValue: name)
        if (0..<host.numberOfItems).contains(match) {
            if host.indexOfSelectedItem != match { host.selectItem(at: match) }
        } else if host.indexOfSelectedItem >= 0 {
            host.deselectItem(at: host.indexOfSelectedItem)
            host.stringValue = name
        }
    }

    private func selectRule(_ rule: ForwardingRule) {
        guard selected !== rule else { return }
        finishEditing()
        sidebar.refresh(selected)
        selected = rule
        persistRules()
        showSelectedRule()
    }

    @objc private func addRule() {
        finishEditing()
        let rule = ForwardingRule(host: selected.host, pagePath: defaultPagePath)
        rules.append(rule)
        selected = rule
        persistRules()
        sidebar.show(rules, selected: rule)
        showSelectedRule()
        window.makeFirstResponder(rule.host.isEmpty ? host : local)
    }

    private func removeRule() {
        let rule = selected
        guard rule.canRemove(from: rules.count) else { return }
        finishEditing()
        if rule.phase.isActive, let localPort = BridgeSettings.portNumber(rule.local) {
            display(rule, .removing, "正在断开并移除转发。")
            forwarder.stop(localPort: localPort) { [weak self] in self?.finishRemoval(of: rule) }
        } else {
            finishRemoval(of: rule)
        }
    }

    private func finishRemoval(of rule: ForwardingRule) {
        guard let index = rules.firstIndex(where: { $0 === rule }) else { return }
        rules.remove(at: index)
        if rules.isEmpty { rules.append(ForwardingRule(host: "", pagePath: "/")) }
        let replaceSelection = selected === rule
        if replaceSelection { selected = rules[min(index, rules.count - 1)] }
        persistRules()
        sidebar.show(rules, selected: selected)
        if replaceSelection { showSelectedRule() }
    }

    func controlTextDidChange(_ notification: Notification) {
        saveFields()
        persistRules()
        if notification.object as? NSTextField === page {
            sidebar.refresh(selected)
            return
        }
        if !selected.phase.isActive && selected.phase != .removing {
            display(selected, .idle, selected.idleHint)
        }
    }

    func comboBoxSelectionDidChange(_ notification: Notification) {
        guard !selected.phase.isActive, selected.phase != .removing, host.indexOfSelectedItem >= 0,
              let name = host.objectValueOfSelectedItem as? String, selected.host != name else { return }
        selected.host = name
        persistRules()
        sidebar.refresh(selected)
    }

    private func display(_ rule: ForwardingRule, _ phase: ForwardingRule.Phase, _ detail: String) {
        rule.phase = phase
        rule.detail = detail
        sidebar.refresh(rule)
        if selected === rule { updateControls() }
    }

    private func updateControls() {
        let phase = selected.phase
        for control: NSControl in [host, local, remote] { control.isEnabled = !phase.isActive && phase != .removing }
        page.isEnabled = phase != .removing
        connect.isEnabled = !sleeping && phase != .removing && (phase.isActive || (port(local) != nil && port(remote) != nil))
        openPage.isEnabled = phase == .connected
        summary.stringValue = saveError ?? selected.detail
        summary.toolTip = [selected.detail, saveError].compactMap { $0 }.joined(separator: "\n")
        summary.textColor = phase == .failed || saveError != nil ? .systemRed : .secondaryLabelColor
        status.stringValue = phase.title
        dot.contentTintColor = phase.color
        switch phase {
        case .idle: connect.title = "连接转发"
        case .starting: connect.title = "取消连接"
        case .connected:
            let external = port(local).map { forwarder.usingExternalForward(localPort: $0) } ?? false
            connect.title = external ? "返回设置" : "断开连接"
        case .removing: connect.title = "正在移除"
        case .failed: connect.title = "重新连接"
        }
        connect.keyEquivalent = !phase.isActive ? "\r" : (phase == .starting ? "\u{1b}" : "")
        openPage.keyEquivalent = phase == .connected ? "\r" : ""
    }

    private func port(_ field: NSTextField) -> Int? {
        BridgeSettings.portNumber(field.stringValue)
    }

    private func reject(_ field: NSControl, _ message: String) {
        display(selected, .failed, message)
        window.makeFirstResponder(field)
        (field as? NSTextField)?.selectText(nil)
    }

    @objc private func connectOrStop() {
        guard !sleeping, selected.phase != .removing else { return }
        finishEditing()
        let rule = selected
        if rule.phase.isActive, let localPort = Int(rule.local) {
            let wasConnecting = rule.phase == .starting
            let wasExternal = forwarder.usingExternalForward(localPort: localPort)
            forwarder.stop(localPort: localPort)
            display(rule, .idle, wasExternal ? "已返回设置，原有 SSH 转发继续运行。" : (wasConnecting ? "已取消连接。" : "转发已断开。"))
            return
        }
        let name = host.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard BridgeSettings.validHost(name) else { reject(host, "请输入有效的 SSH 主机别名或主机名。"); return }
        guard let localPort = port(local) else { reject(local, "本地端口应为 1 到 65535 之间的整数。"); return }
        guard let remotePort = port(remote) else { reject(remote, "远端端口应为 1 到 65535 之间的整数。"); return }
        host.stringValue = name
        rule.host = name
        persistRules()
        display(rule, .starting, "正在连接 \(name)…")
        forwarder.start(host: name, localPort: localPort, remotePort: remotePort) { [weak self, weak rule] ready, message in
            guard let self, let rule, rule.phase.isActive else { return }
            if ready {
                let detail = self.forwarder.usingExternalForward(localPort: localPort)
                    ? message : "127.0.0.1:\(localPort) 转发到 \(name) 上的 127.0.0.1:\(remotePort)"
                self.display(rule, .connected, detail)
            } else {
                self.display(rule, .failed, message.isEmpty ? "SSH 连接已结束。" : message)
            }
        }
    }

    @objc private func launchPage() {
        guard selected.phase == .connected, let localPort = Int(selected.local) else { return }
        selected.pagePath = page.stringValue
        guard let url = BridgeSettings.webURL(input: page.stringValue, localPort: localPort) else {
            display(selected, .connected, "请输入路径，或以 http、https 开头的网页地址。")
            window.makeFirstResponder(page)
            return
        }
        display(selected, .connected, NSWorkspace.shared.open(url) ? "已打开 \(url.absoluteString)" : "未能打开默认浏览器。")
    }

    private func sleepStateChanged(_ notification: Notification) {
        sleeping = notification.name == NSWorkspace.willSleepNotification
        saveFields()
        for rule in rules where rule.phase.isActive {
            let external = Int(rule.local).map { forwarder.usingExternalForward(localPort: $0) } ?? false
            display(rule, .idle, external ? "系统休眠，已停止查看外部 SSH 转发。" : "系统休眠，转发已断开。需要时可重新连接。")
        }
        forwarder.stopAll()
        persistRules()
        updateControls()
    }

    private func shutdown() {
        forwarder.stopAll()
        if window != nil {
            finishEditing()
            for rule in rules where rule.phase == .removing { finishRemoval(of: rule) }
            persistRules()
        }
    }

    func windowWillClose(_ notification: Notification) { shutdown() }

    func applicationWillTerminate(_ notification: Notification) {
        for observer in powerObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        powerObservers.removeAll()
        shutdown()
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}


@MainActor
private final class StatusDetailField: NSTextField {
    // The footer supplies the width. Let the text determine only its wrapped height.
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: super.intrinsicContentSize.height)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if preferredMaxLayoutWidth != newSize.width { preferredMaxLayoutWidth = newSize.width }
    }
}

@MainActor
private final class ActionButton: NSButton {
    override var isEnabled: Bool { didSet { needsDisplay = true } }
    override var title: String { didSet { needsDisplay = true } }

    private var outline: NSBezierPath {
        NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 8, yRadius: 8)
    }

    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let fill: NSColor
        if isEnabled {
            let intensity: CGFloat = cell?.isHighlighted == true ? 90.0 / 255 : 128.0 / 255
            fill = NSColor(srgbRed: 0, green: intensity, blue: intensity, alpha: 1)
        } else {
            fill = .labelColor.withAlphaComponent(dark ? 0.10 : 0.07)
        }
        fill.setFill()
        outline.fill()
        let text = NSAttributedString(string: title, attributes: [
            .font: font ?? NSFont.systemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: isEnabled ? NSColor.white : NSColor.secondaryLabelColor
        ])
        let size = text.size()
        text.draw(in: NSRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2,
                             width: size.width, height: size.height))
    }

    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { outline.fill() }
}
