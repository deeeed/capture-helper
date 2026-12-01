import Darwin
import Foundation
import XCTest
@testable import capture_helper

final class BrokerUnitTests: XCTestCase {
    func testWireFrameRoundTripOverUnixSocketPair() throws {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        defer {
            close(fds[0])
            close(fds[1])
        }

        // Binary payload with NUL bytes, high bytes, and H.264 Annex B start code.
        let binaryPayload = Data([0x00, 0x00, 0x00, 0x01, 0x67, 0xFF, 0x00, 0xFE, 0x0A, 0x0D])
        XCTAssertTrue(BrokerWire.writeFrame(fd: fds[0], type: .stdout, payload: binaryPayload))
        XCTAssertTrue(BrokerWire.writeFrame(fd: fds[0], type: .exit, payload: BrokerWire.encodeInt32Payload(3)))

        let f1 = try BrokerWire.readFrame(fd: fds[1], maxPayloadBytes: 1024)
        XCTAssertEqual(f1.type, .stdout)
        XCTAssertEqual(f1.payload, binaryPayload)

        let f2 = try BrokerWire.readFrame(fd: fds[1], maxPayloadBytes: 1024)
        XCTAssertEqual(f2.type, .exit)
        XCTAssertEqual(BrokerWire.decodeInt32Payload(f2.payload), 3)
    }

    func testUnixSocketPathLengthGuardRejectsOverlongPaths() {
        let tooLong = "/tmp/" + String(repeating: "a", count: 120) + ".sock"
        XCTAssertThrowsError(try BrokerWire.makeUnixAddress(path: tooLong))
    }

    func testSessionIOResolvesRelativePathsAndBuffersChunkedStdin() async {
        let outBox = LockedData()
        let errBox = LockedData()
        let session = SessionIO(
            config: Config(),
            cwd: "/tmp/client-workdir",
            environment: [:],
            executablePath: "/usr/local/bin/capture-helper",
            isBrokerSession: true,
            stdoutHandler: { outBox.append($0) },
            stderrHandler: { errBox.append($0) }
        )

        XCTAssertEqual(session.resolveURL(for: "sub/out.mp4").path, "/tmp/client-workdir/sub/out.mp4")
        XCTAssertEqual(session.resolveURL(for: "/var/tmp/abs.mp4").path, "/var/tmp/abs.mp4")

        // Feed chunked lines with CRLF and LF split across writes.
        session.feedStdinData(Data("snap".utf8))
        session.feedStdinData(Data("shot a.png\r\nstop\nsnapshot b".utf8))
        session.finishStdin()

        let first = await session.nextStdinLine()
        let second = await session.nextStdinLine()
        let remaining = session.drainBufferedStdinLines()
        let eof = await session.nextStdinLine()

        XCTAssertEqual(first, "snapshot a.png")
        XCTAssertEqual(second, "stop")
        XCTAssertEqual(remaining, ["snapshot b"])
        XCTAssertNil(eof)

        session.writeString("hello")
        session.log("info", "ok")
        XCTAssertEqual(String(data: outBox.data, encoding: .utf8), "hello")
        XCTAssertTrue(String(data: errBox.data, encoding: .utf8)?.contains("\"msg\":\"ok\"") == true)
    }

    func testSessionIOCancelIsIdempotentAndInvokesLateHandlersImmediately() {
        let session = SessionIO(
            config: Config(),
            cwd: "/tmp",
            environment: [:],
            executablePath: "/usr/local/bin/capture-helper",
            isBrokerSession: true,
            stdoutHandler: { _ in },
            stderrHandler: { _ in }
        )

        var count = 0
        session.onCancel { count += 1 }
        session.cancel()
        session.cancel()
        XCTAssertEqual(count, 1)

        var lateCalled = false
        session.onCancel { lateCalled = true }
        XCTAssertTrue(lateCalled)
    }

