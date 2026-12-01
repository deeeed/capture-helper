import Darwin
import Foundation

func runBrokerClient(_ config: Config) -> Never {
    signal(SIGPIPE, SIG_IGN)
    let environment = ProcessInfo.processInfo.environment
    let socketPath = BrokerConfig.socketPath(explicit: config.socketPath, environment: environment)

    let connection: (fd: Int32, hello: BrokerHello)
    switch connectOrSpawnBroker(socketPath: socketPath, environment: environment) {
    case .connected(let fd, let hello):
        connection = (fd, hello)
    case .legacyLockBusy:
        handleLegacyLockBusy(config)
    case .failed(let error):
        if config.command == .doctor {
            // Preserve doctor's report structure on busy/access errors if possible.
            handleLegacyLockBusy(config)
        }
        logError(error)
        exit(1)
    }

    let fd = connection.fd
    let hello = connection.hello
    guard hello.protocolVersion == BrokerConfig.protocolVersion else {
        Darwin.close(fd)
        logError(CaptureError.setupFailed(
            "incompatible broker protocol version \(hello.protocolVersion); client expects \(BrokerConfig.protocolVersion)"
        ))
        exit(1)
    }

    let request = BrokerSessionRequest(
        protocolVersion: BrokerConfig.protocolVersion,
        clientVersion: BuildInfo.version,
        config: config,
        cwd: FileManager.default.currentDirectoryPath,
        executablePath: currentExecutablePath(),
        environment: BrokerConfig.forwardedEnvironment(from: environment)
    )
    let requestData: Data
    do {
        requestData = try JSONEncoder().encode(request)
    } catch {
        Darwin.close(fd)
        logError(CaptureError.setupFailed("failed to encode broker request: \(error)"))
        exit(1)
    }

    let sendLock = NSLock()
    let sendFrame: (BrokerFrameType, Data) -> Bool = { type, payload in
        sendLock.withLock {
            BrokerWire.writeFrame(fd: fd, type: type, payload: payload)
        }
    }

    guard sendFrame(.request, requestData) else {
        Darwin.close(fd)
        logError(CaptureError.setupFailed("failed to send session request to capture-helper broker"))
        exit(1)
    }

    // Forward SIGINT/SIGTERM to the broker so active recordings finalize cleanly before exit.
    // A second signal force-exits the client; a bounded grace timer also prevents hanging
    // indefinitely if an underlying OS call ignores cancellation.
    let signalState = ClientSignalState()
    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    let signalQueue = DispatchQueue(label: "broker-client-signals")
    let signalGraceSeconds: TimeInterval = (config.command == .record) ? 10.0 : 2.0
    let signalSources = [SIGINT, SIGTERM].map { sig in
        let source = DispatchSource.makeSignalSource(signal: sig, queue: signalQueue)
        source.setEventHandler {
            let firstSignal = signalState.markSignaled()
            if firstSignal {
                _ = sendFrame(.signal, BrokerWire.encodeInt32Payload(sig))
                signalQueue.asyncAfter(deadline: .now() + signalGraceSeconds) {
                    _ = Darwin.shutdown(fd, SHUT_RDWR)
                    exit(128 + sig)
                }
            } else {
                _ = Darwin.shutdown(fd, SHUT_RDWR)
                exit(128 + sig)
            }
        }
        source.resume()
        return source
    }
    _ = signalSources // keep alive for process lifetime

    // Only read client stdin for interactive framed sessions so non-interactive commands
    // never consume bytes from a parent shell pipeline.
    let needsStdin = config.framed && (
        config.command == .capture || (config.command == .record && config.durationSeconds == nil)
    )
    if needsStdin {
        Thread.detachNewThread {
            var buffer = [UInt8](repeating: 0, count: 16 * 1024)
            while true {
                let count = Darwin.read(STDIN_FILENO, &buffer, buffer.count)
                if count > 0 {
                    let data = Data(buffer.prefix(count))
                    if !sendFrame(.stdin, data) { return }
                } else if count == 0 {
                    _ = sendFrame(.stdinEOF, Data())
                    return
                } else {
                    if errno == EINTR { continue }
                    _ = sendFrame(.stdinEOF, Data())
                    return
                }
            }
        }
    }

    // Read outbound frames from broker until exit frame or disconnect.
    while true {
        do {
            let frame = try BrokerWire.readFrame(fd: fd, maxPayloadBytes: BrokerConfig.maxClientInboundFrameBytes)
            switch frame.type {
            case .stdout:
                if !writeAllFD(STDOUT_FILENO, data: frame.payload) {
                    _ = Darwin.shutdown(fd, SHUT_RDWR)
                    Darwin.close(fd)
                    exit(0)
                }
            case .stderr:
                _ = writeAllFD(STDERR_FILENO, data: frame.payload)
            case .exit:
                let code = BrokerWire.decodeInt32Payload(frame.payload) ?? 0
                Darwin.close(fd)
                exit(code)
            default:
                break
            }
        } catch {
            Darwin.close(fd)
            logErrorMessage(code: "stream_stopped", message: "capture-helper broker connection closed unexpectedly")
            exit(1)
        }
    }
}

