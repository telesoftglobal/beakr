import Foundation
import BeakrNetAuthority

// Disposable test helper. Never pass live authority data to this executable.
let arguments = Array(CommandLine.arguments.dropFirst())
guard arguments.count == 3 else { exit(2) }
do {
    let input = try JSONDecoder().decode(ExperimentalIdentityProcessFixture.Input.self,
                                         from: Data(contentsOf: URL(fileURLWithPath: arguments[1])))
    let ready = URL(fileURLWithPath: arguments[2])
    switch arguments[0] {
    case "stage-partial":
        try ExperimentalIdentityProcessFixture.stage(input) {
            try Data().write(to: ready)
            Thread.sleep(forTimeInterval: 30)
        }
    case "stage":
        try ExperimentalIdentityProcessFixture.stage(input) {}
        try Data().write(to: ready)
        Thread.sleep(forTimeInterval: 30)
    case "recover":
        _ = try ExperimentalIdentityProcessFixture.recover(input)
    default:
        exit(2)
    }
} catch {
    exit(1)
}
