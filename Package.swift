// swift-tools-version: 5.9
// SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
// SPDX-License-Identifier: GPL-3.0-or-later

import PackageDescription

let package = Package(
    name: "Vidp",
    // The AppKit HUD uses NSGlassEffectView, introduced in macOS 26.
    platforms: [.macOS("26.0")],
    products: [
        .executable(name: "Vidp", targets: ["Vidp"])
    ],
    dependencies: [
        .package(
            url: "https://github.com/vidplabs/vingine.git",
            exact: "0.2.3"
        ),
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1")
    ],
    targets: [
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
