// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "HeatwaveCore",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "HeatwaveCore", targets: ["HeatwaveCore"]),
        .executable(name: "heatwave-probe", targets: ["heatwave-probe"]),
    ],
    targets: [
        .target(name: "HeatwaveCore", resources: [.copy("Resources/Steward")]),
        .executableTarget(name: "heatwave-probe", dependencies: ["HeatwaveCore"]),
        .testTarget(
            name: "HeatwaveCoreTests", dependencies: ["HeatwaveCore"],
            resources: [.copy("Fixtures")]
        ),
    ]
)
