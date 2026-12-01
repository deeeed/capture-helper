import Darwin
import Foundation

final class SessionIO: @unchecked Sendable {
    let config: Config
    let cwd: String
    let environment: [String: String]
    let executablePath: String
    let isBrokerSession: Bool

    private let stdoutHandler: (Data) -> Void
    private let stderrHandler: (Data) -> Void

    private let stdinLock = NSLock()
    private var stdinBuffer = Data()
    private var stdinLines: [String] = []
    private var stdinEOF = false
    private var stdinWaiters: [CheckedContinuation<String?, Never>] = []

    private let cancelLock = NSLock()
    private var cancelled = false
    private var cancelHandlers: [() -> Void] = []

    init(
        config: Config,
        cwd: String,
        environment: [String: String],
        executablePath: String,
        isBrokerSession: Bool,
        stdoutHandler: @escaping (Data) -> Void,
        stderrHandler: @escaping (Data) -> Void
    ) {
        self.config = config
        self.cwd = cwd
        self.environment = environment
        self.executablePath = executablePath
        self.isBrokerSession = isBrokerSession
        self.stdoutHandler = stdoutHandler
        self.stderrHandler = stderrHandler
    }

    static func direct(config: Config) -> SessionIO {
        let outLock = NSLock()
        let errLock = NSLock()
        let session = SessionIO(
            config: config,
            cwd: FileManager.default.currentDirectoryPath,
            environment: ProcessInfo.processInfo.environment,
            executablePath: currentExecutablePath(),
            isBrokerSession: false,
            stdoutHandler: { data in
                outLock.withLock {
                    _ = writeAllFD(STDOUT_FILENO, data: data)
                }
            },
            stderrHandler: { data in
                errLock.withLock {
                    _ = writeAllFD(STDERR_FILENO, data: data)
                }
            }
        )
        return session
    }

