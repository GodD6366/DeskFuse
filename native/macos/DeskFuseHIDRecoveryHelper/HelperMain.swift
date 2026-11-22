import Darwin
import Foundation

@main
enum DeskFuseHIDRecoveryHelperMain {
    @MainActor
    static func main() async {
        let raw = Array(CommandLine.arguments.dropFirst())
        if raw.isEmpty {
            HelperOutput.info(HelperArguments.usage)
            exit(0)
        }

        do {
            let arguments = try HelperArguments.parse(raw)
            if arguments.showHelp {
                HelperOutput.info(HelperArguments.usage)
                exit(0)
            }
            let coordinator = HelperCoordinator(arguments: arguments)
            try await coordinator.run()
        } catch {
            HelperOutput.error("\(error)")
            exit(2)
        }
    }
}