private final class ClientSignalState: @unchecked Sendable {
    private let lock = NSLock()
    private var signaled = false

    func markSignaled() -> Bool {
        lock.withLock {
            if signaled { return false }
            signaled = true
            return true
        }
    }
}

private enum BrokerConnectOutcome {
    case connected(Int32, BrokerHello)
    case legacyLockBusy
    case failed(Error)
}

private func connectOrSpawnBroker(
    socketPath: String,
    environment: [String: String]
) -> BrokerConnectOutcome {
    // Fast path: broker already listening.
    if let connected = tryConnectAndHandshake(socketPath: socketPath) {
        return .connected(connected.fd, connected.hello)
    }

    // Check lock state before spawning to preserve legacy/direct capture_busy immediately.
    var lockState = CaptureAccess.probeLockState(environment: environment)
    if lockState == .heldByOther {
        // Brief grace check in case a racing broker just took flock and is writing its marker.
        for _ in 0..<2 {
            Thread.sleep(forTimeInterval: 0.02)
            if let connected = tryConnectAndHandshake(socketPath: socketPath) {
                return .connected(connected.fd, connected.hello)
            }
            lockState = CaptureAccess.probeLockState(environment: environment)
            if lockState != .heldByOther { break }
        }
        if lockState == .heldByOther {
            return .legacyLockBusy
        }
    }

    if case .heldByBroker(let heldSocket) = lockState,
       let heldSocket,
       heldSocket != socketPath {
        return .legacyLockBusy
    }

    if lockState == .free {
        do {
            try spawnDetachedBroker(
                executablePath: currentExecutablePath(),
                socketPath: socketPath,
                idleTimeout: BrokerConfig.autoSpawnIdleTimeout(environment: environment),
                environment: environment
            )
        } catch {
            return .failed(error)
        }
    }

    // Wait for our spawned broker (or a concurrently spawned broker) to start listening.
    let deadline = Date().addingTimeInterval(3.0)
    var delay: TimeInterval = 0.01
    var spawnedAgain = false

    while Date() < deadline {
        if let connected = tryConnectAndHandshake(socketPath: socketPath) {
            return .connected(connected.fd, connected.hello)
        }
        let state = CaptureAccess.probeLockState(environment: environment)
        switch state {
        case .heldByOther:
            // A legacy/direct process won the lock while we were starting.
            Thread.sleep(forTimeInterval: 0.02)
            if let connected = tryConnectAndHandshake(socketPath: socketPath) {
                return .connected(connected.fd, connected.hello)
            }
            if CaptureAccess.probeLockState(environment: environment) == .heldByOther {
                return .legacyLockBusy
            }
        case .heldByBroker(let heldSocket):
            if let heldSocket, heldSocket != socketPath {
                return .legacyLockBusy
            }
        case .free:
            // Previous broker might have finished an idle shutdown right as we connected; spawn once more.
            if !spawnedAgain && Date().addingTimeInterval(0.3) < deadline {
                spawnedAgain = true
                try? spawnDetachedBroker(
                    executablePath: currentExecutablePath(),
                    socketPath: socketPath,
                    idleTimeout: BrokerConfig.autoSpawnIdleTimeout(environment: environment),
                    environment: environment
                )
            }
        }
        Thread.sleep(forTimeInterval: delay)
        delay = min(delay * 1.4, 0.05)
    }

    return .failed(CaptureError.setupFailed("timed out connecting to capture-helper broker at \(socketPath)"))
}

