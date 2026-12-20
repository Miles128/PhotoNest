# PhotoNestCoreTests

当前开发机只安装了 Command Line Tools，不包含 `XCTest` / Swift Testing 模块，因此仓库不使用 `swift test` 测试目标。

核心回归检查与集成检查统一放在可执行目标 `PhotoNestCoreChecks` 中：

```bash
swift run PhotoNestCoreChecks
```

覆盖范围包括规则/智能相册/去重/截图解析/阈值等纯逻辑、数据库迁移与增量清理，以及真实文件、Vision、Core Image、隔离区还原等集成路径。
