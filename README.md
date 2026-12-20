# PhotoNest

本地优先的 macOS 照片管理工具：只读扫描磁盘目录与系统「照片」图库，建立本地 SQLite 索引，提供智能标签、去重、废片/截图整理与非破坏式自动修图。默认完全离线，不依赖任何第三方包。

## 特性

- **只读索引**：扫描原始目录与系统照片图库，原图不改名、不移动、不删除；所有数据存于 `~/Library/Application Support/PhotoNest`。
- **离线智能分析**：OCR、内容分类、美学评分、人脸计数、清晰度与整图特征全部使用系统 Vision / Core Image；可选接入用户自备的 Core ML 模型。
- **规则与智能相册**：按路径 / EXIF / 时间 / 内容 / 相册组合条件打标签与评分，规则重跑不覆盖手动标签与手动评分。
- **清理中心**：疑似废片、截图信息提取、连拍选优、重复与近似照片查重；删除一律先移入隔离区，可还原。
- **自动修图**：曝光 / 色彩 / 拉直 / 透视 / 人像增强 / 老照片修复均以参数配方保存，原图不动，导出只写副本。
- **可选问答**：本机 Ollama 或用户显式授权的 OpenAI 兼容端点；云端文本与云端识图分别默认关闭，概览见 `docs/features.md`。

## 环境要求

- macOS 14+，Swift 6 工具链（`swift-tools-version: 5.9`）。
- 无第三方依赖（SQLite3 / ImageIO / Vision / Core Image / PhotoKit 均来自系统 SDK）。

## 构建与运行

```bash
# 开发运行（照片图库导入需打包为 .app 后使用）
swift run PhotoNestApp

# 打包为可双击的 dist/PhotoNest.app
Scripts/build-app.sh release
Scripts/build-app.sh release --open
```

### 自检

```bash
swift run PhotoNestCoreChecks
```

自检为可执行程序（当前 Command Line Tools 环境不含 XCTest / Testing 模块，因此不依赖 `swift test`）：包含纯函数与索引单元检查，以及真实文件 / Vision / Core Image / 隔离还原 / 旧库迁移的集成检查。

### 命令行（`photonest`）

```bash
swift run photonest scan ~/Pictures            # 建立 / 更新索引
swift run photonest roots                      # 查看来源
swift run photonest list                       # 列出索引照片
swift run photonest ai --kind=ocr              # 后台分析：ocr / classify / aesthetics / faces / quality / featurePrint
swift run photonest caption [--limit=10]       # 本机视觉模型生成描述
swift run photonest ask "去年在海边拍的照片有哪些？"  # 只读问答
```

## 目录结构

```
Sources/
├─ PhotoNestCore/       核心库：索引（按域拆分的 Database+*.swift）、扫描、规则、分析、去重、编辑与导出
├─ PhotoNestApp/        SwiftUI 界面与 AppState 状态编排（@Observable，支持按数据域增量刷新）
├─ PhotoNestCLI/        命令行入口 photonest
└─ PhotoNestCoreChecks/ 可执行回归自检（单元 + 集成）
docs/features.md        功能清单与设计约束
Scripts/                图标与打包脚本
```

## 设计原则

1. **只读优先**：扫描、索引、打标不改动原图；破坏性操作先隔离，可还原。
2. **存储分离**：索引、缩略图、蒙版、人脸头像都在 Application Support。
3. **零第三方依赖**。
4. **隐私默认开启**：云端发送默认关闭；画面描述只接受本机回环端点；API Key 只存系统钥匙串。

## 许可

MIT，见 `LICENSE`。
