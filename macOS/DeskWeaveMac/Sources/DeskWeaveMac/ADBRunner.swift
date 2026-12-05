import Foundation

struct ADBResult {
    let exitCode: Int32
    let output: String
    var succeeded: Bool { exitCode == 0 }
}

enum ADBRunner {
    static func run(_ arguments: [String], timeout: TimeInterval = 12) async -> ADBResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                guard let executable = Bundle.main.url(forResource: "adb", withExtension: nil) else {
                    continuation.resume(returning: ADBResult(
                        exitCode: -1,
                        output: "The bundled USB tool is missing."
                    ))
                    return
                }
                let process = Process()
                let pipe = Pipe()
                process.executableURL = executable
                process.arguments = arguments
                process.standardOutput = pipe
                process.standardError = pipe
                do {
                    try process.run()
                    let timeoutItem = DispatchWorkItem {
                        if process.isRunning { process.terminate() }
                    }
                    DispatchQueue.global(qos: .utility).asyncAfter(
                        deadline: .now() + timeout,
                        execute: timeoutItem
                    )
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    timeoutItem.cancel()
                    continuation.resume(returning: ADBResult(
                        exitCode: process.terminationStatus,
                        output: String(decoding: data, as: UTF8.self)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                    ))
                } catch {
                    continuation.resume(returning: ADBResult(
                        exitCode: -1,
                        output: error.localizedDescription
                    ))
                }
            }
        }
    }
}
