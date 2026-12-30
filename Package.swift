// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Prism",
    platforms: [.macOS("26.0")],
    targets: [
        .target(
            name: "RazerC",
            path: "Sources/RazerC",
            exclude: ["vendor/LICENSE-librazermacos"],
            cSettings: [
                .headerSearchPath("vendor"),
                .unsafeFlags(["-w", "-Os"]), // vendored driver is noisy; keep it as upstream ships it
            ],
            linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("CoreFoundation"), .linkedFramework("CoreGraphics")]
        ),
        .target(name: "SMC", path: "Sources/SMC", cSettings: [.unsafeFlags(["-Os"])], linkerSettings: [.linkedFramework("IOKit")]),
        .target(name: "DDC", path: "Sources/DDC", cSettings: [.unsafeFlags(["-Os"])], linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("CoreGraphics")]),
        // Root service that sets fan speeds (see its main.c).
        .executableTarget(
            name: "PrismFans",
            dependencies: ["SMC"],
            path: "Sources/FanHelper",
            cSettings: [.unsafeFlags(["-Os"])],
            linkerSettings: [.linkedFramework("Security"), .linkedFramework("CoreFoundation")]
        ),
        .executableTarget(
            name: "Prism",
            dependencies: ["RazerC", "SMC", "DDC"],
            path: "Sources/Prism",
            swiftSettings: [.swiftLanguageMode(.v5), .unsafeFlags(["-Osize"])],
            linkerSettings: [.linkedFramework("ServiceManagement")]
        ),
    ]
)