    /// Starts reading process stdin and forwarding into this SessionIO (for direct/no-broker mode).
    func startDirectStdinPump() {
        Thread.detachNewThread { [weak self] in
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = Darwin.read(STDIN_FILENO, &buffer, buffer.count)
                if count > 0 {
                    guard let self else { return }
                    self.feedStdinData(Data(buffer.prefix(count)))
                } else if count == 0 {
                    self?.finishStdin()
                    return
                } else {
                    if errno == EINTR { continue }
                    self?.finishStdin()
                    return
                }
            }
        }
    }

    /// Installs process SIGINT/SIGTERM handlers forwarding into this SessionIO (for direct/no-broker mode).
    func installDirectSignalHandlers() -> [DispatchSourceSignal] {
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        let queue = DispatchQueue(label: "direct-signals")
        return [SIGINT, SIGTERM].map { sig in
            let source = DispatchSource.makeSignalSource(signal: sig, queue: queue)
            source.setEventHandler { [weak self] in
                self?.deliverSignal(sig)
            }
            source.resume()
            return source
        }
    }

    // MARK: - Path resolution

    func resolveURL(for path: String) -> URL {
        if path.hasPrefix("/") {
            return URL(fileURLWithPath: path)
        }
        return URL(fileURLWithPath: path, relativeTo: URL(fileURLWithPath: cwd, isDirectory: true)).standardizedFileURL
    }

    // MARK: - Output

    func writeStdout(_ data: Data) {
        guard !data.isEmpty else { return }
        stdoutHandler(data)
    }

    func writeStderr(_ data: Data) {
        guard !data.isEmpty else { return }
        stderrHandler(data)
    }

    func writeData(_ data: Data, toStderr: Bool = false) {
        if toStderr {
            writeStderr(data)
        } else {
            writeStdout(data)
        }
    }

    func writeString(_ value: String, toStderr: Bool = false) {
        writeData(Data(value.utf8), toStderr: toStderr)
    }

    func emitJSONLine(_ object: [String: Any], toStderr: Bool = false) {
        writeData(jsonLineData(object), toStderr: toStderr)
    }

    func emitJSONObject(_ object: [String: Any], toStderr: Bool = false) {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])) ?? Data("{}".utf8)
        var payload = data
        payload.append(0x0A)
        writeData(payload, toStderr: toStderr)
    }

    func log(_ type: String, _ message: String) {
        emitJSONLine(["type": type, "msg": message], toStderr: true)
    }

    func logEvent(_ pairs: (String, Any)...) {
        var object: [String: Any] = [:]
        for (key, value) in pairs {
            object[key] = value
        }
        emitJSONLine(object, toStderr: true)
    }

    func logError(_ error: Error, context: [String: Any] = [:]) {
        emitJSONLine(errorObject(error, context: context), toStderr: true)
    }

    func logErrorMessage(code: String, message: String, context: [String: Any] = [:]) {
        var object = context
        object["type"] = "error"
        object["code"] = code
        object["message"] = message
        emitJSONLine(object, toStderr: true)
    }

    func logStreamInterrupted(frames: Int, mediaTimeMs: Double, cause error: Error, context: [String: Any] = [:]) {
        let ns = error as NSError
        var object = context
        object["frames"] = frames
        object["media_time_ms"] = mediaTimeMs
        object["cause"] = "\(ns.domain) \(ns.code): \(ns.localizedDescription)"
        logErrorMessage(
            code: "stream_interrupted",
            message: "capture stream interrupted after \(frames) frames; frames captured so far were kept",
            context: object
        )
    }

    // MARK: - Stdin

    func feedStdinData(_ data: Data) {
        guard !data.isEmpty else { return }
        var toResume: [(CheckedContinuation<String?, Never>, String?)] = []
        stdinLock.lock()
        if !stdinEOF {
            stdinBuffer.append(data)
            while let newlineIndex = stdinBuffer.firstIndex(of: 0x0A) {
                let lineData = stdinBuffer.prefix(upTo: newlineIndex)
                stdinBuffer.removeSubrange(...newlineIndex)
                var line = String(decoding: lineData, as: UTF8.self)
                if line.hasSuffix("\r") { line.removeLast() }
                if !stdinWaiters.isEmpty {
                    let waiter = stdinWaiters.removeFirst()
                    toResume.append((waiter, line))
                } else {
                    stdinLines.append(line)
                }
            }
        }
        stdinLock.unlock()

        for (waiter, line) in toResume {
            waiter.resume(returning: line)
        }
    }

    func finishStdin() {
        var toResume: [(CheckedContinuation<String?, Never>, String?)] = []
        stdinLock.lock()
        if !stdinEOF {
            stdinEOF = true
            if !stdinBuffer.isEmpty {
                var line = String(decoding: stdinBuffer, as: UTF8.self)
                stdinBuffer.removeAll(keepingCapacity: false)
                if line.hasSuffix("\r") { line.removeLast() }
                if !stdinWaiters.isEmpty {
                    let waiter = stdinWaiters.removeFirst()
                    toResume.append((waiter, line))
                } else {
                    stdinLines.append(line)
                }
            }
            while !stdinWaiters.isEmpty {
                let waiter = stdinWaiters.removeFirst()
                toResume.append((waiter, nil))
            }
        }
        stdinLock.unlock()

        for (waiter, line) in toResume {
            waiter.resume(returning: line)
        }
    }

    func nextStdinLine() async -> String? {
        await withCheckedContinuation { continuation in
            stdinLock.lock()
            if !stdinLines.isEmpty {
                let line = stdinLines.removeFirst()
                stdinLock.unlock()
                continuation.resume(returning: line)
                return
            }
            if stdinEOF {
                stdinLock.unlock()
                continuation.resume(returning: nil)
                return
            }
            stdinWaiters.append(continuation)
            stdinLock.unlock()
        }
    }

    /// Synchronously drains any complete lines already buffered (does not wait for new input).
    func drainBufferedStdinLines() -> [String] {
        stdinLock.lock()
        defer { stdinLock.unlock() }
        let lines = stdinLines
        stdinLines.removeAll(keepingCapacity: false)
        return lines
    }

    // MARK: - Signals / Cancellation

    var isCancelled: Bool {
        cancelLock.withLock { cancelled }
    }

    func onCancel(_ handler: @escaping () -> Void) {
        cancelLock.lock()
        if cancelled {
            cancelLock.unlock()
            handler()
            return
        }
        cancelHandlers.append(handler)
        cancelLock.unlock()
    }

    func deliverSignal(_ signalNumber: Int32) {
        _ = signalNumber
        cancel()
    }

    func cancel() {
        cancelLock.lock()
        if cancelled {
            cancelLock.unlock()
            return
        }
        cancelled = true
        let handlers = cancelHandlers
        cancelHandlers.removeAll(keepingCapacity: false)
        cancelLock.unlock()

        for handler in handlers {
            handler()
        }
    }
}

@discardableResult
func writeAllFD(_ fd: Int32, data: Data) -> Bool {
    guard !data.isEmpty else { return true }
    return data.withUnsafeBytes { buffer in
        guard let baseAddress = buffer.baseAddress else { return true }
        let bytes = baseAddress.assumingMemoryBound(to: UInt8.self)
        var written = 0
        while written < data.count {
            let n = Darwin.write(fd, bytes.advanced(by: written), data.count - written)
            if n > 0 {
                written += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                return false
            }
        }
        return true
    }
}
