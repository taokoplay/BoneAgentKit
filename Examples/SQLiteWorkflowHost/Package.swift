// swift-tools-version: 5.9
import PackageDescription

// 独立消费公开产品，不给根包或 iOS 接入方引入数据库依赖。
let package = Package(
    name: "SQLiteWorkflowHost",
    platforms: [.macOS(.v13)],
    dependencies: [.package(path: "../..")],
    targets: [
        .executableTarget(
            name: "SQLiteWorkflowHost",
            dependencies: [
                .product(name: "BoneAgentKit", package: "BoneAgentKit"),
                .product(name: "BoneAgentTesting", package: "BoneAgentKit"),
            ]
        ),
    ]
)
