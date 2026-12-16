//
//  StandbyHelper.swift
//  Dimmerly
//

#if !APPSTORE
    import Foundation

    @MainActor
    extension StandbyHelper {
        /// Whether the helper can be started at all: it is in the bundle and there is a console session.
        static func isInstalled() -> Bool {
            guard StandbyJournal.consoleSessionID != nil,
                  let executable = Bundle.main.executableURL?.deletingLastPathComponent()
                      .appending(path: "DimmerlyStandbyHelper")
            else { return false }
            return FileManager.default.isExecutableFile(atPath: executable.path)
        }

        static func start(records: [StandbyRecord]) async -> StandbyHelper? {
            guard let identity = StandbyJournal.consoleSessionID, let copy = StandbyRelaunch.encode(records),
                  let executable = Bundle.main.executableURL?.deletingLastPathComponent()
                      .appending(path: "DimmerlyStandbyHelper")
            else { return nil }
            let input = Pipe()
            let reply = Pipe()
            let process = Process()
            process.executableURL = executable
            process.arguments = [String(getpid()), String(identity), copy]
            process.standardInput = input
            process.standardOutput = reply

            let control = input.fileHandleForWriting
            let response = reply.fileHandleForReading.fileDescriptor
            guard fcntl(control.fileDescriptor, F_SETNOSIGPIPE, 1) != -1,
                  fcntl(response, F_SETFL, O_NONBLOCK) != -1 else { return nil }
            do {
                try process.run()
            } catch {
                return nil
            }
            let helper = StandbyHelper(isRunning: { process.isRunning }, disarm: {
                try? control.write(contentsOf: Data([1]))
                try? control.close()
            })
            let clock = ContinuousClock()
            let deadline = clock.now + StandbyPolicy.helperReadyLimit
            while clock.now < deadline, process.isRunning, !Task.isCancelled {
                var ready: UInt8 = 0
                if Darwin.read(response, &ready, 1) == 1, ready == 1 {
                    return helper
                }
                try? await Task.sleep(for: StandbyPolicy.helperPoll)
            }
            helper.disarm()
            return nil
        }
    }
#endif
