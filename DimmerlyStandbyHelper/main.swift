//
//  main.swift
//  DimmerlyStandbyHelper
//

#if !APPSTORE
    import AppKit

    /// Opens the app, or tells it when it is already running: opening a running app passes no arguments.
    @MainActor
    private func relaunch(_ app: URL, parent: Int32, records: String) -> StandbyRelaunch {
        func running() -> NSRunningApplication? {
            NSRunningApplication.runningApplications(withBundleIdentifier: "rs.in.olujic.dimmerly")
                .first { $0.processIdentifier != parent && !$0.isTerminated }
        }
        func deliver() async {
            // The app listens from the end of its launch.
            for _ in 0 ..< 20 where running()?.isFinishedLaunching == false {
                try? await Task.sleep(for: .milliseconds(500))
            }
            try? await Task.sleep(for: .seconds(1))
            DistributedNotificationCenter.default().postNotificationName(
                StandbyJournal.recoveryNotification, object: records, userInfo: nil, deliverImmediately: true
            )
            try? await Task.sleep(for: .milliseconds(200))
        }
        return StandbyRelaunch(
            isRunning: { running() != nil },
            deliver: deliver,
            open: {
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.activates = false
                configuration.arguments = [StandbyJournal.recoveryArgument, records]
                configuration.createsNewApplicationInstance = false
                let started = Date.now
                guard let opened = try? await NSWorkspace.shared.openApplication(at: app, configuration: configuration)
                else { return false }
                if let launched = opened.launchDate, launched < started {
                    await deliver()
                }
                return true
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
                    let journal = StandbyJournal.inspect(at: testJournal ?? StandbyJournal.url)
                #else
                    let journal = StandbyJournal.inspect()
                #endif
                let unfinished = StandbyRelaunch.unfinished(
                    records, journal: journal, consoleSessionActive: StandbyJournal.consoleSessionID == session
                )
                guard getppid() != parent, !unfinished.isEmpty, let copy = StandbyRelaunch.encode(unfinished)
                else { exit(EXIT_SUCCESS) }
                #if DEBUG
                    if suppressRelaunch {
                        if testJournal != nil { try? FileHandle.standardOutput.write(contentsOf: Data([2])) }
                        exit(EXIT_SUCCESS)
                    }
                #endif
                Task {
                    let reopened = await relaunch(app, parent: parent, records: copy).run()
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
