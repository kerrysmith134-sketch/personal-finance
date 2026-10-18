// swift-tools-version:5.9
import PackageDescription

// 语账转发（路线 A 的服务端）：**无状态** OpenAI 兼容中转。
// 刻意做成独立包：不进主 workspace（主包的 swift build/test 与出网卫生检查都不应被它影响），
// 它有自己的 CI job。部署形态见 README.md（任意能跑 Swift 的盒子/容器都行）。
let package = Package(
    name: "YuzhangRelay",
    platforms: [.macOS(.v13)],
    dependencies: [
        .package(url: "https://github.com/vapor/vapor.git", from: "4.99.0"),
    ],
    targets: [
        .executableTarget(
            name: "RelayServer",
            dependencies: [.product(name: "Vapor", package: "vapor")]
        ),
        .testTarget(
            name: "RelayServerTests",
            dependencies: [
                .product(name: "Vapor", package: "vapor"),
                .target(name: "RelayServer"),
            ]
        ),
    ]
)
