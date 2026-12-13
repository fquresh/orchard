import Foundation
import NIOCore
import OrchCore
import Testing

@testable import OrchTransport

/// Makes a socket file with no listener: a process bound it and ended with no cleanup.
private func makeStaleSocket(at path: String) throws {
    let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
    try #require(descriptor >= 0)
    defer { close(descriptor) }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    try #require(bytes.count < MemoryLayout.size(ofValue: address.sun_path))
    withUnsafeMutableBytes(of: &address.sun_path) { buffer in
        buffer.copyBytes(from: bytes)
    }
    let result = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    try #require(result == 0)
}

/// The first accepted link of a listener.
private func firstAccept(_ listener: NIOListener) async throws -> AcceptedLink {
    var accepts = listener.connections.makeAsyncIterator()
    return try #require(await accepts.next())
}

@Suite("NIO links")
struct NIOLinkTests {
    @Test("bytes go both ways, and a close ends the other end", arguments: Transport.allCases)
    func bytesBothWays(transport: Transport) async throws {
        let directory = try TempDirectory()
        defer { directory.remove() }
        let (listener, connector) = try await transport.listen(in: directory)
        let client = try await connector.connect()
        let accepted = try await firstAccept(listener)
        switch (transport, accepted.peer) {
        case (.unixSocket, .unix): break
        case (.tcp, .tcp(let address, let port)):
            #expect(address == "127.0.0.1")
            #expect(port > 0)
        default: Issue.record("wrong peer: \(accepted.peer)")
        }
        try await client.send([1, 2, 3])
        #expect(await accepted.link.receive() == [1, 2, 3])
        try await accepted.link.send(Array("welcome".utf8))
        #expect(await client.receive() == Array("welcome".utf8))

        // 1,000,000 bytes arrive complete and in order. The reader takes them in many parts.
        let large = terminalBytes(from: 0, count: 1_000_000)
        let writer = Task { try await client.send(large) }
        var got: [UInt8] = []
        while got.count < large.count, let bytes = await accepted.link.receive() { got.append(contentsOf: bytes) }
        try await writer.value
        #expect(got == large)

        await client.close()
        #expect(await accepted.link.receive() == nil)
        await #expect(throws: LinkError.self) { try await client.send([4]) }
        await client.close()
        await accepted.link.close()
        await listener.close()
    }

    @Test("the socket file has the mode 0600 and its directory has the mode 0700")
    func socketModes() async throws {
        let directory = try TempDirectory()
        defer { directory.remove() }
        // The listener creates a directory that is not present.
        let fresh = directory.path + "/home/run"
        let first = try await NIOListener.bind(.unixSocket(path: fresh + "/d.sock"))
        #expect(TempDirectory.mode(of: fresh + "/d.sock") == 0o600)
        #expect(TempDirectory.mode(of: fresh) == 0o700)
        #expect(TempDirectory.mode(of: directory.path + "/home") == 0o700)
        #expect(first.port == nil)
        await first.close()
        // The listener removes its socket file at the close.
        #expect(!FileManager.default.fileExists(atPath: fresh + "/d.sock"))

        // The listener corrects a directory of the user that is open for other users.
        let open = directory.path + "/open"
        try FileManager.default.createDirectory(atPath: open, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: open)
        let second = try await NIOListener.bind(.unixSocket(path: open + "/d.sock"))
        #expect(TempDirectory.mode(of: open) == 0o700)
        #expect(TempDirectory.mode(of: open + "/d.sock") == 0o600)
        await second.close()
    }

    @Test("the listener replaces a stale socket file")
    func staleSocket() async throws {
        let directory = try TempDirectory()
        defer { directory.remove() }
        let path = directory.path + "/d.sock"
        try makeStaleSocket(at: path)
        #expect(FileManager.default.fileExists(atPath: path))
        // No listener: a dial is refused, as with no file.
        await #expect(throws: LinkError.self) { _ = try await NIOConnector(.unixSocket(path: path)).connect() }
        do {
            _ = try await NIOConnector(.unixSocket(path: path)).connect()
        } catch {
            #expect(error.isRefused)
        }

        let listener = try await NIOListener.bind(.unixSocket(path: path))
        #expect(TempDirectory.mode(of: path) == 0o600)
        let client = try await NIOConnector(.unixSocket(path: path)).connect()
        let accepted = try await firstAccept(listener)
        try await client.send([7])
        #expect(await accepted.link.receive() == [7])
        await client.close()
        await accepted.link.close()
        await listener.close()
    }

