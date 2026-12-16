import Foundation
import BeakrNetExperimentalSupport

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
    case "witness-init":
        try ExperimentalIdentityProcessFixture.initializeWitness(input)
    case "witness-admit":
        try ExperimentalIdentityProcessFixture.admitWitness(input)
    case "witness-finalize":
        try ExperimentalIdentityProcessFixture.finalizeWitness(input)
    case "witness-before":
        try ExperimentalIdentityProcessFixture.admitWitness(input, beforeWrite: {
            try Data().write(to: ready)
            Thread.sleep(forTimeInterval: 30)
        })
    case "witness-after":
        try ExperimentalIdentityProcessFixture.admitWitness(input, afterWrite: {
            try Data().write(to: ready)
            Thread.sleep(forTimeInterval: 30)
        })
    case "transaction-init":
        try ExperimentalIdentityProcessFixture.challengeTransaction(input, mode: "init")
    case "transaction-issue":
        try ExperimentalIdentityProcessFixture.challengeTransaction(input, mode: "issue")
    case "transaction-restart":
        try ExperimentalIdentityProcessFixture.challengeTransaction(input, mode: "restart")
    case "transaction-admit":
        try ExperimentalIdentityProcessFixture.challengeTransaction(input, mode: "admit")
    case "transaction-replace-enrollment":
        try ExperimentalIdentityProcessFixture.challengeTransaction(input, mode: "replace-enrollment", beforeCommit: {
            try Data().write(to: ready)
            Thread.sleep(forTimeInterval: 0.5)
        })
    case "transaction-before":
        try ExperimentalIdentityProcessFixture.challengeTransaction(input, mode: "admit", beforeCommit: {
            try Data().write(to: ready)
            Thread.sleep(forTimeInterval: 30)
        })
    case "transaction-after":
        try ExperimentalIdentityProcessFixture.challengeTransaction(input, mode: "admit", afterCommit: {
            try Data().write(to: ready)
            Thread.sleep(forTimeInterval: 30)
        })
    default:
        exit(2)
    }
} catch {
    exit(1)
}
