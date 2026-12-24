import Foundation

enum CommandOutput {
    /// Runs a program and returns what it printed, or nil when it failed or took longer than three seconds.
    static func of(_ path: String, _ arguments: [String], environment: [String: String] = [:]) -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3) { [weak process] in
            if process?.isRunning == true { process?.terminate() }
        }
        // Read first: a program with a lot to say would otherwise wait for a reader forever.
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? data : nil
    }
}
