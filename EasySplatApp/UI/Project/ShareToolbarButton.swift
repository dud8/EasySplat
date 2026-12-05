import AppKit
import SwiftUI

struct ShareToolbarChoice {
    let title: String
    let identifier: String
    var isEnabled = true
    var latches = true
    var startsGroup = false
    let perform: @MainActor (NSView) -> Bool
}

@MainActor
final class ShareToolbarNSButton: NSButton {
    var onActivate: ((NSView) -> Void)?
    var choices: [ShareToolbarChoice] = []
    var isBusy = false {
        didSet {
            guard isBusy != oldValue else { return }
            updateBusyState()
        }
    }
    private let spinner = NSProgressIndicator()
    private var symbol: NSImage?

    convenience init() {
        self.init(frame: .zero)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    override func performClick(_ sender: Any?) {
        _ = beginActivation()
    }

    override func accessibilityPerformPress() -> Bool {
        beginActivation()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 49 || event.keyCode == 76 {
            performClick(self)
            return
        }
        super.keyDown(with: event)
    }

    @objc private func activateShare(_ sender: NSButton) {
        _ = beginActivation()
    }

    private func beginActivation() -> Bool {
        guard isEnabled else { return false }
        if !choices.isEmpty {
            showChoices()
            return true
        }
        guard let onActivate else { return false }
        // smash isEnabled = false synchronously before NSSharingServicePicker hijacks the runloop
        isEnabled = false
        onActivate(self)
        return true
    }

    private func showChoices() {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for (index, choice) in choices.enumerated() {
            if choice.startsGroup, index > 0 { menu.addItem(.separator()) }
            let item = NSMenuItem(title: choice.title, action: #selector(choose(_:)), keyEquivalent: "")
            item.target = self
            item.tag = index
            item.isEnabled = choice.isEnabled
            item.setAccessibilityIdentifier(choice.identifier)
            menu.addItem(item)
        }
        let origin = NSPoint(x: 0, y: isFlipped ? bounds.maxY + 4 : bounds.minY - 4)
        menu.popUp(positioning: nil, at: origin, in: self)
    }

    @objc private func choose(_ item: NSMenuItem) {
        guard isEnabled, choices.indices.contains(item.tag) else { return }
        let choice = choices[item.tag]
        guard choice.latches else {
            _ = choice.perform(self)
            return
        }
        isEnabled = false
        if !choice.perform(self) { isEnabled = true }
    }

    private func updateBusyState() {
        if isBusy {
            image = NSImage(size: symbol?.size ?? NSSize(width: 16, height: 16))
            spinner.isHidden = false
            spinner.startAnimation(nil)
        } else {
            spinner.stopAnimation(nil)
            spinner.isHidden = true
            image = symbol
        }
        setAccessibilityValue(isBusy ? "Preparing" : nil)
    }

    private func configure() {
        title = "Export"
        symbol = NSImage(
            systemSymbolName: "square.and.arrow.up",
            accessibilityDescription: nil
        )
        image = symbol
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.isHidden = true
        spinner.translatesAutoresizingMaskIntoConstraints = false
        addSubview(spinner)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        imagePosition = .imageOnly
        bezelStyle = .toolbar
        controlSize = .regular
        toolTip = "Export"
        target = self
        action = #selector(activateShare(_:))
        sendAction(on: .leftMouseDown)
        setAccessibilityIdentifier("result.export")
        setAccessibilityLabel("Export")
    }
}

struct ShareToolbarButton: NSViewRepresentable {
    let isEnabled: Bool
    var isBusy = false
    var choices: [ShareToolbarChoice] = []
    var onActivate: (NSView) -> Void = { _ in }

    func makeNSView(context: Context) -> ShareToolbarNSButton {
        let button = ShareToolbarNSButton()
        updateNSView(button, context: context)
        return button
    }

    func updateNSView(_ button: ShareToolbarNSButton, context: Context) {
        button.isEnabled = isEnabled
        button.isBusy = isBusy
        button.choices = choices
        button.onActivate = onActivate
    }

    static func dismantleNSView(_ button: ShareToolbarNSButton, coordinator: ()) {
        button.onActivate = nil
        button.choices = []
        button.target = nil
    }
}
