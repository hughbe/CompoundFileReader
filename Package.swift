// swift-tools-version:5.9
// Swift 5.9 and 5.10 build with this manifest. Swift 6 and later use Package@swift-6.0.swift, which is the same but
// builds in the Swift 6 language mode: keep the two in step.

import PackageDescription

let package = Package(
    name: "CompoundFileReader",
    products: [
        .library(name: "CompoundFileReader", targets: ["CompoundFileReader"]),
    ],
    dependencies: [
        .package(url: "https://github.com/hughbe/DataStream", from: "2.1.6"),
        .package(url: "https://github.com/hughbe/WindowsDataTypes", from: "1.2.3"),
    ],
    targets: [
        .target(name: "CompoundFileReader", dependencies: ["DataStream", "WindowsDataTypes"]),
        .testTarget(
            name: "CompoundFileReaderTests",
            dependencies: ["CompoundFileReader", "WindowsDataTypes"],
            resources: [.process("Resources")]),
    ]
)
