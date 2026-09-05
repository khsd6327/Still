import Darwin
import Foundation

/// Bounded read-only host probes. Call off the main actor.
enum BoundedHostCommand {
    static func read(
        executable: String, arguments: [String], timeout: TimeInterval = 5,
        acceptedExitCodes: Set<Int32> = [0]
    ) throws -> Data {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(filePath: executable)
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let watchdog = DispatchWorkItem {
            // This is the exact helper we own, never an application or Wine server.
            if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
        defer {
            watchdog.cancel()
            if process.isRunning { process.terminate() }
            try? pipe.fileHandleForReading.close()
        }
        var data = Data()
        while let chunk = try pipe.fileHandleForReading.read(upToCount: 65_536), !chunk.isEmpty {
            guard data.count + chunk.count <= 32_000_000 else {
                throw StillCoreError.verificationFailed("Host probe output exceeded its limit.")
            }
            data.append(chunk)
        }
        process.waitUntilExit()
        guard process.terminationReason == .exit,
              acceptedExitCodes.contains(process.terminationStatus) else {
            throw StillCoreError.verificationFailed("Host probe failed or timed out: \(URL(filePath: executable).lastPathComponent)")
        }
        return data
    }
}
