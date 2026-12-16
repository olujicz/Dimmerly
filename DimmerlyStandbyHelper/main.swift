//
//  main.swift
//  DimmerlyStandbyHelper
//

#if !APPSTORE
    import AppKit

    /// Reopens exactly the copy of the app this helper belongs to.
    @MainActor
    private func relaunch(_ app: URL, parent: Int32) -> StandbyRelaunch {
        func isThisApp(_ candidate: NSRunningApplication) -> Bool {
            candidate.bundleURL?.resolvingSymlinksInPath().path() == app.resolvingSymlinksInPath().path()
        }
        return StandbyRelaunch(
            running: {
                let copies = NSRunningApplication.runningApplications(withBundleIdentifier: "rs.in.olujic.dimmerly")
                    .filter { $0.processIdentifier != parent && !$0.isTerminated }
                if copies.contains(where: isThisApp) {
                    return .thisApp
                }
                return copies.isEmpty ? .none : .otherCopy
            },
            open: {
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.activates = false
                configuration.createsNewApplicationInstance = false
                let opened = try? await NSWorkspace.shared.openApplication(at: app, configuration: configuration)
                return opened.map(isThisApp) ?? false
            }
        )
    }

    @MainActor
    private func watchParent() {
        let arguments = CommandLine.arguments
        guard arguments.count == 4, let parent = Int32(arguments[1]), parent == getppid(),
              let session = UInt32(arguments[2]), session == StandbyJournal.consoleSessionID,
              let records = StandbyRelaunch.decode(arguments[3]), !records.isEmpty
        else { return }
        let executable = URL(fileURLWithPath: arguments[0])
        let app = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        guard let bundle = Bundle(url: app), bundle.bundleIdentifier == "rs.in.olujic.dimmerly" else { return }

        let notifications = NSWorkspace.shared.notificationCenter
        #if DEBUG
            let environment = ProcessInfo.processInfo.environment
            let suppressRelaunch = environment["DIMMERLY_STANDBY_NO_RELAUNCH"] == "1"
            let testJournal = suppressRelaunch
                ? environment["DIMMERLY_STANDBY_TEST_JOURNAL"].map { URL(fileURLWithPath: $0) }
                : nil
        #endif
        for name in [NSWorkspace.willPowerOffNotification, NSWorkspace.sessionDidResignActiveNotification] {
            notifications.addObserver(forName: name, object: nil, queue: .main) { _ in exit(EXIT_SUCCESS) }
        }

        // The inherited pipe identifies this parent process even if its PID is recycled.
        // Any byte disarms the helper. EOF counts only after the original parent exits.
        let channel = DispatchSource.makeReadSource(fileDescriptor: STDIN_FILENO, queue: .main)
        channel.setEventHandler {
            var disarm: UInt8 = 0
            let count = Darwin.read(STDIN_FILENO, &disarm, 1)
            channel.cancel()
            guard count == 0 else { exit(EXIT_SUCCESS) }
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(150)) {
                #if DEBUG
                    let journal = testJournal ?? StandbyJournal.url
                #else
                    let journal = StandbyJournal.url
                #endif
                let unfinished = StandbyRelaunch.unfinished(
                    records, journal: StandbyJournal.inspect(at: journal),
                    consoleSessionActive: StandbyJournal.consoleSessionID == session
                )
                guard getppid() != parent, !unfinished.isEmpty else { exit(EXIT_SUCCESS) }
                // On disk before anything is opened, whatever comes of that.
                #if DEBUG
                    if !suppressRelaunch || testJournal != nil {
                        try? StandbyJournal.saveHelperCopy(unfinished, besides: journal)
                    }
                #else
                    try? StandbyJournal.saveHelperCopy(unfinished, besides: journal)
                #endif
                #if DEBUG
                    if suppressRelaunch {
                        if testJournal != nil { try? FileHandle.standardOutput.write(contentsOf: Data([2])) }
                        exit(EXIT_SUCCESS)
                    }
                #endif
                Task {
                    let reopened = await relaunch(app, parent: parent).run()
                    exit(reopened ? EXIT_SUCCESS : EXIT_FAILURE)
                }
            }
        }
        channel.resume()
        try? FileHandle.standardOutput.write(contentsOf: Data([1]))
        RunLoop.main.run()
    }

    watchParent()
#endif
