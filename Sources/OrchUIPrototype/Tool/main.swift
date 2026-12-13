// OrchProto: local profiling tools.
//
// Usage:
//   OrchProto serve-stress <socket> [--agents N] [--rate R] [--ticks T] [--moves M]
//       serves the stress fleet on a unix socket, until SIGINT or SIGTERM.
//   ORCHPROTO_MODE=probe OrchProto
//       opens the real fleet window on ORCHARD_SOCKET, measures it, writes PROBE_OUT (JSON) and quits.
//       The mode is an environment variable, not an argument. Reason: AppKit reads a plain argument as a file to
//       open, and SwiftUI then opens no window.
//   OrchProto mockups <folder>
//       renders the mockups to PNG files.
//   OrchProto bench [--trials N] [--agents N] [--only <input>] [--no-inspector] [--tab <tab>] [--palette] [--check-filter] [--shot <png>]
//       opens the real fleet window with the stress fleet, runs each input, prints its main-thread CPU and bodies.
//   OrchProto shots <folder>
//       writes pictures of the fleet window with a synthetic daemon, in dark and light, and times the diff tab.
//   OrchProto decide <socket> --cwd <path> --action <name> [--args <json object>] [--timeout <s>]
//       waits for the agent in <path> to need the user, sends one command, and waits for it to leave Needs you.
//
// Exit status: 0 on success, 1 on a failure, 2 for a usage error.
import Foundation
import OrchUIPrototype

let arguments = Array(CommandLine.arguments.dropFirst())
let usage = """
    Usage: OrchProto serve-stress <socket> [--agents N] [--rate R] [--ticks T] [--moves M] [--live-only]
           OrchProto mockups <folder>
           OrchProto bench [--trials N] [--agents N] [--only <input>] [--no-inspector] [--tab <tab>] [--palette] [--check-filter] [--shot <png>]
           OrchProto shots <folder>
           OrchProto decide <socket> --cwd <path> --action <name> [--args <json object>] [--timeout <s>]
           ORCHPROTO_MODE=probe OrchProto
    """
switch arguments.first ?? ProcessInfo.processInfo.environment["ORCHPROTO_MODE"] {
case "serve-stress":
    guard arguments.count >= 2, let options = StressOptions.parse(Array(arguments.dropFirst(2))) else {
        print(usage)
        exit(2)
    }
    MainActor.assumeIsolated { StressServer.run(socket: arguments[1], options: options) }
case "probe" where arguments.isEmpty:
    MainActor.assumeIsolated { ProbeApp.main() }
case "bench":
    MainActor.assumeIsolated { Bench.run(arguments: Array(arguments.dropFirst())) }
case "shots":
    guard arguments.count == 2 else {
        print(usage)
        exit(2)
    }
    MainActor.assumeIsolated { Shots.run(folder: arguments[1]) }
case "decide":
    guard let options = DecideTool.Options.parse(Array(arguments.dropFirst())) else {
        print(usage)
        exit(2)
    }
    Task { exit(await DecideTool.run(options)) }
    dispatchMain()
case "mockups":
    guard arguments.count == 2 else {
        print(usage)
        exit(2)
    }
    let status = MainActor.assumeIsolated { MockupRenderer.renderAll(into: URL(fileURLWithPath: arguments[1])) }
    exit(status)
default:
    print(usage)
    exit(arguments.first == "--help" ? 0 : 2)
}
