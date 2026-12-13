// orch-hook: the hook client of orchard. Claude Code runs it for each hook event.
//
// It reads the JSON of the event from stdin, sends it to orchard on the unix socket `<home>/hook.sock`,
// and prints the reply on stdout. An empty reply means "no decision", so Claude Code goes on as if no hook existed.
//
//   orch-hook [--hold] [--socket <path>]
//     --hold     wait for a decision of the user: for the PermissionRequest hook (at most 10 minutes plus a margin)
//     --socket   the socket path. The default is `$ORCHARD_HOME/hook.sock`, then `~/.orchard/hook.sock`.
//
// The program always ends with exit code 0, also when the daemon is not running. Exit code 2 would block the tool call.
// It uses Darwin only, so it starts fast. The wire format is in `Sources/OrchardDaemonCore/Hooks/HookWire.swift`.
import Darwin
import Foundation

/// The wire constants. A copy of `HookWire`: the test `HookClientTests` runs this binary against the real server.
let magic = "ORCH-HOOK"
let wireVersion = 1
let maxPayload = 1_048_576
/// The wait for a reply to a telemetry event, in milliseconds. The daemon answers at once, so 5 s means a stuck daemon.
let quickWaitMs: Int64 = 5_000
/// The wait for a decision, in milliseconds. The daemon holds a request for 600 s; the margin lets it answer first.
let holdWaitMs: Int64 = 610_000
/// The wait to connect, in milliseconds. A local socket connects at once.
let connectWaitMs: Int64 = 2_000
/// The longest path of a unix socket on macOS, in bytes.
let maxSocketPath = 103

func note(_ text: String) {
    FileHandle.standardError.write(Data(("orch-hook: " + text + "\n").utf8))
}

/// Ends the program with no decision.
func finish() -> Never {
    exit(0)
}

func monotonicMs() -> Int64 {
    Int64(clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1_000_000)
}

signal(SIGPIPE, SIG_IGN)

var hold = false
var socketFlag: String?
var arguments = CommandLine.arguments.dropFirst()[...]
while let argument = arguments.popFirst() {
    switch argument {
    case "--hold": hold = true
    case "--socket":
        guard let value = arguments.popFirst(), !value.isEmpty else { note("--socket needs a path"); finish() }
        socketFlag = value
    default:
        note("unknown argument \(argument)")
        finish()
    }
}

let environment = ProcessInfo.processInfo.environment
let home = environment["ORCHARD_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? ((environment["HOME"] ?? NSHomeDirectory()) + "/.orchard")
let socketPath = socketFlag ?? (home + "/hook.sock")
guard socketPath.utf8.count <= maxSocketPath else { note("the socket path is too long"); finish() }

// Read the whole stdin, with the size limit.
var payload: [UInt8] = []
var chunk = [UInt8](repeating: 0, count: 16_384)
while true {
    let count = chunk.withUnsafeMutableBytes { read(0, $0.baseAddress, $0.count) }
    if count < 0 {
        if errno == EINTR { continue }
        note("cannot read stdin")
        finish()
    }
    if count == 0 { break }
    payload.append(contentsOf: chunk[0..<count])
    if payload.count > maxPayload { note("the payload is larger than \(maxPayload) bytes"); finish() }
}

// Connect with a time limit.
let fd = socket(AF_UNIX, SOCK_STREAM, 0)
guard fd >= 0 else { finish() }
var one: Int32 = 1
setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
let flags = fcntl(fd, F_GETFL)
_ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
var address = sockaddr_un()
address.sun_family = sa_family_t(AF_UNIX)
withUnsafeMutableBytes(of: &address.sun_path) { buffer in
    for (index, byte) in socketPath.utf8.enumerated() { buffer[index] = byte }
}
let connected = withUnsafePointer(to: &address) { pointer in
    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
}
if connected != 0 {
    guard errno == EINPROGRESS else { finish() }
    var wait = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
    guard poll(&wait, 1, Int32(connectWaitMs)) == 1 else { finish() }
    var error: Int32 = 0
    var size = socklen_t(MemoryLayout<Int32>.size)
    getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size)
    guard error == 0 else { finish() }
}
_ = fcntl(fd, F_SETFL, flags)

// Send the request.
let request = Array("\(magic) \(wireVersion) \(payload.count)\n".utf8) + payload
var sent = 0
while sent < request.count {
    let count = request[sent...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    if count < 0 {
        if errno == EINTR { continue }
        finish()
    }
    sent += count
}

// Wait for the reply, with the time limit, until the daemon closes the connection.
let deadline = monotonicMs() + (hold ? holdWaitMs : quickWaitMs)
var reply: [UInt8] = []
while true {
    let remaining = deadline - monotonicMs()
    if remaining <= 0 { finish() }
    var wait = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
    let ready = poll(&wait, 1, Int32(min(remaining, Int64(Int32.max))))
    if ready < 0 {
        if errno == EINTR { continue }
        finish()
    }
    if ready == 0 { continue }
    let count = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
    if count < 0 {
        if errno == EINTR { continue }
        finish()
    }
    if count == 0 { break }
    reply.append(contentsOf: chunk[0..<count])
    if reply.count > maxPayload { finish() }
}
close(fd)
var printed = 0
while printed < reply.count {
    let count = reply[printed...].withUnsafeBytes { write(1, $0.baseAddress, $0.count) }
    if count < 0 {
        if errno == EINTR { continue }
        break
    }
    printed += count
}
finish()
