import Foundation
import ToasttyLinuxUI

LinuxCrashBacktrace.prepareProcess()

let status = MainActor.assumeIsolated { ToasttyLinuxMain.run(arguments: CommandLine.arguments) }
exit(status)
