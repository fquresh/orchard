// The daemon of Orchard. The logic lives in OrchardDaemonCore, so the tests reach it.
import Foundation
import OrchardDaemonCore

let code = await OrchardCommand.main(arguments: Array(CommandLine.arguments.dropFirst()), environment: ProcessInfo.processInfo.environment)
exit(code)
