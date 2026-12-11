import AppKit

/// Clicks pass through to the window background so the overlay can be dragged from anywhere.
private final class PassiveTextView: NSTextView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class Overlay {
    let panel: NSPanel
    var fontSize: CGFloat { didSet { render() } }

    private let textView = PassiveTextView()
    private let scrollView = NSScrollView()
    private let statusLabel = NSTextField(labelWithString: "")
    private var lines: [String] = []
    private var tentative: [String: String] = [:]
    private let maxLines = 200

    init(fontSize: CGFloat) {
        self.fontSize = fontSize
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let size = NSSize(width: min(900, screen.width * 0.6), height: 220)
        let frame = NSRect(x: screen.midX - size.width / 2, y: screen.minY + 40, width: size.width, height: size.height)
        panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel, .resizable], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.minSize = NSSize(width: 320, height: 90)
        panel.setFrameAutosaveName("LiveTranslateOverlay")

        let background = NSView()
        background.wantsLayer = true
        background.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.8).cgColor
        background.layer?.cornerRadius = 12
        panel.contentView = background

        textView.isEditable = false
        textView.isSelectable = false
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 14, height: 10)
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true

        scrollView.documentView = textView
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = NSColor.white.withAlphaComponent(0.55)
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        background.addSubview(scrollView)
        background.addSubview(statusLabel)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: background.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: statusLabel.topAnchor, constant: -4),
            statusLabel.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 16),
            statusLabel.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -16),
            statusLabel.bottomAnchor.constraint(equalTo: background.bottomAnchor, constant: -8),
        ])
        panel.orderFrontRegardless()
    }

    func setStatus(_ text: String) {
        statusLabel.stringValue = text
    }

    func addLine(_ text: String, source: String) {
        tentative[source] = nil
        if !text.isEmpty {
            lines.append(text)
            if lines.count > maxLines { lines.removeFirst(lines.count - maxLines) }
        }
        render()
    }

    func setTentative(_ text: String, source: String) {
        tentative[source] = text.isEmpty ? nil : text
        render()
    }

    func clear() {
        lines = []
        tentative = [:]
        render()
    }

    private func render() {
        let paragraph = NSMutableParagraphStyle()
        paragraph.paragraphSpacing = fontSize * 0.3
        let output = NSMutableAttributedString()
        func append(_ text: String, color: NSColor) {
            if output.length > 0 { output.append(NSAttributedString(string: "\n")) }
            output.append(NSAttributedString(string: text, attributes: [
                .font: NSFont.systemFont(ofSize: fontSize, weight: .medium),
                .foregroundColor: color,
                .paragraphStyle: paragraph,
            ]))
        }
        for line in lines { append(line, color: .white) }
        for key in tentative.keys.sorted() { append(tentative[key]! + " …", color: NSColor.white.withAlphaComponent(0.5)) }
        textView.textStorage?.setAttributedString(output)
        textView.scrollToEndOfDocument(nil)
    }
}
