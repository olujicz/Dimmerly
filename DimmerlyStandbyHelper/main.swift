//
//  main.swift
//  DimmerlyStandbyHelper
//

#if !APPSTORE
    import AppKit

    @MainActor
    private func watchParent() {
        let arguments = CommandLine.arguments
        guard arguments.count == 4, let parent = Int32(arguments[1]), parent == getppid(),
              let session = UInt32(arguments[2]), session == StandbyJournal.consoleSessionID,
              let standbySession = UUID(uuidString: arguments[3])
        else { return }
        let executable = URL(fileURLWithPath: arguments[0])
        let app = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        guard let bundle = Bundle(url: app), bundle.bundleIdentifier == "rs.in.olujic.dimmerly" else { return }

        let workspace = NSWorkspace.shared
        let notifications = workspace.notificationCenter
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
                    let records = StandbyJournal.read(from: testJournal ?? StandbyJournal.url)
                #else
                    let records = StandbyJournal.read()
                #endif
                guard getppid() != parent,
                      StandbyJournal.shouldRelaunch(
                          session: standbySession, records: records, disarmed: false,
                          consoleSessionActive: StandbyJournal.consoleSessionID == session
                      )
                else { exit(EXIT_SUCCESS) }
                #if DEBUG
                    if suppressRelaunch {
                        if testJournal != nil { try? FileHandle.standardOutput.write(contentsOf: Data([2])) }
                        exit(EXIT_SUCCESS)
                    }
                #endif
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.activates = false
                configuration.createsNewApplicationInstance = false
                workspace.openApplication(at: app, configuration: configuration) { _, _ in exit(EXIT_SUCCESS) }
                DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(5)) { exit(EXIT_FAILURE) }
            }
        }
        channel.resume()
        try? FileHandle.standardOutput.write(contentsOf: Data([1]))
        RunLoop.main.run()
    }

    watchParent()
#endif
