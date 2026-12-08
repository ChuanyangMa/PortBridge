import AppKit

@MainActor
enum TransferSymbol {
    private static let image: NSImage? = {
        let url = Bundle.main.url(forResource: "transfer", withExtension: "svg")
        let image = url.flatMap { NSImage(contentsOf: $0) }
        image?.isTemplate = true
        return image
    }()

    static func imageView(size: CGFloat) -> NSImageView {
        let view = NSImageView()
        view.image = image
        view.imageScaling = .scaleProportionallyUpOrDown
        view.contentTintColor = .secondaryLabelColor
        NSLayoutConstraint.activate([
            view.widthAnchor.constraint(equalToConstant: size),
            view.heightAnchor.constraint(equalToConstant: size)
        ])
        return view
    }
}

@MainActor
final class RoutePanel: NSView {
    init(local: NSTextField, remote: NSTextField) {
        super.init(frame: .zero)
        let localTitle = configure(local, title: "本地端口")
        let remoteTitle = configure(remote, title: "远端端口")

        let arrow = TransferSymbol.imageView(size: 20)
        arrow.setAccessibilityLabel("双向通信")
        arrow.toolTip = "本地与远端之间的双向数据传输"

        for view in [localTitle, local, arrow, remoteTitle, remote] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            localTitle.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            localTitle.topAnchor.constraint(equalTo: topAnchor),
            remoteTitle.leadingAnchor.constraint(equalTo: remote.leadingAnchor, constant: 2),
            remoteTitle.firstBaselineAnchor.constraint(equalTo: localTitle.firstBaselineAnchor),

            local.leadingAnchor.constraint(equalTo: leadingAnchor),
            local.topAnchor.constraint(equalTo: localTitle.bottomAnchor, constant: 5),
            remote.topAnchor.constraint(equalTo: local.topAnchor),
            remote.trailingAnchor.constraint(equalTo: trailingAnchor),
            remote.widthAnchor.constraint(equalTo: local.widthAnchor),
            local.heightAnchor.constraint(equalToConstant: 30),
            remote.heightAnchor.constraint(equalTo: local.heightAnchor),

            arrow.leadingAnchor.constraint(equalTo: local.trailingAnchor, constant: 11),
            arrow.trailingAnchor.constraint(equalTo: remote.leadingAnchor, constant: -11),
            arrow.centerYAnchor.constraint(equalTo: local.centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) { nil }

    private func configure(_ field: NSTextField, title: String) -> NSTextField {
        let caption = NSTextField(labelWithString: title)
        caption.font = .systemFont(ofSize: 12, weight: .semibold)
        field.controlSize = .large
        field.bezelStyle = .roundedBezel
        field.font = .monospacedDigitSystemFont(ofSize: 14, weight: .regular)
        field.toolTip = "端口范围为 1–65535"
        field.setAccessibilityTitleUIElement(caption)
        return caption
    }
}
