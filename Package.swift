// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "FanPulse",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "HardwareSMC", targets: ["HardwareSMC"]),
        .library(name: "HardwareSensors", targets: ["HardwareSensors"]),
        .library(name: "LoadSampler", targets: ["LoadSampler"]),
        .library(name: "ThermalControlCore", targets: ["ThermalControlCore"]),
        .library(name: "HelperXPC", targets: ["HelperXPC"]),
        .library(name: "FanControlHelperCore", targets: ["FanControlHelperCore"]),
        .library(name: "MonitorAppCore", targets: ["MonitorAppCore"]),
        .executable(name: "fanpulse-probe", targets: ["HardwareProbe"]),
        .executable(name: "fanpulse-helper", targets: ["FanControlHelper"]),
        .executable(name: "fanpulse", targets: ["MonitorApp"]),
    ],
    targets: [
        .target(
            name: "CHardwarePrivate",
            path: "Sources/CHardwarePrivate",
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedFramework("CoreFoundation"),
                .linkedFramework("IOKit"),
            ]
        ),
        .target(
            name: "HardwareSMC",
            dependencies: ["CHardwarePrivate"],
            path: "Sources/HardwareSMC",
            linkerSettings: [
                .linkedFramework("IOKit"),
            ]
        ),
        .target(
            name: "HardwareSensors",
            dependencies: ["HardwareSMC", "CHardwarePrivate"],
            path: "Sources/HardwareSensors",
            linkerSettings: [
                .linkedFramework("IOKit"),
            ]
        ),
        .target(
            name: "LoadSampler",
            dependencies: [],
            path: "Sources/LoadSampler",
            linkerSettings: [
                .linkedFramework("IOKit"),
            ]
        ),
        .target(
            name: "ThermalControlCore",
            dependencies: ["HardwareSMC", "HardwareSensors", "LoadSampler"],
            path: "Sources/ThermalControlCore"
        ),
        .target(
            name: "HelperXPC",
            dependencies: [],
            path: "Sources/HelperXPC",
            linkerSettings: [
                .linkedFramework("Security"),
                .linkedFramework("ServiceManagement"),
            ]
        ),
        .target(
            name: "FanControlHelperCore",
            dependencies: [
                "HelperXPC",
                "HardwareSMC",
                "HardwareSensors",
                "ThermalControlCore",
            ],
            path: "Sources/FanControlHelperCore",
            linkerSettings: [
                .linkedFramework("IOKit"),
            ]
        ),
        .target(
            name: "MonitorAppCore",
            dependencies: [
                "HardwareSMC",
                "HardwareSensors",
                "LoadSampler",
                "ThermalControlCore",
                "HelperXPC",
            ],
            path: "Sources/MonitorAppCore",
            linkerSettings: [
                .linkedFramework("IOKit"),
            ]
        ),
        .executableTarget(
            name: "HardwareProbe",
            dependencies: ["HardwareSMC", "HardwareSensors", "LoadSampler"],
            path: "Sources/HardwareProbe"
        ),
        .executableTarget(
            name: "FanControlHelper",
            dependencies: [
                "FanControlHelperCore",
                "HelperXPC",
                "HardwareSMC",
                "HardwareSensors",
                "ThermalControlCore",
            ],
            path: "Sources/FanControlHelper",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("Security"),
            ]
        ),
        .executableTarget(
            name: "MonitorApp",
            dependencies: [
                "MonitorAppCore",
                "HardwareSMC",
                "HardwareSensors",
                "LoadSampler",
                "ThermalControlCore",
                "HelperXPC",
            ],
            path: "Sources/MonitorApp",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("Carbon"),
                .linkedFramework("IOKit"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("SwiftUI"),
            ]
        ),
        .testTarget(
            name: "HardwareSMCTests",
            dependencies: ["HardwareSMC", "CHardwarePrivate"],
            path: "Tests/HardwareSMCTests"
        ),
        .testTarget(
            name: "HardwareSensorsTests",
            dependencies: ["HardwareSensors", "HardwareSMC"],
            path: "Tests/HardwareSensorsTests"
        ),
        .testTarget(
            name: "LoadSamplerTests",
            dependencies: ["LoadSampler"],
            path: "Tests/LoadSamplerTests"
        ),
        .testTarget(
            name: "ThermalControlCoreTests",
            dependencies: ["ThermalControlCore", "HardwareSMC", "HardwareSensors", "LoadSampler"],
            path: "Tests/ThermalControlCoreTests"
        ),
        .testTarget(
            name: "HelperXPCTests",
            dependencies: [
                "HelperXPC",
                "FanControlHelperCore",
                "HardwareSMC",
                "HardwareSensors",
                "ThermalControlCore",
            ],
            path: "Tests/HelperXPCTests"
        ),
        .testTarget(
            name: "MonitorAppTests",
            dependencies: ["MonitorApp", "MonitorAppCore", "HardwareSMC", "HardwareSensors"]
        ),
        .testTarget(
            name: "MonitorAppCoreTests",
            dependencies: [
                "MonitorAppCore",
                "HelperXPC",
                "FanControlHelperCore",
                "HardwareSMC",
                "HardwareSensors",
                "LoadSampler",
                "ThermalControlCore",
            ],
            path: "Tests/MonitorAppCoreTests"
        ),
    ]
)
