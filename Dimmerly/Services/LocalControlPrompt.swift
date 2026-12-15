//
//  LocalControlPrompt.swift
//  Dimmerly
//
//  The question Dimmerly asks before an app may use Local Control.
//

#if !APPSTORE
    import AppKit

    /// A floating panel that asks whether an app may read and set display brightness.
    ///
    /// A request can arrive at any moment, from an app the user may not know about, so the panel
    /// doesn't activate Dimmerly or take the keyboard. Neither button is a default button, so
    /// Return never approves, and Allow stays disabled for a moment after the panel appears, so a
    /// click meant for something underneath doesn't either.
    @MainActor
    final class LocalControlPrompt: LocalControlPrompting {
        private static let width: CGFloat = 380

        private let allowDelay: Duration
        private(set) var panel: LocalControlPromptPanel?
        private var enableAllow: Task<Void, Never>?

        init(allowDelay: Duration = .seconds(1)) {
            self.allowDelay = allowDelay
        }

        func show(appName: String, decide: @escaping @MainActor (Bool) -> Void) {
            dismiss()
            let panel = Self.makePanel(appName: appName) { [weak self] allowed in
                self?.dismiss()
                decide(allowed)
            }
            self.panel = panel
            panel.center()
            panel.orderFrontRegardless()
            NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
                .announcement: panel.title,
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ])
            enableAllow = Task { [allowDelay, weak panel] in
                try? await Task.sleep(for: allowDelay)
                guard !Task.isCancelled else { return }
                panel?.allowButton.isEnabled = true
            }
        }

        func dismiss() {
            enableAllow?.cancel()
            enableAllow = nil
            panel?.orderOut(nil)
            panel = nil
        }

        /// The panel, not shown yet, with Allow still disabled.
        static func makePanel(
            appName: String, decide: @escaping @MainActor (Bool) -> Void
        ) -> LocalControlPromptPanel {
            let panel = LocalControlPromptPanel(
                contentRect: NSRect(x: 0, y: 0, width: width, height: 200),
                styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel],
                backing: .buffered,
                defer: true
            )
            panel.decide = decide
            panel.title = NSLocalizedString(
                "An app wants to control display brightness",
                comment: "Local Control prompt: title. Another app on this Mac asked to read and set brightness"
            )
            panel.titleVisibility = .hidden
            panel.titlebarAppearsTransparent = true
            panel.isReleasedWhenClosed = false
            panel.hidesOnDeactivate = false
            panel.level = .floating
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.contentView = makeContent(appName: appName, panel: panel)
            panel.initialFirstResponder = panel.denyButton
            panel.setContentSize(panel.contentView?.fittingSize ?? .zero)
            return panel
        }

        private static func makeContent(appName: String, panel: LocalControlPromptPanel) -> NSView {
            let icon = NSImageView(image: NSApp.applicationIconImage)
            icon.setAccessibilityElement(false)

            let title = NSTextField(wrappingLabelWithString: panel.title)
            title.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)

            // On a line of its own, so the name can't pass for part of Dimmerly's text.
            let name = NSTextField(labelWithString: appName)
            name.font = .systemFont(ofSize: 17, weight: .semibold)
            name.lineBreakMode = .byTruncatingTail
            name.clipsToBounds = true
            name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

            let details = NSTextField(wrappingLabelWithString: NSLocalizedString(
                """
                The app gave this name itself; Dimmerly can’t verify it. Allow it only if you just chose to \
                connect an app to Dimmerly. It can then read and set brightness until you remove it in Settings.
                """,
                comment: "Local Control prompt: text under the name of the app that asks for access"
            ))
            details.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            details.textColor = .secondaryLabelColor

            let buttons = NSStackView(views: [panel.denyButton, panel.allowButton])
            buttons.distribution = .fillEqually

            let stack = NSStackView(views: [icon, title, name, details, buttons])
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 8
            stack.setCustomSpacing(14, after: details)
            stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
            let textWidth = width - 40
            NSLayoutConstraint.activate([
                icon.widthAnchor.constraint(equalToConstant: 48),
                icon.heightAnchor.constraint(equalToConstant: 48),
                stack.widthAnchor.constraint(equalToConstant: width),
                title.widthAnchor.constraint(equalToConstant: textWidth),
                name.widthAnchor.constraint(equalToConstant: textWidth),
                details.widthAnchor.constraint(equalToConstant: textWidth),
                buttons.widthAnchor.constraint(equalToConstant: textWidth),
            ])
            return stack
        }
    }

    final class LocalControlPromptPanel: NSPanel {
        fileprivate var decide: (@MainActor (Bool) -> Void)?

        private(set) lazy var allowButton = makeButton(
            NSLocalizedString("Allow", comment: "Local Control prompt: button that lets the app control brightness"),
            action: #selector(allow)
        )
        private(set) lazy var denyButton = makeButton(
            NSLocalizedString("Don’t Allow", comment: "Local Control prompt: button that refuses the app"),
            action: #selector(deny)
        )

        private func makeButton(_ title: String, action: Selector) -> NSButton {
            let button = LocalControlPromptButton(title: title, target: self, action: action)
            button.controlSize = .large
            button.keyEquivalent = ""
            button.isEnabled = action != #selector(allow)
            return button
        }

        @objc private func allow() {
            finish(true)
        }

        @objc private func deny() {
            finish(false)
        }

        /// Escape, once the user has clicked into the panel.
        override func cancelOperation(_: Any?) {
            finish(false)
        }

        private func finish(_ allowed: Bool) {
            guard let decide else { return }
            self.decide = nil
            decide(allowed)
        }
    }

    /// Reacts to the first click although Dimmerly isn't the active app.
    private final class LocalControlPromptButton: NSButton {
        override func acceptsFirstMouse(for _: NSEvent?) -> Bool {
            true
        }
    }
#endif
