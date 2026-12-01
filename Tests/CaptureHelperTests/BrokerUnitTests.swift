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
