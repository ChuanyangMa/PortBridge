import AppKit

@MainActor
private final class ForwardingCell: NSTableCellView {
    private let localPort = NSTextField(labelWithString: "")
    private let remotePort = NSTextField(labelWithString: "")
    private let arrow = TransferSymbol.imageView(size: 14)
    private let host = NSTextField(labelWithString: "")
    private let state = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        for field in [localPort, remotePort] {
            field.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
            field.lineBreakMode = .byTruncatingTail
        }
        let mapping = NSStackView(views: [localPort, arrow, remotePort])
        mapping.alignment = .centerY
        mapping.spacing = 2
        arrow.setAccessibilityElement(false)
        host.font = .systemFont(ofSize: 11)
        host.textColor = .secondaryLabelColor
        state.font = .systemFont(ofSize: 11, weight: .medium)
        host.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let metadata = NSStackView(views: [host, state])
        metadata.alignment = .firstBaseline
        metadata.spacing = 6
        state.setContentHuggingPriority(.required, for: .horizontal)
        for view in [mapping, metadata] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        host.lineBreakMode = .byTruncatingTail
        NSLayoutConstraint.activate([
            mapping.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            mapping.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -4),
            mapping.bottomAnchor.constraint(equalTo: centerYAnchor),
            metadata.leadingAnchor.constraint(equalTo: mapping.leadingAnchor),
            metadata.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            metadata.topAnchor.constraint(equalTo: mapping.bottomAnchor, constant: 2)
        ])
    }

    required init?(coder: NSCoder) { nil }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet {
            let emphasized = backgroundStyle == .emphasized
            arrow.contentTintColor = emphasized ? .alternateSelectedControlTextColor : .secondaryLabelColor
            for field in [localPort, remotePort] {
                field.textColor = emphasized ? .alternateSelectedControlTextColor : .labelColor
            }
        }
    }

    func show(_ rule: ForwardingRule) {
        let local = rule.local.isEmpty ? "—" : rule.local
        let remote = rule.remote.isEmpty ? "—" : rule.remote
        let draft = rule.local.isEmpty && rule.remote.isEmpty
        localPort.stringValue = draft ? "新转发" : local
        remotePort.stringValue = remote
        remotePort.isHidden = draft
        arrow.isHidden = draft
        let routeLabel = draft ? "新转发" : "本地端口 \(local)，远端端口 \(remote)"
        host.stringValue = rule.host.isEmpty ? "未填写主机" : rule.host
        state.stringValue = rule.phase.title
        state.textColor = rule.phase.color
        setAccessibilityLabel("\(routeLabel)，\(host.stringValue)，\(state.stringValue)")
        toolTip = rule.detail
    }
}

@MainActor
final class ForwardingSidebar: NSView, NSTableViewDataSource, NSTableViewDelegate {
    var onSelect: ((ForwardingRule) -> Void)?
    var onAdd: (() -> Void)?
    var onRemove: (() -> Void)?

    private var rules: [ForwardingRule] = []
    private var updatingSelection = false
    private let table = NSTableView()
    private let remove = NSButton()
    private let cellID = NSUserInterfaceItemIdentifier("ForwardingCell")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let background = NSVisualEffectView()
        background.material = .sidebar
        background.blendingMode = .withinWindow
        let heading = NSTextField(labelWithString: "转发列表")
        heading.font = .systemFont(ofSize: 12, weight: .semibold)
        heading.textColor = .secondaryLabelColor

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("Forwardings"))
        column.title = "转发"
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .sourceList
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.rowHeight = 44
        table.allowsEmptySelection = false
        table.dataSource = self
        table.delegate = self
        table.backgroundColor = .clear
        table.setAccessibilityLabel("转发列表")
        table.setAccessibilityIdentifier("ForwardingList")
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = table

        let add = NSButton(title: "新增转发", target: self, action: #selector(addRule))
        add.bezelStyle = .rounded
        add.image = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)
        add.imagePosition = .imageLeading
        add.setAccessibilityIdentifier("AddForward")
        remove.target = self
        remove.action = #selector(removeRule)
        remove.bezelStyle = .rounded
        remove.image = NSImage(systemSymbolName: "minus", accessibilityDescription: nil)
        remove.imagePosition = .imageOnly
        remove.toolTip = "移除所选规则，并断开由 PortBridge 建立的连接。"
        remove.setAccessibilityLabel("移除所选转发")
        remove.setAccessibilityIdentifier("RemoveForward")
        remove.isEnabled = false

        for view in [background, heading, scroll, add, remove] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            background.topAnchor.constraint(equalTo: topAnchor),
            background.bottomAnchor.constraint(equalTo: bottomAnchor),
            background.leadingAnchor.constraint(equalTo: leadingAnchor),
            background.trailingAnchor.constraint(equalTo: trailingAnchor),
            heading.topAnchor.constraint(equalTo: topAnchor, constant: 22),
            heading.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            scroll.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 6),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: add.topAnchor, constant: -8),
            add.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            add.centerYAnchor.constraint(equalTo: bottomAnchor, constant: -32),
            remove.leadingAnchor.constraint(greaterThanOrEqualTo: add.trailingAnchor, constant: 6),
            remove.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            remove.centerYAnchor.constraint(equalTo: add.centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) { nil }

    private var selectedRule: ForwardingRule? {
        rules.indices.contains(table.selectedRow) ? rules[table.selectedRow] : nil
    }

    func show(_ rules: [ForwardingRule], selected: ForwardingRule) {
        updatingSelection = true
        defer { updatingSelection = false }
        self.rules = rules
        table.reloadData()
        if let row = rules.firstIndex(where: { $0 === selected }) {
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            table.scrollRowToVisible(row)
        }
        updateRemoveButton()
    }

    func refresh(_ rule: ForwardingRule) {
        guard let row = rules.firstIndex(where: { $0 === rule }) else { return }
        let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? ForwardingCell
        cell?.show(rule)
        updateRemoveButton()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rules.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = tableView.makeView(withIdentifier: cellID, owner: self) as? ForwardingCell ?? ForwardingCell()
        cell.identifier = cellID
        cell.show(rules[row])
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !updatingSelection, let selectedRule else { return }
        updateRemoveButton()
        onSelect?(selectedRule)
    }

    private func updateRemoveButton() {
        remove.isEnabled = selectedRule?.canRemove(from: rules.count) == true
    }

    @objc private func addRule() { onAdd?() }
    @objc private func removeRule() {
        guard remove.isEnabled else { return }
        if let event = NSApp.currentEvent, event.type == .leftMouseUp || event.type == .leftMouseDown,
           event.clickCount > 1 { return }
        onRemove?()
    }
}
