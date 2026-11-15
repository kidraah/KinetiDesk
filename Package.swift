// swift-tools-version: 6.0
//
// KinetiDesk — local-first macOS Workspace State Restorer (DeskState)
// and Project Context Memory System (ContextSwitch).
//
// Module layout (one module per ownership boundary so agents can build in isolation):
//
//   KinetiModels    Sources/Models                         frozen value types + service protocols
//   KinetiAdapters  Sources/Adapters + ShellHookGenerator  capability-aware app adapters
//   KinetiServices  Sources/Services (rest)                SQLite, inference, export, IPC
//   KinetiEngine    Sources/WindowEngine + ContextEngine   AX window engine, displays, capture
//   KinetiDesk      Sources/UI + Sources/App               SwiftUI GUI / menu-bar app (executable)
//   kdesk           Sources/CLI                            thin IPC CLI (executable)
//
import Foundation
import PackageDescription

// Tests use swift-testing. With Command Line Tools only (no Xcode), Testing.framework sits outside
// the default search path and SwiftPM's generated test runner never sees per-target flags (so tests
// would silently not run). Use `make test`, which passes the framework paths on the command line.

let package = Package(
    name: "KinetiDesk",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "KinetiDesk", targets: ["KinetiDesk"]),
        .executable(name: "kdesk", targets: ["kdesk"]),
    ],
    targets: [
        .target(
            name: "KinetiModels",
            path: "Sources/Models"
        ),
        .target(
            name: "KinetiAdapters",
            dependencies: ["KinetiModels"],
            path: "Sources",
            exclude: ["Models", "WindowEngine", "ContextEngine", "UI", "App", "CLI",
                      // Every Services file except ShellHookGenerator.swift (list new Services files here).
                      "Services/ContextDatabase.swift", "Services/ProjectInferenceEngine.swift",
                      "Services/ProfileExporter.swift", "Services/IPCServerClient.swift"],
            sources: ["Adapters", "Services/ShellHookGenerator.swift"]
        ),
        .target(
            name: "KinetiServices",
            dependencies: ["KinetiModels"],
            path: "Sources/Services",
            exclude: ["ShellHookGenerator.swift"],
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .target(
            name: "KinetiEngine",
            dependencies: ["KinetiModels"],
            path: "Sources",
            exclude: ["Models", "Adapters", "Services", "UI", "App", "CLI"],
            sources: ["WindowEngine", "ContextEngine"],
            linkerSettings: [.linkedFramework("ApplicationServices"), .linkedFramework("AppKit")]
        ),
        .executableTarget(
            name: "KinetiDesk",
            dependencies: ["KinetiModels", "KinetiAdapters", "KinetiServices", "KinetiEngine"],
            path: "Sources",
            exclude: ["Models", "Adapters", "Services", "WindowEngine", "ContextEngine", "CLI"],
            sources: ["UI", "App"],
            linkerSettings: [.linkedFramework("Carbon"), .linkedFramework("ServiceManagement")]
        ),
        .executableTarget(
            name: "kdesk",
            dependencies: ["KinetiModels", "KinetiServices"],
            path: "Sources/CLI"
        ),
        .testTarget(
            name: "AdapterTests",
            dependencies: ["KinetiModels", "KinetiAdapters"],
            path: "Tests/KinetiDeskTests",
            exclude: ["PersistenceTests.swift", "EngineTests.swift"],
            sources: ["AdapterTests.swift"]
        ),
        .testTarget(
            name: "PersistenceTests",
            dependencies: ["KinetiModels", "KinetiServices"],
            path: "Tests/KinetiDeskTests",
            exclude: ["AdapterTests.swift", "EngineTests.swift"],
            sources: ["PersistenceTests.swift"]
        ),
        .testTarget(
            name: "EngineTests",
            dependencies: ["KinetiModels", "KinetiEngine"],
            path: "Tests/KinetiDeskTests",
            exclude: ["AdapterTests.swift", "PersistenceTests.swift"],
            sources: ["EngineTests.swift"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
