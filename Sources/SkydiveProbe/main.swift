import Darwin
import Foundation

let exitStatus = await SkydiveProbeCLI.run()
if exitStatus != 0 {
    Darwin.exit(exitStatus)
}
