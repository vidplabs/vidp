// swift-tools-version: 5.9
// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import PackageDescription

let package = Package(
    name: "Vidp",
    platforms: [.macOS("15.0")],
    products: [
        .executable(name: "Vidp", targets: ["Vidp"]),
        .library(name: "VidpLibrary", targets: ["VidpLibrary"])
    ],
    dependencies: [
        .package(
            url: "https://github.com/vidplabs/vingine.git",
            exact: "0.2.3"
        ),
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.11.0"),
        .package(url: "https://github.com/groue/GRDB.swift.git", exact: "7.12.1")
    ],
    targets: [
        .target(
            name: "VidpLibrary",
            dependencies: [.product(name: "GRDB", package: "GRDB.swift")],
            path: "Library/Sources/VidpLibrary"
        ),
        .testTarget(
            name: "VidpLibraryTests",
            dependencies: ["VidpLibrary", .product(name: "GRDB", package: "GRDB.swift")],
            path: "Library/Tests/VidpLibraryTests"
        ),
        .systemLibrary(
            name: "CMPV",
            path: "Sources/CMPV",
            pkgConfig: "mpv",
            providers: [.brew(["mpv", "pkg-config"])]
        ),
        .systemLibrary(name: "CPIP", path: "Sources/CPIP"),
        .testTarget(name: "VidpTests", dependencies: ["Vidp"], path: "Tests"),
        .executableTarget(
            name: "Vidp",
            dependencies: [
                "CMPV",
                "CPIP",
                "VidpLibrary",
                .product(name: "VidpEngine", package: "vingine"),
                .product(name: "Sparkle", package: "Sparkle"),
            ],
            path: "Sources",
            exclude: ["CMPV", "CPIP"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("MediaPlayer"),
                .unsafeFlags([
                    "-F/System/Library/PrivateFrameworks",
                    "-Xlinker", "-rpath", "-Xlinker", "/opt/homebrew/opt/mpv/lib",
                    "-Xlinker", "-rpath", "-Xlinker", "/usr/local/opt/mpv/lib",
                ]),
                .linkedFramework("PIP"),
            ]
        ),
    ]
)
