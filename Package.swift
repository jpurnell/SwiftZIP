// swift-tools-version: 6.2
// legibility:description: Pure-Swift ZIP archive reader and writer.

import PackageDescription

let package = Package(
    name: "SwiftZIP",
    platforms: [.macOS(.v14), .iOS(.v17), .watchOS(.v10), .visionOS(.v1)],
    products: [
        .library(name: "SwiftZIP", targets: ["SwiftZIP"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-docc-plugin", from: "1.4.3"),
    ],
    targets: [
        .systemLibrary(
            name: "CZlib",
            path: "Sources/CZlib",
            // Tells SwiftPM what to install when zlib's headers are missing. Linux needs
            // the development package (`apt install zlib1g-dev`); Apple platforms ship zlib.
            pkgConfig: "zlib",
            providers: [.apt(["zlib1g-dev"]), .yum(["zlib-devel"]), .brew(["zlib"])]
        ),
        .target(
            name: "SwiftZIP",
            dependencies: ["CZlib"],
            path: "Sources/SwiftZIP",
            resources: [
                // Declared explicitly. An undeclared .docc trips SwiftPM's
                // "unhandled files" warning, and `exclude:` would silence that by
                // dropping the catalogue from the built documentation — green gate,
                // hollow docs. See docc_guidelines Pitfall 7.
                .copy("SwiftZIP.docc")
            ]
        ),
        .testTarget(
            name: "SwiftZIPTests",
            dependencies: ["SwiftZIP"],
            path: "Tests/SwiftZIPTests",
            resources: [.copy("Fixtures")]
        ),
    ]
)
