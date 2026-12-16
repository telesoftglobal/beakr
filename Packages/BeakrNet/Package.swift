// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "BeakrNet",
    platforms: [
        .iOS(.v18),
        .macOS(.v15),
        .watchOS(.v11)
    ],
    products: [
        .library(name: "BeakrNetCore", targets: ["BeakrNetCore"]),
        .library(name: "BeakrNetControl", targets: ["BeakrNetControl"]),
        .library(name: "BeakrNetData", targets: ["BeakrNetData"]),
        .library(name: "BeakrBlackboard", targets: ["BeakrBlackboard"]),
        .library(name: "BeakrNetTransfer", targets: ["BeakrNetTransfer"]),
        .library(name: "BeakrNetHost", targets: ["BeakrNetHost"]),
        .library(name: "BeakrNetOperations", targets: ["BeakrNetOperations"]),
        .library(name: "BeakrNetSecurity", targets: ["BeakrNetSecurity"]),
        .library(name: "BeakrNetAuthority", targets: ["BeakrNetAuthority"]),
        .library(name: "BeakrNetEnrollment", targets: ["BeakrNetEnrollment"]),
        .library(name: "BeakrNetEnrollmentHost", targets: ["BeakrNetEnrollmentHost"]),
        .library(name: "BeakrNetRelayTransport", targets: ["BeakrNetRelayTransport"]),
        .library(name: "BeakrNetTestSupport", targets: ["BeakrNetTestSupport"]),
        .executable(name: "BeakrNetHandoffLab", targets: ["BeakrNetHandoffLab"]),
        .executable(name: "BeakrNetRelayServer", targets: ["BeakrNetRelayServer"]),
        .executable(name: "BeakrNetNodeCLI", targets: ["BeakrNetNodeCLI"]),
        .executable(name: "BeakrNetCredentialTool", targets: ["BeakrNetCredentialTool"]),
        .executable(name: "BeakrNetAuthorityServer", targets: ["BeakrNetAuthorityServer"])
    ],
    targets: [
        .target(name: "BeakrNetCore"),
        .target(
            name: "BeakrNetControl",
            dependencies: ["BeakrNetCore"]
        ),
        .target(
            name: "BeakrNetData",
            dependencies: ["BeakrNetCore", "BeakrNetControl"]
        ),
        .target(
            name: "BeakrBlackboard",
            dependencies: ["BeakrNetCore", "BeakrNetControl", "BeakrNetData"]
        ),
        .target(
            name: "BeakrNetTransfer",
            dependencies: ["BeakrNetCore", "BeakrNetControl", "BeakrNetData"]
        ),
        .target(
            name: "BeakrNetHost",
            dependencies: ["BeakrNetCore", "BeakrNetControl", "BeakrNetData", "BeakrBlackboard", "BeakrNetTransfer", "BeakrNetSecurity", "BeakrNetAuthority", "BeakrNetOperations", "BeakrNetEnrollment"]
        ),
        .target(
            name: "BeakrNetOperations",
            dependencies: ["BeakrNetCore", "BeakrNetSecurity", "BeakrNetAuthority", "BeakrNetEnrollment"]
        ),
        .target(
            name: "BeakrNetSecurity",
            dependencies: ["BeakrNetCore"]
        ),
        .target(
            name: "BeakrNetAuthority",
            dependencies: ["BeakrNetCore", "BeakrNetSecurity"]
        ),
        .target(
            name: "BeakrNetEnrollment",
            dependencies: ["BeakrNetCore", "BeakrNetSecurity", "BeakrNetAuthority"]
        ),
        .target(
            name: "BeakrNetEnrollmentHost",
            dependencies: ["BeakrNetEnrollment", "BeakrNetHost", "BeakrNetCore", "BeakrNetSecurity"]
        ),
        .target(
            name: "BeakrNetRelayTransport",
            dependencies: ["BeakrNetCore", "BeakrNetSecurity", "BeakrNetAuthority"]
        ),
        .target(
            name: "BeakrNetTestSupport",
            dependencies: ["BeakrNetCore"]
        ),
        .target(
            name: "BeakrNetExperimentalSupport",
            dependencies: ["BeakrNetCore", "BeakrNetAuthority"]
        ),
        .executableTarget(
            name: "BeakrNetHandoffLab",
            dependencies: ["BeakrNetCore", "BeakrNetTestSupport"]
        ),
        .executableTarget(
            name: "BeakrNetRelayServer",
            dependencies: ["BeakrNetCore", "BeakrNetSecurity", "BeakrNetAuthority"]
        ),
        .executableTarget(
            name: "BeakrNetNodeCLI",
            dependencies: ["BeakrNetCore", "BeakrNetSecurity", "BeakrNetAuthority", "BeakrNetRelayTransport"]
        ),
        .executableTarget(
            name: "BeakrNetCredentialTool",
            dependencies: ["BeakrNetCore", "BeakrNetSecurity", "BeakrNetAuthority"]
        ),
        .executableTarget(
            name: "BeakrNetAuthorityServer",
            dependencies: ["BeakrNetCore", "BeakrNetSecurity", "BeakrNetAuthority", "BeakrNetOperations"]
        ),
        .executableTarget(
            name: "BeakrNetIdentityFixture",
            dependencies: ["BeakrNetExperimentalSupport"]
        ),
        .testTarget(
            name: "BeakrNetCoreTests",
            dependencies: ["BeakrNetCore", "BeakrNetSecurity", "BeakrNetAuthority", "BeakrNetRelayTransport", "BeakrNetTestSupport", "BeakrNetExperimentalSupport"]
        ),
        .testTarget(
            name: "BeakrNetControlTests",
            dependencies: ["BeakrNetControl", "BeakrNetCore", "BeakrNetTestSupport"]
        ),
        .testTarget(
            name: "BeakrNetDataTests",
            dependencies: ["BeakrNetData", "BeakrNetControl", "BeakrNetCore", "BeakrNetTestSupport"]
        ),
        .testTarget(
            name: "BeakrBlackboardTests",
            dependencies: ["BeakrBlackboard", "BeakrNetCore", "BeakrNetTestSupport"]
        ),
        .testTarget(
            name: "BeakrNetTransferTests",
            dependencies: ["BeakrNetTransfer", "BeakrNetCore", "BeakrNetTestSupport"]
        ),
        .testTarget(
            name: "BeakrNetHostTests",
            dependencies: ["BeakrNetHost", "BeakrNetCore", "BeakrNetData", "BeakrBlackboard", "BeakrNetTransfer", "BeakrNetAuthority", "BeakrNetEnrollment"]
        ),
        .testTarget(
            name: "BeakrNetOperationsTests",
            dependencies: ["BeakrNetOperations", "BeakrNetCore", "BeakrNetAuthority", "BeakrNetSecurity"]
        ),
        .testTarget(
            name: "BeakrNetEnrollmentTests",
            dependencies: ["BeakrNetEnrollment", "BeakrNetCore", "BeakrNetTestSupport"]
        ),
        .testTarget(
            name: "BeakrNetEnrollmentHostTests",
            dependencies: ["BeakrNetEnrollmentHost", "BeakrNetEnrollment", "BeakrNetCore", "BeakrNetSecurity"]
        ),
        .testTarget(
            name: "BeakrNetAppleIntegrationTests",
            dependencies: ["BeakrNetCore", "BeakrNetSecurity", "BeakrNetAuthority", "BeakrNetData", "BeakrNetHost", "BeakrNetOperations"],
            exclude: ["BeakrNetAppleIntegrationTests.xctestplan"]
        )
    ]
)