private func tryConnectAndHandshake(socketPath: String) -> (fd: Int32, hello: BrokerHello)? {
    guard var addr = try? BrokerWire.makeUnixAddress(path: socketPath) else {
        return nil
    }
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    BrokerWire.configureSocketFD(fd)

    let connectResult = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
            Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard connectResult == 0 else {
        Darwin.close(fd)
        return nil
    }

    do {
        let frame = try BrokerWire.readFrame(fd: fd, maxPayloadBytes: BrokerConfig.maxClientInboundFrameBytes)
        guard frame.type == .hello else {
            Darwin.close(fd)
            return nil
        }
        let hello = try JSONDecoder().decode(BrokerHello.self, from: frame.payload)
        return (fd, hello)
    } catch {
        // Broker may have shut down from idle timeout right as we connected; let caller retry.
        Darwin.close(fd)
        return nil
    }
}

private func spawnDetachedBroker(
    executablePath: String,
    socketPath: String,
    idleTimeout: Double,
    environment: [String: String]
) throws {
    let args = [
        executablePath,
        "daemon",
        "--socket", socketPath,
        "--idle-timeout", String(idleTimeout),
        "--detached"
    ]
    var cArgs = args.map { strdup($0) }
    cArgs.append(nil)
    defer {
        for ptr in cArgs {
            if let ptr { free(ptr) }
        }
    }

    var envStrings: [String] = []
    for (key, value) in environment {
        envStrings.append("\(key)=\(value)")
    }
    var cEnv = envStrings.map { strdup($0) }
    cEnv.append(nil)
    defer {
        for ptr in cEnv {
            if let ptr { free(ptr) }
        }
    }

    var fileActions: posix_spawn_file_actions_t? = nil
    posix_spawn_file_actions_init(&fileActions)
    defer { posix_spawn_file_actions_destroy(&fileActions) }
    posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
    posix_spawn_file_actions_addopen(&fileActions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
    posix_spawn_file_actions_addopen(&fileActions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)

    var attrs: posix_spawnattr_t? = nil
    posix_spawnattr_init(&attrs)
    defer { posix_spawnattr_destroy(&attrs) }
    let flags: Int16 = Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)
    posix_spawnattr_setflags(&attrs, flags)

    var pid: pid_t = 0
    let status = posix_spawn(&pid, executablePath, &fileActions, &attrs, &cArgs, &cEnv)
    guard status == 0 else {
        throw CaptureError.setupFailed("failed to spawn capture-helper daemon: \(String(cString: strerror(status)))")
    }

    // Reap the spawned daemon if it exits early (e.g. lost a startup race to another daemon).
    let reapQueue = DispatchQueue.global(qos: .utility)
    let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: reapQueue)
    source.setEventHandler {
        var childStatus: Int32 = 0
        _ = waitpid(pid, &childStatus, WNOHANG)
        source.cancel()
    }
    source.resume()
}

private func handleLegacyLockBusy(_ config: Config) -> Never {
    if config.command == .doctor {
        // Run doctor directly so it preserves its exact report shape with capture_busy.
        let session = SessionIO.direct(config: config)
        Task {
            let code = await runDoctor(config, session: session)
            exit(code)
        }
        dispatchMain()
    }
    logError(CaptureError.captureBusy("another capture-helper command is using ScreenCaptureKit on this host; wait for it to finish"))
    exit(1)
}
