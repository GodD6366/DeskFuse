import Foundation
import Testing
@testable import DeskFuseApp

struct TerminateSignalRegressionTests {
    @Test
    @MainActor
    func scheduleRunsOutsideMainDispatchDrainSoNestedRunLoopCanRunMainActorTasks() async {
        var ranSynchronouslyInsideDispatch = false
        var terminateCallbackCount = 0
        var nestedMainActorTaskRan = false

        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let scheduler = MainRunLoopTerminationScheduler {
                terminateCallbackCount += 1
                // Mirror AppKit's `-[NSApplication _shouldTerminate]` when
                // `applicationShouldTerminate` returns `.terminateLater`:
                // schedule a `@MainActor` teardown Task and spin the main run loop
                // waiting for it. If this callback ran synchronously inside
                // `_dispatch_main_queue_drain`, the Task below would never start.
                Task { @MainActor in
                    nestedMainActorTaskRan = true
                }
                let deadline = Date().addingTimeInterval(1.0)
                while !nestedMainActorTaskRan, Date() < deadline {
                    RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
                }
                done.resume()
            }

            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    scheduler.schedule()
                    // Duplicate rapid SIGTERM signals before the RunLoop turn must coalesce.
                    scheduler.schedule()
                    ranSynchronouslyInsideDispatch = (terminateCallbackCount > 0)
                }
            }
        }

        #expect(!ranSynchronouslyInsideDispatch)
        #expect(terminateCallbackCount == 1)
        #expect(nestedMainActorTaskRan)
    }
}