    func testValidateAndUnlinkStaleSocketRefusesNonSocketsAndUnlinksOwnedSocket() throws {
        let shortId = String(UUID().uuidString.prefix(8))
        let baseDir = URL(fileURLWithPath: "/tmp/ch-unit-\(getuid())-\(shortId)")
        try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: baseDir) }

        // Regular file must not be unlinked.
        let regularFile = baseDir.appendingPathComponent("regular").path
        try Data("keep".utf8).write(to: URL(fileURLWithPath: regularFile))
        XCTAssertThrowsError(try validateAndUnlinkStaleSocket(at: regularFile))
        XCTAssertTrue(FileManager.default.fileExists(atPath: regularFile))

        // Directory must not be unlinked.
        let subDir = baseDir.appendingPathComponent("dir").path
        try FileManager.default.createDirectory(atPath: subDir, withIntermediateDirectories: true)
        XCTAssertThrowsError(try validateAndUnlinkStaleSocket(at: subDir))
        XCTAssertTrue(FileManager.default.fileExists(atPath: subDir))

        // Symlink must not be unlinked.
        let symlinkPath = baseDir.appendingPathComponent("link").path
        try FileManager.default.createSymbolicLink(atPath: symlinkPath, withDestinationPath: regularFile)
        XCTAssertThrowsError(try validateAndUnlinkStaleSocket(at: symlinkPath))
        var st = stat()
        XCTAssertEqual(lstat(symlinkPath, &st), 0)

        // Owned Unix socket IS unlinked cleanly.
        let sockPath = baseDir.appendingPathComponent("stale.sock").path
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        var addr = try BrokerWire.makeUnixAddress(path: sockPath)
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(rc, 0)
        Darwin.close(fd)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sockPath))
        XCTAssertNoThrow(try validateAndUnlinkStaleSocket(at: sockPath))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sockPath))
    }

    func testCaptureLimitsRejectsInvalidParameters() {
        var cfg = Config()
        XCTAssertNoThrow(try CaptureLimits.validate(cfg))

        cfg.maxFps = 0
        XCTAssertThrowsError(try CaptureLimits.validate(cfg))
        cfg.maxFps = Int32.max
        XCTAssertThrowsError(try CaptureLimits.validate(cfg))

        cfg = Config()
        cfg.maxSize = 1
        XCTAssertThrowsError(try CaptureLimits.validate(cfg))
        cfg.maxSize = 100_000
        XCTAssertThrowsError(try CaptureLimits.validate(cfg))

        cfg = Config()
        cfg.durationSeconds = .infinity
        XCTAssertThrowsError(try CaptureLimits.validate(cfg))
        cfg.durationSeconds = -5
        XCTAssertThrowsError(try CaptureLimits.validate(cfg))
    }

    func testSessionIOStdinOverflowCancelsSession() async {
        let errBox = LockedData()
        let session = SessionIO(
            config: Config(),
            cwd: "/tmp",
            environment: [:],
            executablePath: "/usr/local/bin/capture-helper",
            isBrokerSession: true,
            stdoutHandler: { _ in },
            stderrHandler: { errBox.append($0) }
        )

        let oversized = Data(repeating: UInt8(ascii: "x"), count: SessionIO.maxStdinBufferBytes + 64)
        session.feedStdinData(oversized)

        XCTAssertTrue(session.isCancelled)
        let errText = String(data: errBox.data, encoding: .utf8) ?? ""
        XCTAssertTrue(errText.contains("\"stdin_overflow\""), errText)
        let line = await session.nextStdinLine()
        XCTAssertNil(line)
    }

    func testSessionIONextStdinLineWakesOnTaskCancellation() async {
        let session = SessionIO(
            config: Config(),
            cwd: "/tmp",
            environment: [:],
            executablePath: "/usr/local/bin/capture-helper",
            isBrokerSession: true,
            stdoutHandler: { _ in },
            stderrHandler: { _ in }
        )

        let readerTask = Task<String?, Never> {
            await session.nextStdinLine()
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
        readerTask.cancel()
        let result = await readerTask.value
        XCTAssertNil(result)
    }

    func testActiveRecordingPathsReservesCanonicalOutputAndSidecar() throws {
        let shortId = String(UUID().uuidString.prefix(8))
        let outViaTmp = URL(fileURLWithPath: "/tmp/ch-res-\(shortId).mp4")
        let outViaPrivateTmp = URL(fileURLWithPath: "/private/tmp/ch-res-\(shortId).mp4")
        let sidecarPath = URL(fileURLWithPath: "/tmp/ch-res-\(shortId).mp4.timing.json")

        let keys = try ActiveRecordingPaths.reserve(outputURL: outViaTmp)
        defer { ActiveRecordingPaths.release(keys) }

        XCTAssertThrowsError(try ActiveRecordingPaths.reserve(outputURL: outViaPrivateTmp))
        XCTAssertThrowsError(try ActiveRecordingPaths.reserve(outputURL: sidecarPath))

        ActiveRecordingPaths.release(keys)
        let reacquired = try ActiveRecordingPaths.reserve(outputURL: outViaPrivateTmp)
        ActiveRecordingPaths.release(reacquired)
    }
}

private final class LockedData: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Data()

    var data: Data {
        lock.withLock { storage }
    }

    func append(_ chunk: Data) {
        lock.withLock { storage.append(chunk) }
    }
}