    @Test("the listener fails when a live listener owns the path, and the live listener stays")
    func liveSocket() async throws {
        let directory = try TempDirectory()
        defer { directory.remove() }
        let path = directory.path + "/d.sock"
        let live = try await NIOListener.bind(.unixSocket(path: path))
        do {
            let second = try await NIOListener.bind(.unixSocket(path: path))
            await second.close()
            Issue.record("the second listener got the path")
        } catch {
            guard case .addressInUse = error else {
                Issue.record("wrong error: \(error)")
                return
            }
        }
        // The live listener still accepts.
        #expect(TempDirectory.mode(of: path) == 0o600)
        let client = try await NIOConnector(.unixSocket(path: path)).connect()
        try await client.send([1])
        // The check of the second listener was the first accept.
        var accepts = live.connections.makeAsyncIterator()
        let probe = try #require(await accepts.next())
        #expect(await probe.link.receive() == nil)
        let accepted = try #require(await accepts.next())
        #expect(await accepted.link.receive() == [1])
        await client.close()
        await accepted.link.close()
        await probe.link.close()
        await live.close()
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test("the listener never removes a file that is not a socket")
    func notASocket() async throws {
        let directory = try TempDirectory()
        defer { directory.remove() }
        let path = directory.path + "/d.sock"
        try Data("keep me".utf8).write(to: URL(fileURLWithPath: path))
        await #expect(throws: LinkError.self) { _ = try await NIOListener.bind(.unixSocket(path: path)) }
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data("keep me".utf8))
        // A path that is too long for the system fails with a clear text, before each file change.
        let long = directory.path + "/" + String(repeating: "x", count: 120) + "/d.sock"
        do {
            _ = try await NIOListener.bind(.unixSocket(path: long))
            Issue.record("a long path was accepted")
        } catch {
            #expect("\(error)".contains("limit is 103"))
        }
        #expect(!FileManager.default.fileExists(atPath: directory.path + "/" + String(repeating: "x", count: 120)))
    }

    @Test("a dial with no listener is refused: no socket file, and a closed TCP port")
    func refused() async throws {
        let directory = try TempDirectory()
        defer { directory.remove() }
        do {
            _ = try await NIOConnector(.unixSocket(path: directory.path + "/none.sock")).connect()
            Issue.record("a dial with no socket file got a link")
        } catch {
            #expect(error.isRefused)
        }
        // A port that was bound and is closed now has no listener.
        let listener = try await NIOListener.bind(.tcp(host: "127.0.0.1", port: 0))
        let port = try #require(listener.port)
        await listener.close()
        do {
            _ = try await NIOConnector(.tcp(host: "127.0.0.1", port: port)).connect()
            Issue.record("a dial to a closed port got a link")
        } catch {
            #expect(error.isRefused, "\(error)")
        }
    }

    @Test("each TCP connection has the expected socket options, on both ends")
    func tcpOptions() async throws {
        let listener = try await NIOListener.bind(.tcp(host: "127.0.0.1", port: 0))
        let port = try #require(listener.port)
        let client = try await NIOConnector(.tcp(host: "127.0.0.1", port: port)).connect()
        let accepted = try await firstAccept(listener)
        for link in [client, accepted.link] {
            let channel = try #require(link as? NIOLink).channel
            func tcp(_ name: CInt) async throws -> CInt {
                try await channel.getOption(ChannelOptions.tcpOption(.init(rawValue: name))).get()
            }
            #expect(try await tcp(TCP_NODELAY) != 0)
            #expect(try await channel.getOption(ChannelOptions.socketOption(.so_keepalive)).get() != 0)
            #expect(try await tcp(TCP_KEEPALIVE) == 10)
            #expect(try await tcp(TCP_KEEPINTVL) == 5)
            #expect(try await tcp(TCP_KEEPCNT) == 3)
            #expect(try await tcp(TCP_RXT_CONNDROPTIME) == 15)
        }
        await client.close()
        await accepted.link.close()
        await listener.close()
    }

    @Test("a send waits while the peer reads nothing, and a close ends the wait", arguments: Transport.allCases)
    func backPressure(transport: Transport) async throws {
        let directory = try TempDirectory()
        defer { directory.remove() }
        let (listener, connector) = try await transport.listen(in: directory)
        let client = try await connector.connect()
        let accepted = try await firstAccept(listener)
        let progress = Progress()
        // 64 MiB is more than the socket buffers of both ends hold.
        let writer = Task {
            do {
                for _ in 0..<64 { try await client.send([UInt8](repeating: 1, count: 1 << 20)) }
                await progress.note("wrote all")
            } catch {
                await progress.note("write failed")
            }
        }
        // A bounded wait with no event to wait for: the test checks that the writer still waits after 200 ms.
        try await Task.sleep(for: .milliseconds(200))
        #expect(await progress.notes.isEmpty)
        // The reader takes a part. The writer goes on, and waits again.
        var taken = 0
        while taken < 4 << 20, let bytes = await accepted.link.receive() { taken += bytes.count }
        #expect(taken >= 4 << 20)
        #expect(await progress.notes.isEmpty)
        await client.close()
        await writer.value
        #expect(await progress.notes == ["write failed"])
        await accepted.link.close()
        await listener.close()
    }
}
