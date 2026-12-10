// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "chord",
    platforms: [.macOS(.v13)],
    dependencies: [
        // 自动更新用 Sparkle；锁精确版本，避免构建时被 2.x 新版本悄悄改行为。
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1")
    ],
    targets: [
        // 包名全小写，target 名首字母大写，产物二进制就叫 Chord。
        .executableTarget(
            name: "Chord",
            dependencies: [.product(name: "Sparkle", package: "Sparkle")],
            path: "Sources/Chord"
        )
    ]
)
