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
    /// Return never approves. A click meant for something underneath doesn't answer either: Allow
    /// stays disabled for a moment after the panel appears, and the first click on the panel only
    /// brings it to the front, as on any window that isn't active.
    @MainActor
    final class LocalControlPrompt: LocalControlPrompting {
        private static let width: CGFloat = 380

        private let allowDelay: Duration
        private(set) var panel: LocalControlPromptPanel?
        private var enableAllow: Task<Void, Never>?

        init(allowDelay: Duration = .seconds(1)) {
            self.allowDelay = allowDelay
        }

        func show(
            appName: String, program: LocalControlProgram?, protection: LocalControlProtection,
            decide: @escaping @MainActor (Bool) -> Void
        ) {
            dismiss()
            let panel = Self.makePanel(
                appName: appName, program: program, protection: protection
            ) { [weak self] allowed in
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
            appName: String, program: LocalControlProgram?, protection: LocalControlProtection,
            decide: @escaping @MainActor (Bool) -> Void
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
            panel.contentView = makeContent(
                appName: appName, program: program, protection: protection, panel: panel
            )
            panel.initialFirstResponder = panel.denyButton
            panel.setContentSize(panel.contentView?.fittingSize ?? .zero)
            return panel
        }

        private static func makeContent(
            appName: String, program: LocalControlProgram?, protection: LocalControlProtection,
            panel: LocalControlPromptPanel
        ) -> NSView {
            let icon = NSImageView(image: NSApp.applicationIconImage)
            icon.setAccessibilityElement(false)

            let title = NSTextField(wrappingLabelWithString: panel.title)
            title.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)

            // On a line of its own, so the name can't pass for part of Dimmerly's text.
            let name = makeUntrustedLabel(appName)
            name.font = .systemFont(ofSize: 17, weight: .semibold)
            let source = makeSource(program)

            let details = NSTextField(wrappingLabelWithString: NSLocalizedString(
                """
                The app chose the name in bold itself; Dimmerly can’t verify it. Allow it only if you just \
                chose to connect this app to Dimmerly. It can then read and set brightness until you remove it \
                in Settings.
                """,
                comment: "Local Control prompt: text under the name the app gave itself (in bold) and the program it is"
            ))
            details.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            details.textColor = .secondaryLabelColor
            let key = NSTextField(wrappingLabelWithString: text(for: protection))
            key.font = details.font
            key.textColor = .secondaryLabelColor

            let buttons = NSStackView(views: [panel.denyButton, panel.allowButton])
            buttons.distribution = .fillEqually

            let stack = NSStackView(views: [icon, title, name, source, details, key, buttons])
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 8
            stack.setCustomSpacing(2, after: name)
            stack.setCustomSpacing(12, after: source)
            stack.setCustomSpacing(14, after: key)
            stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
            let textWidth = width - 40
            NSLayoutConstraint.activate([
                icon.widthAnchor.constraint(equalToConstant: 48),
                icon.heightAnchor.constraint(equalToConstant: 48),
                stack.widthAnchor.constraint(equalToConstant: width),
                title.widthAnchor.constraint(equalToConstant: textWidth),
                name.widthAnchor.constraint(equalToConstant: textWidth),
                source.widthAnchor.constraint(equalToConstant: textWidth),
                details.widthAnchor.constraint(equalToConstant: textWidth),
                key.widthAnchor.constraint(equalToConstant: textWidth),
                buttons.widthAnchor.constraint(equalToConstant: textWidth),
            ])
            return stack
        }

        /// What keeps other programs from using this approval.
        private static func text(for protection: LocalControlProtection) -> String {
            switch protection {
            case .signature:
                NSLocalizedString(
                    """
                    Dimmerly checks this program’s signature each time, so a copied key alone doesn’t work in \
                    another program.
                    """,
                    comment: "Local Control prompt: last line, for a signed program. This is its code signature"
                )
            case .keyOnly:
                NSLocalizedString(
                    """
                    Dimmerly can’t tell this program from others by its signature. Another program that copies \
                    its key can use the access too.
                    """,
                    comment: "Local Control prompt: last line, a warning. The key is the secret the app gets"
                )
            }
        }

        /// Which program is asking and where it is, as macOS reports it.
        private static func makeSource(_ program: LocalControlProgram?) -> NSView {
            guard let program else {
                return NSTextField(wrappingLabelWithString: NSLocalizedString(
                    "Dimmerly couldn’t identify the program that is asking.",
                    comment: "Local Control prompt: shown instead of the program's name and location"
                ))
            }
            let name = makeUntrustedLabel(String(
                format: NSLocalizedString(
                    "From %@",
                    comment: "Local Control prompt: under the name an app gave itself; %@ is the program, like OmniWM"
                ),
                program.name
            ))
            let path = makeUntrustedLabel(program.path)
            path.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            path.textColor = .secondaryLabelColor
            path.lineBreakMode = .byTruncatingMiddle
            path.toolTip = program.path
            let stack = NSStackView(views: [name, path])
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 2
            return stack
        }

        /// One line that text from outside can't widen or overflow.
        private static func makeUntrustedLabel(_ text: String) -> NSTextField {
            let label = NSTextField(labelWithString: text)
            label.lineBreakMode = .byTruncatingTail
            label.clipsToBounds = true
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            return label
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
            let button = NSButton(title: title, target: self, action: action)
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

        /// When the panel last became the one that gets clicks and keys, as time since startup.
        private(set) var keySince: TimeInterval?

        override func becomeKey() {
            super.becomeKey()
            keySince = ProcessInfo.processInfo.systemUptime
        }

        override func resignKey() {
            super.resignKey()
            keySince = nil
        }

        /// Drops a press that began before the panel was the key window, and the rest of a double
        /// click. AppKit may make the panel key before or after the press gets here, so this goes
        /// by when each of them happened.
        override func sendEvent(_ event: NSEvent) {
            if event.type == .leftMouseDown, !Self.countsAsAnswer(event, keySince: keySince) {
                makeKey()
                return
            }
            super.sendEvent(event)
        }

        static func countsAsAnswer(_ press: NSEvent, keySince: TimeInterval?) -> Bool {
            guard let keySince else { return false }
            return press.timestamp > keySince && press.clickCount <= 1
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
#endif
