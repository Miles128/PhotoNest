// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "PhotoNest",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "PhotoNestCore", targets: ["PhotoNestCore"]),
        .executable(name: "photonest", targets: ["PhotoNestCLI"]),
        .executable(name: "PhotoNestApp", targets: ["PhotoNestApp"]),
    ],
    targets: [
        // 系统框架（SQLite3 / ImageIO / Vision）全部来自 SDK，无第三方依赖。
        .target(name: "PhotoNestCore"),
        .executableTarget(name: "PhotoNestCLI", dependencies: ["PhotoNestCore"]),
        .executableTarget(name: "PhotoNestApp", dependencies: ["PhotoNestCore"]),
        // 零依赖自检：`swift run PhotoNestCoreChecks`。本机只装了 Command Line Tools，
        // 没有 XCTest / Testing 模块，所以用可执行程序承载单元与集成回归检查。
        .executableTarget(name: "PhotoNestCoreChecks", dependencies: ["PhotoNestCore"]),
    ]
)
