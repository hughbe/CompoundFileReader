// swift-tools-version:6.0
// Swift 6 and later build with this manifest, in the Swift 6 language mode. Swift 5.9 and 5.10 use Package.swift, which
// is the same apart from the language mode: keep the two in step.

import PackageDescription

let package = Package(
    name: "CompoundFileReader",
    products: [
        .library(name: "CompoundFileReader", targets: ["CompoundFileReader"]),
    ],
    dependencies: [
        .package(url: "https://github.com/hughbe/DataStream", from: "2.1.5"),
        .package(url: "https://github.com/hughbe/WindowsDataTypes", from: "1.2.3"),
    ],
    targets: [
        .target(name: "CompoundFileReader", dependencies: ["DataStream", "WindowsDataTypes"]),
        .testTarget(
            name: "CompoundFileReaderTests",
            dependencies: ["CompoundFileReader", "WindowsDataTypes"],
            resources: [.process("Resources")]),
    ],
    swiftLanguageModes: [.v6]
)
