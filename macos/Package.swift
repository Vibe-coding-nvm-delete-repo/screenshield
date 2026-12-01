// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ScreenShield",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .library(name: "ScreenShieldCore", targets: ["ScreenShieldCore"]),
        .executable(name: "ScreenShield", targets: ["ScreenShield"])
    ],
    targets: [
        .target(
            name: "ScreenShieldCore",
            path: "Sources/ScreenShieldCore"
        ),
        .executableTarget(
            name: "ScreenShield",
            dependencies: ["ScreenShieldCore"],
            path: "Sources/ScreenShield",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("Carbon"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("UserNotifications")
            ]
        ),
        .testTarget(
            name: "ScreenShieldCoreTests",
            dependencies: ["ScreenShieldCore"],
            path: "Tests/ScreenShieldCoreTests"
        )
    ]
)
