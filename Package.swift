// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "Skydive",
    platforms: [
        .macOS("27.0")
    ],
    products: [
        .library(name: "SkydiveCore", targets: ["SkydiveCore"]),
        .library(name: "SkydivePerception", targets: ["SkydivePerception"]),
        .library(name: "SkydiveAudio", targets: ["SkydiveAudio"]),
        .library(name: "SkydiveMotor", targets: ["SkydiveMotor"]),
        .library(name: "SkydiveProviders", targets: ["SkydiveProviders"]),
        .library(name: "SkydiveOrchestrator", targets: ["SkydiveOrchestrator"]),
        .library(name: "SkydiveUI", targets: ["SkydiveUI"]),
        .library(name: "SkydiveEval", targets: ["SkydiveEval"]),
        .executable(name: "SkydiveApp", targets: ["SkydiveApp"]),
        .executable(name: "SkydiveProbe", targets: ["SkydiveProbe"]),
        .executable(name: "SkydiveHIDInjector", targets: ["SkydiveHIDInjector"]),
        .executable(name: "SkydiveGridFixture", targets: ["SkydiveGridFixture"]),
        .executable(name: "SkydiveChartFixture", targets: ["SkydiveChartFixture"]),
        .executable(name: "SkydiveEditorFixture", targets: ["SkydiveEditorFixture"]),
        .executable(name: "SkydiveCanvasFixture", targets: ["SkydiveCanvasFixture"]),
        .executable(name: "SkydiveNoteFixture", targets: ["SkydiveNoteFixture"])
    ],
    targets: [
        // MARK: - Libraries (8)

        .target(
            name: "SkydiveCore",
            dependencies: [],
            path: "Sources/SkydiveCore"
        ),
        .target(
            name: "SkydivePerception",
            dependencies: [
                "SkydiveCore"
            ],
            path: "Sources/SkydivePerception"
        ),
        .target(
            name: "SkydiveAudio",
            dependencies: [
                "SkydiveCore"
            ],
            path: "Sources/SkydiveAudio"
        ),
        .target(
            name: "SkydiveMotor",
            dependencies: [
                "SkydiveCore"
            ],
            path: "Sources/SkydiveMotor"
        ),
        .target(
            name: "SkydiveProviders",
            dependencies: [
                "SkydiveCore"
            ],
            path: "Sources/SkydiveProviders"
        ),
        .target(
            name: "SkydiveOrchestrator",
            dependencies: [
                "SkydiveCore",
                "SkydivePerception",
                "SkydiveAudio",
                "SkydiveMotor",
                "SkydiveProviders"
            ],
            path: "Sources/SkydiveOrchestrator"
        ),
        .target(
            name: "SkydiveUI",
            dependencies: [
                "SkydiveCore",
                "SkydiveOrchestrator"
            ],
            path: "Sources/SkydiveUI",
            resources: [
                .copy("Resources/Fonts")
            ]
        ),
        .target(
            name: "SkydiveEval",
            dependencies: [
                "SkydiveCore",
                "SkydivePerception",
                "SkydiveMotor",
                "SkydiveProviders",
                "SkydiveOrchestrator",
                "SkydiveUI"
            ],
            path: "Sources/SkydiveEval"
        ),

        // MARK: - Executables (8)

        .executableTarget(
            name: "SkydiveApp",
            dependencies: [
                "SkydiveCore",
                "SkydivePerception",
                "SkydiveAudio",
                "SkydiveMotor",
                "SkydiveProviders",
                "SkydiveOrchestrator",
                "SkydiveUI",
                "SkydiveEval"
            ],
            path: "Sources/SkydiveApp"
        ),
        .executableTarget(
            name: "SkydiveProbe",
            path: "Sources/SkydiveProbe"
        ),
        .executableTarget(
            name: "SkydiveHIDInjector",
            dependencies: [],
            path: "Sources/SkydiveHIDInjector"
        ),
        .executableTarget(
            name: "SkydiveGridFixture",
            dependencies: [],
            path: "Sources/SkydiveGridFixture"
        ),
        .executableTarget(
            name: "SkydiveChartFixture",
            dependencies: [],
            path: "Sources/SkydiveChartFixture"
        ),
        .executableTarget(
            name: "SkydiveEditorFixture",
            dependencies: [],
            path: "Sources/SkydiveEditorFixture"
        ),
        .executableTarget(
            name: "SkydiveCanvasFixture",
            dependencies: [
                "SkydiveCore",
                "SkydiveUI"
            ],
            path: "Sources/SkydiveCanvasFixture"
        ),
        .executableTarget(
            name: "SkydiveNoteFixture",
            dependencies: [],
            path: "Sources/SkydiveNoteFixture"
        ),

        // MARK: - Tests (7)

        .testTarget(
            name: "SkydiveCoreTests",
            dependencies: [
                "SkydiveCore"
            ],
            path: "Tests/SkydiveCoreTests"
        ),
        .testTarget(
            name: "SkydivePerceptionTests",
            dependencies: [
                "SkydiveCore",
                "SkydivePerception"
            ],
            path: "Tests/SkydivePerceptionTests"
        ),
        .testTarget(
            name: "SkydiveMotorTests",
            dependencies: [
                "SkydiveCore",
                "SkydiveMotor"
            ],
            path: "Tests/SkydiveMotorTests"
        ),
        .testTarget(
            name: "SkydiveProvidersTests",
            dependencies: [
                "SkydiveCore",
                "SkydiveProviders"
            ],
            path: "Tests/SkydiveProvidersTests"
        ),
        .testTarget(
            name: "SkydiveOrchestratorTests",
            dependencies: [
                "SkydiveCore",
                "SkydivePerception",
                "SkydiveAudio",
                "SkydiveMotor",
                "SkydiveProviders",
                "SkydiveOrchestrator"
            ],
            path: "Tests/SkydiveOrchestratorTests"
        ),
        .testTarget(
            name: "SkydiveUITests",
            dependencies: [
                "SkydiveCore",
                "SkydiveOrchestrator",
                "SkydiveUI"
            ],
            path: "Tests/SkydiveUITests"
        ),
        .testTarget(
            name: "SkydiveEvalTests",
            dependencies: [
                "SkydiveCore",
                "SkydivePerception",
                "SkydiveMotor",
                "SkydiveProviders",
                "SkydiveOrchestrator",
                "SkydiveUI",
                "SkydiveEval"
            ],
            path: "Tests/SkydiveEvalTests"
        )
    ]
)
