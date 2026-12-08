import Darwin
import Foundation

enum SubprocessRunner {
    struct Result: Sendable {
        let status: Int32
        let reason: Process.TerminationReason
        let stdout: Data

        var succeeded: Bool {
            reason == .exit && status == 0
        }
    }

    static func terminateAndWait(_ process: Process, grace: TimeInterval = 0.5) {
        if process.isRunning {
            process.terminate()
            let deadline = ProcessInfo.processInfo.systemUptime + grace
            while process.isRunning && ProcessInfo.processInfo.systemUptime < deadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
        process.waitUntilExit()
    }

    static func run(
        executable: URL,
        arguments: [String] = [],
        environment: [String: String]? = nil,
        currentDirectoryURL: URL? = nil,
        stdinData: Data? = nil,
        timeout: TimeInterval = 5,
        maxOutputBytes: Int = 1_048_576,
        cancellation: CommandCancellation? = nil
    ) -> Result? {
        if cancellation?.isCancelled == true { return nil }

        let process = Process()
        let stdoutPipe = Pipe()
        process.executableURL = executable
        process.arguments = arguments
        if let environment {
            process.environment = environment
        }
        if let currentDirectoryURL {
            process.currentDirectoryURL = currentDirectoryURL
        }
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice

        let stdinPipe: Pipe?
        if stdinData != nil {
            let pipe = Pipe()
            process.standardInput = pipe
            stdinPipe = pipe
        } else {
            process.standardInput = FileHandle.nullDevice
            stdinPipe = nil
        }

        do {
            try process.run()
        } catch {
            return nil
        }

        let stdinGroup = DispatchGroup()
        if let stdinData, let writeHandle = stdinPipe?.fileHandleForWriting {
            _ = fcntl(writeHandle.fileDescriptor, F_SETNOSIGPIPE, 1)
            stdinGroup.enter()
            DispatchQueue.global(qos: .utility).async {
                defer {
                    try? writeHandle.close()
                    stdinGroup.leave()
                }
                try? writeHandle.write(contentsOf: stdinData)
            }
        }

        defer {
            terminateAndWait(process, grace: 0.5)
            stdinGroup.wait()
            try? stdoutPipe.fileHandleForReading.close()
        }

        let fd = stdoutPipe.fileHandleForReading.fileDescriptor
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        var aborted = false

        while true {
            if cancellation?.isCancelled == true {
                aborted = true
                break
            }
            let count = read(fd, &buffer, buffer.count)
            if count > 0 {
                output.append(contentsOf: buffer.prefix(count))
                if output.count > maxOutputBytes {
                    aborted = true
                    break
                }
                continue
            }
            if count == 0 {
                break
            }
            let err = errno
            if err == EINTR { continue }
            if err != EAGAIN && err != EWOULDBLOCK {
                break
            }
            if ProcessInfo.processInfo.systemUptime >= deadline {
                aborted = true
                break
            }
            if !process.isRunning {
                while true {
                    let tail = read(fd, &buffer, buffer.count)
                    if tail > 0 {
                        output.append(contentsOf: buffer.prefix(tail))
                        if output.count > maxOutputBytes {
                            aborted = true
                            break
                        }
                    } else {
                        break
                    }
                }
                break
            }
            Thread.sleep(forTimeInterval: 0.015)
        }

        if !aborted {
            while process.isRunning {
                if cancellation?.isCancelled == true || ProcessInfo.processInfo.systemUptime >= deadline {
                    aborted = true
                    break
                }
                Thread.sleep(forTimeInterval: 0.01)
            }
        }

        guard !aborted else { return nil }
        process.waitUntilExit()
        return Result(
            status: process.terminationStatus,
            reason: process.terminationReason,
            stdout: output
        )
    }

    static func runString(
        executable: URL,
        arguments: [String] = [],
        environment: [String: String]? = nil,
        currentDirectoryURL: URL? = nil,
        timeout: TimeInterval = 5,
        cancellation: CommandCancellation? = nil
    ) -> String? {
        guard let result = run(
            executable: executable,
            arguments: arguments,
            environment: environment,
            currentDirectoryURL: currentDirectoryURL,
            timeout: timeout,
            cancellation: cancellation
        ), result.succeeded else {
            return nil
        }
        return String(data: result.stdout, encoding: .utf8)
    }
}
