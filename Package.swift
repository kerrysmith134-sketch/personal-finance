// swift-tools-version: 6.1
import PackageDescription

// 语账 Financial OS v1.0 — 依赖方向冻结（docs/01 §2、docs/00 §6）：
//   Product → AI → Finance → Domain；Data → Domain（经 Protocol 依赖倒置）；Trust 横切。
// Domain 禁止依赖 SwiftUI/SQLite/Network/LLM。
let package = Package(
    name: "Yuzhang",
    platforms: [
        .iOS(.v18),
        .macOS(.v15),
    ],
    products: [
        .library(name: "YuzhangDomain", targets: ["YuzhangDomain"]),
        .library(name: "YuzhangFinance", targets: ["YuzhangFinance"]),
        .library(name: "YuzhangAI", targets: ["YuzhangAI"]),
        .library(name: "YuzhangTrust", targets: ["YuzhangTrust"]),
        .library(name: "YuzhangData", targets: ["YuzhangData"]),
        .library(name: "YuzhangProduct", targets: ["YuzhangProduct"]),
        .library(name: "YuzhangShared", targets: ["YuzhangShared"]),
        .executable(name: "YuzhangSeeder", targets: ["YuzhangSeeder"]),
    ],
    targets: [
        .target(name: "YuzhangShared"),
        .target(name: "YuzhangDomain"),
        .target(
            name: "YuzhangFinance",
            dependencies: ["YuzhangDomain", "YuzhangTrust", "YuzhangShared"]
        ),
        .target(
            name: "YuzhangTrust",
            dependencies: ["YuzhangDomain", "YuzhangShared"]
        ),
        .target(
            name: "YuzhangAI",
            dependencies: ["YuzhangDomain", "YuzhangFinance", "YuzhangTrust", "YuzhangShared"]
        ),
        .target(
            name: "YuzhangData",
            dependencies: ["YuzhangDomain", "YuzhangShared"]
        ),
        .executableTarget(
            name: "YuzhangSeeder",
            dependencies: ["YuzhangData", "YuzhangFinance", "YuzhangDomain", "YuzhangShared"]
        ),
        .target(
            name: "YuzhangProduct",
            dependencies: [
                "YuzhangDomain",
                "YuzhangFinance",
                "YuzhangAI",
                "YuzhangTrust",
                "YuzhangShared",
            ]
        ),
        .testTarget(
            name: "YuzhangDomainTests",
            dependencies: ["YuzhangDomain"]
        ),
        .testTarget(
            name: "YuzhangFinanceTests",
            dependencies: ["YuzhangFinance", "YuzhangAI", "YuzhangProduct", "YuzhangDomain", "YuzhangData", "YuzhangShared"],
            resources: [.copy("GoldenCases")]
        ),
        .testTarget(
            name: "YuzhangDataTests",
            dependencies: ["YuzhangData", "YuzhangFinance", "YuzhangAI", "YuzhangDomain", "YuzhangShared"]
        ),
        .testTarget(
            name: "YuzhangProductTests",
            // YuzhangData / YuzhangAI：产品层的集成测试要直接建库、注入 Mock 网关
            // （确认入账的结构化结果必须对着真实存储验证，不能用假对象）。
            dependencies: [
                "YuzhangProduct", "YuzhangFinance", "YuzhangDomain",
                "YuzhangShared", "YuzhangData", "YuzhangAI",
            ]
        ),
        .testTarget(
            name: "YuzhangAITests",
            dependencies: ["YuzhangAI", "YuzhangFinance", "YuzhangDomain"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
