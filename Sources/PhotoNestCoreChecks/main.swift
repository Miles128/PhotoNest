import Foundation
import CoreGraphics
import Darwin
import SQLite3
import PhotoNestCore

/// 核心逻辑回归自检。
/// 本机只装了 Command Line Tools（没有 XCTest / Testing 模块），所以用可执行程序承载检查：
/// `swift run PhotoNestCoreChecks`，失败时退出码为 1。

struct CheckFailure: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

func require(_ condition: Bool, _ message: @autoclosure () -> String) throws {
    if !condition { throw CheckFailure(message: message()) }
}

func require<T>(_ value: T?, _ message: @autoclosure () -> String) throws -> T {
    guard let value else { throw CheckFailure(message: message()) }
    return value
}

func makeAsset(id: Int64 = 1,
               fileName: String = "IMG_0001.jpg",
               camera: String? = "iPhone 15 Pro",
               width: Int = 4032,
               height: Int = 3024,
               fileSize: Int64 = 1_000_000,
               takenAt: Date? = Date(timeIntervalSince1970: 1_700_000_000),
               thumbKey: String? = nil,
               ocrText: String? = nil,
               faceCount: Int? = nil,
               source: MediaSource = .file) -> PhotoAsset {
    PhotoAsset(id: id,
               path: "/tmp/\(fileName)",
               fileName: fileName,
               fileSize: fileSize,
               mtime: Date(timeIntervalSince1970: 1_700_000_000),
               width: width,
               height: height,
               takenAt: takenAt,
               camera: camera,
               lens: nil,
               iso: 100,
               gpsLat: nil,
               gpsLon: nil,
               thumbKey: thumbKey ?? "thumb-\(id)",
               source: source,
               ocrText: ocrText,
               didOCR: ocrText != nil,
               faceCount: faceCount)
}

// MARK: - 配方兼容

/// 旧版本只存了 kind，新加的字段必须全部有默认值，否则老编辑记录会解码失败。
func checkEditRecipeDecodesLegacyJSON() throws {
    let legacy = Data(#"{"kind":"beautify"}"#.utf8)
    let recipe = try JSONDecoder().decode(EditRecipe.self, from: legacy)

    try require(recipe.kind == .beautify, "kind 解码失败")
    try require(recipe.strength == 1, "strength 默认值应为 1")
    try require(recipe.contrast == 1, "contrast 默认值应为 1")
    try require(recipe.saturation == 1, "saturation 默认值应为 1")
    try require(recipe.blackPoint == [0, 0, 0], "blackPoint 默认值不对")
    try require(recipe.whitePoint == [1, 1, 1], "whitePoint 默认值不对")
    try require(recipe.channelGain == [1, 1, 1], "channelGain 默认值不对")
    try require(recipe.coreMLStrength == 0, "coreMLStrength 默认值应为 0")
    try require(recipe.notes.isEmpty, "notes 默认值应为空")
    try require(recipe.faceRects.isEmpty, "faceRects 默认值应为空")
}

func checkEditRecipeRoundTrip() throws {
    var original = EditRecipe(kind: .restore)
    original.notes = ["去噪"]
    original.denoise = 0.4
    let data = try JSONEncoder().encode(original)
    let decoded = try JSONDecoder().decode(EditRecipe.self, from: data)
    try require(decoded == original, "配方编解码后不一致")
}

// MARK: - 规则匹配

func checkRuleEngineMatchesText() throws {
    var condition = RuleCondition(field: .fileName)
    condition.text = "img_0001"
    try require(condition.isConfigured, "文本条件应视为已配置")

    try require(RuleEngine.matches(asset: makeAsset(fileName: "IMG_0001.jpg"), condition: condition),
                "文件名应命中")
    try require(!RuleEngine.matches(asset: makeAsset(fileName: "DSC_0002.jpg"), condition: condition),
                "不相干文件名不应命中")
}

func checkRuleEngineMatchesNumericRange() throws {
    var condition = RuleCondition(field: .width)
    condition.minValue = 4000

    try require(RuleEngine.matches(asset: makeAsset(width: 4032), condition: condition), "宽度应命中")
    try require(!RuleEngine.matches(asset: makeAsset(width: 1920), condition: condition), "宽度不应命中")
}

func checkRuleEngineAnyAndAll() throws {
    var name = RuleCondition(field: .fileName)
    name.text = "beach"
    var camera = RuleCondition(field: .camera)
    camera.text = "Canon"

    let photo = makeAsset(fileName: "beach-01.jpg")
    try require(RuleEngine.matches(asset: photo, conditions: [name, camera], matchAll: false),
                "任一条件命中时应匹配")
    try require(!RuleEngine.matches(asset: photo, conditions: [name, camera], matchAll: true),
                "全部条件才匹配时不应命中")
}

// MARK: - 截图号码提取

func checkScreenshotCodes() throws {
    let text = """
    【丰巢智能柜】
    取件码：8-2-3021
    快递单号 SF1234567890123
    联系电话 13800138000
    """
    let codes = ScreenshotAnalyzer.extractCodes(from: text)

    try require(codes.contains { $0.kind == .pickup && $0.value == "8-2-3021" },
                "应识别取件码，实际：\(codes)")
    try require(codes.contains { $0.kind == .tracking && $0.value.contains("SF1234567890123") },
                "应识别顺丰单号，实际：\(codes)")
    try require(codes.contains { $0.kind == .phone && $0.value == "13800138000" },
                "应识别手机号，实际：\(codes)")

    let mixed = ScreenshotAnalyzer.extractCodes(from: "验证码 482913 取件码 1-2-3")
    try require(mixed.contains { $0.kind == .verification && $0.value == "482913" }, "应识别验证码")
    try require(mixed.contains { $0.kind == .pickup }, "应识别取件码")
}

// MARK: - 连拍快照签名

/// 人脸数只影响性能、不影响评分，不能进入签名，否则后台分析进度会让快照反复失效。
func checkBurstSignatureIgnoresFaceCount() throws {
    let a = makeAsset(id: 1, faceCount: nil)
    let b = makeAsset(id: 1, faceCount: 3)
    try require(BurstDetector.signature(for: [a]) == BurstDetector.signature(for: [b]),
                "人脸数不应影响快照签名")
}

func checkBurstSignatureChangesWithScoreInputs() throws {
    let base = makeAsset(id: 1, takenAt: Date(timeIntervalSince1970: 1_700_000_000), thumbKey: "t1")
    let otherTime = makeAsset(id: 1, takenAt: Date(timeIntervalSince1970: 1_700_000_100), thumbKey: "t1")
    let otherThumb = makeAsset(id: 1, takenAt: Date(timeIntervalSince1970: 1_700_000_000), thumbKey: "t2")

    try require(BurstDetector.signature(for: [base]) != BurstDetector.signature(for: [otherTime]),
                "拍摄时间变化应改变签名")
    try require(BurstDetector.signature(for: [base]) != BurstDetector.signature(for: [otherThumb]),
                "缩略图键变化应改变签名")
}

// MARK: - 智能相册

func checkSmartAlbumSearch() throws {
    let beach = makeAsset(id: 1, fileName: "beach.jpg", width: 4032)
    let city = makeAsset(id: 2, fileName: "city.jpg", width: 1920)
    let query = SmartAlbumQuery(search: "beach")

    let ids = SmartAlbumEvaluator.matchedIDs(for: query,
                                             in: [beach, city],
                                             tagAssignments: [:],
                                             personAssetIDs: [:])
    try require(ids == [beach.id], "智能相册搜索结果不对：\(ids)")
}

// MARK: - 截图分类

func checkScreenshotChatClassification() throws {
    let categories = ScreenshotAnalyzer.classify("群聊 聊天记录 对方正在输入 撤回了一条消息")
    try require(categories.contains(.chat), "聊天截图应归到聊天记录，实际：\(categories)")
}

/// 二维码是图像识别出来的，不依赖文字；命中后要同时进「二维码」分类和可复制信息。
func checkScreenshotQRCodeInjection() throws {
    let shot = makeAsset(fileName: "截屏2026-01-01.png", camera: nil, ocrText: nil)
    let info = try require(ScreenshotAnalyzer.info(for: shot, barcodes: ["https://example.com/pay?x=1"]),
                           "截图应被识别")
    try require(info.categories.contains(.qr), "有二维码内容时应归到二维码，实际：\(info.categories)")
    try require(info.codes.contains { $0.kind == .qr && $0.value == "https://example.com/pay?x=1" },
                "二维码内容应进入可复制信息，实际：\(info.codes)")
}

/// 普通照片即使读到码，也不该被当成截图塞进特别照片。
func checkBarcodeDoesNotPromotePhoto() throws {
    let photo = makeAsset(fileName: "IMG_1234.jpg", camera: "Canon")
    try require(ScreenshotAnalyzer.info(for: photo, barcodes: ["hello"]) == nil,
                "普通照片不应因二维码被当成截图")
}

// MARK: - 索引清理

func makeRecord(path: String, rootID: Int64, thumbKey: String) -> AssetRecord {
    AssetRecord(path: path,
                rootID: rootID,
                fileSize: 1_024,
                mtime: Date(timeIntervalSince1970: 1_700_000_000),
                width: 4000,
                height: 3000,
                takenAt: nil,
                camera: nil,
                lens: nil,
                iso: nil,
                gpsLat: nil,
                gpsLon: nil,
                thumbKey: thumbKey)
}

func seedFaceAndFeature(_ db: PhotoDatabase, assetID: Int64) {
    db.saveAIResults([
        AIResult(assetID: assetID,
                 kind: .faces,
                 payload: "",
                 faces: [FacePrint(box: CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2),
                                   quality: 0.9,
                                   vector: [0.1, 0.2],
                                   faceKey: "face-\(assetID)",
                                   descriptor: .face)]),
        AIResult(assetID: assetID,
                 kind: .featurePrint,
                 payload: "",
                 featureVector: [0.1, 0.2, 0.3]),
    ])
}

func withDatabase(_ body: (PhotoDatabase) throws -> Void) throws {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("photonest-checks-\(UUID().uuidString).sqlite")
    defer { try? FileManager.default.removeItem(at: url) }
    let db = try PhotoDatabase(url: url)
    try body(db)
}

/// 删根目录时必须把人脸/特征行一起清掉，否则人物面板会读到已删照片的脏数据。
func checkRemoveRootCleanup() throws {
    try withDatabase { db in
        let root = try require(db.addRoot(path: "/tmp/photonest-\(UUID().uuidString)"), "addRoot 失败")
        db.upsert([makeRecord(path: "\(root.path)/a.jpg", rootID: root.id, thumbKey: "key-a")])

        let assetID = try require(db.assets().first?.id, "写入照片失败")
        seedFaceAndFeature(db, assetID: assetID)
        try require(db.faces().count == 1, "人脸行没写进去")
        try require(db.featureCount() == 1, "特征行没写进去")

        db.removeRoot(id: root.id)

        try require(db.assets().isEmpty, "删除根目录后仍有照片")
        try require(db.faces().isEmpty, "删除根目录后仍残留人脸行")
        try require(db.featureCount() == 0, "删除根目录后仍残留特征行")
    }
}

func checkDeleteAssetsCleanup() throws {
    try withDatabase { db in
        let root = try require(db.addRoot(path: "/tmp/photonest-\(UUID().uuidString)"), "addRoot 失败")
        db.upsert([
            makeRecord(path: "\(root.path)/a.jpg", rootID: root.id, thumbKey: "key-a"),
            makeRecord(path: "\(root.path)/b.jpg", rootID: root.id, thumbKey: "key-b"),
        ])

        let assets = db.assets()
        try require(assets.count == 2, "应写入两张照片")
        let first = try require(assets.first, "缺少照片")
        seedFaceAndFeature(db, assetID: first.id)

        db.deleteAssets(ids: [first.id])

        try require(db.assets().count == 1, "删除后应剩一张照片")
        try require(db.faces().isEmpty, "删除照片后仍残留人脸行")
        try require(db.featureCount() == 0, "删除照片后仍残留特征行")
    }
}

// MARK: - 回归：本轮修复

func checkScreenshotMoneyAndChineseTracking() throws {
    let codes = ScreenshotAnalyzer.extractCodes(
        from: "实付 ¥1,299.00 运费 1,299元 顺丰速运SF1234567890123 满100000000元")
    try require(codes.contains { $0.kind == .amount && $0.value == "¥1,299.00" },
                "千分位带小数金额应完整提取，实际：\(codes.filter { $0.kind == .amount })")
    try require(codes.contains { $0.kind == .amount && $0.value == "¥1,299" },
                "千分位元金额应完整提取，实际：\(codes.filter { $0.kind == .amount })")
    try require(!codes.contains { $0.kind == .amount && $0.value.contains("0000000") },
                "长数字串尾部不应被截成金额")
    try require(codes.contains { $0.kind == .tracking && $0.value == "SF1234567890123" },
                "中文紧贴单号也应识别，实际：\(codes.filter { $0.kind == .tracking })")
}

func checkSearchTimeWords() throws {
    let calendar = Calendar.current
    let now = Date()
    let thisWeek = calendar.dateInterval(of: .weekOfYear, for: now)?.start ?? now
    let lastWeekDate = calendar.date(byAdding: .day, value: -1, to: thisWeek) ?? now.addingTimeInterval(-86400)
    let thisMonth = calendar.dateInterval(of: .month, for: now)?.start ?? now
    let lastMonthDate = calendar.date(byAdding: .day, value: -1, to: thisMonth) ?? now.addingTimeInterval(-86400 * 30)
    let recent = makeAsset(id: 1, fileName: "recent.jpg", takenAt: now)
    let oldWeek = makeAsset(id: 2, fileName: "old.jpg", takenAt: lastWeekDate)
    let oldMonth = makeAsset(id: 3, fileName: "older.jpg", takenAt: lastMonthDate)

    let weekHits = LibrarySearch.search(query: "上星期拍的照片",
                                        assets: [recent, oldWeek, oldMonth],
                                        peopleByAsset: [:])
    try require(weekHits.contains { $0.assetID == oldWeek.id }, "「上星期」应命中上周照片，实际：\(weekHits.map(\.assetID))")
    try require(!weekHits.contains { $0.assetID == recent.id }, "「上星期」不应命中今天照片")

    let monthHits = LibrarySearch.search(query: "上月拍的照片",
                                         assets: [recent, oldWeek, oldMonth],
                                         peopleByAsset: [:])
    try require(monthHits.contains { $0.assetID == oldMonth.id }, "「上月」应命中上月照片，实际：\(monthHits.map(\.assetID))")
}

func checkQuarantineHiddenFromCleanupAndAI() throws {
    try withDatabase { db in
        let root = try require(db.addRoot(path: "/tmp/photonest-\(UUID().uuidString)"), "addRoot 失败")
        db.upsert([makeRecord(path: "\(root.path)/q.jpg", rootID: root.id, thumbKey: "key-q")])
        let asset = try require(db.assets().first, "写入照片失败")
        db.markQuarantined([QuarantineEntry(assetID: asset.id, batch: "b1",
                                            originalPath: asset.path,
                                            quarantinePath: "/tmp/q.jpg",
                                            fileSize: asset.fileSize, movedAt: Date())])
        try require(db.assetPaths(forRoot: root.id).isEmpty,
                    "隔离照片不应出现在扫描清理清单里")
        try require(db.pendingAICounts().values.allSatisfy { $0 == 0 },
                    "隔离照片不应计入 AI 待处理数量")
        try require(db.pendingAICount(kind: .ocr) == 0, "隔离照片不应计入 OCR 待处理数量")
        db.clearQuarantine(assetIDs: [asset.id])
        try require(db.assetPaths(forRoot: root.id).count == 1, "还原隔离记录后应重新可见")
    }
}

func checkRuleRatingIdempotentAndManualProtected() throws {
    try withDatabase { db in
        let root = try require(db.addRoot(path: "/tmp/photonest-\(UUID().uuidString)"), "addRoot 失败")
        db.upsert([makeRecord(path: "\(root.path)/r.jpg", rootID: root.id, thumbKey: "key-r")])
        let id = try require(db.assets().first?.id, "写入照片失败")

        var rule = PhotoRule(name: "测试规则")
        rule.rating = 4
        rule.tagNames = ["规则标签"]
        try require(db.applyRule(rule, assetIDs: [id]), "应用规则失败")
        try require(db.assets().first?.rating == 4, "规则评分未写入")

        // 重跑不再命中：规则写过的评分回滚为 0。
        try require(db.applyRule(rule, assetIDs: []), "再次应用规则失败")
        try require(db.assets().first?.rating == 0, "规则不再命中时应回滚旧评分")

        // 重新命中后改手动评分，再删规则：手动评分必须保留。
        try require(db.applyRule(rule, assetIDs: [id]), "重新应用规则失败")
        try require(db.setRating(5, assetIDs: [id]), "手动评分写入失败")
        try require(db.deleteRule(id: rule.id), "删除规则失败")
        try require(db.assets().first?.rating == 5, "删除规则不应覆盖手动评分")
    }
}

func checkDeleteTagCleansSmartAlbum() throws {
    try withDatabase { db in
        let tag = try require(db.createTag(named: "旅行"), "创建标签失败")
        let query = SmartAlbumQuery(tagIDs: [tag.id])
        let album = try require(db.saveSmartAlbum(id: nil, name: "有旅行的", query: query), "保存智能相册失败")
        try require(db.deleteTag(id: tag.id), "删除标签失败")
        let saved = try require(db.smartAlbums().first { $0.id == album.id }, "智能相册丢失")
        try require(saved.query.tagIDs.isEmpty, "删除标签后智能相册仍残留幽灵标签引用")
    }
}

func checkThumbnailKeyKeepsSubsecond() throws {
    let a = ImageInspector.thumbnailKey(identity: "/tmp/a.jpg", fileSize: 100,
                                        mtime: Date(timeIntervalSince1970: 1_700_000_000.1))
    let b = ImageInspector.thumbnailKey(identity: "/tmp/a.jpg", fileSize: 100,
                                        mtime: Date(timeIntervalSince1970: 1_700_000_000.6))
    try require(a != b, "同一秒内不同修改时间应生成不同缩略图键")
}

func checkCaptionEndpointMustBeLocal() throws {
    try require(CaptionSettings.isLocalEndpoint(URL(string: "http://127.0.0.1:11434")!),
                "本机回环地址应允许")
    try require(CaptionSettings.isLocalEndpoint(URL(string: "http://localhost:11434")!),
                "localhost 应允许")
    try require(!CaptionSettings.isLocalEndpoint(URL(string: "https://api.example.com")!),
                "远端地址绝不能用于画面描述")
}

func checkSharedRuleTagOwnership() throws {
    try withDatabase { db in
        let root = try require(db.addRoot(path: "/tmp/photonest-\(UUID().uuidString)"), "addRoot 失败")
        db.upsert([makeRecord(path: "\(root.path)/shared.jpg", rootID: root.id, thumbKey: "key-shared")])
        let assetID = try require(db.assets().first?.id, "写入照片失败")
        let tag = try require(db.createTag(named: "共享标签"), "创建标签失败")

        var ruleA = PhotoRule(name: "规则 A")
        ruleA.tagNames = ["共享标签"]
        var ruleB = PhotoRule(name: "规则 B")
        ruleB.tagNames = ["共享标签"]
        try require(db.applyRule(ruleA, assetIDs: [assetID]), "应用规则 A 失败")
        try require(db.applyRule(ruleB, assetIDs: [assetID]), "应用规则 B 失败")

        try require(db.deleteRule(id: ruleA.id), "删除规则 A 失败")
        try require(db.tagAssignments()[assetID]?.contains(tag.id) == true,
                    "删掉规则 A 后，规则 B 仍归属的共享标签不应消失")

        try require(db.deleteRule(id: ruleB.id), "删除规则 B 失败")
        try require(db.tagAssignments()[assetID]?.contains(tag.id) != true,
                    "所有规则都删除后共享标签应移除")
    }
}

// MARK: - 按地点分类与搜索

func checkPlaceNamingCompose() throws {
    let hangzhou = PlaceNaming.compose(country: "中国", administrativeArea: "浙江省",
                                       subAdministrativeArea: nil, locality: "杭州市")
    try require(hangzhou == "中国 · 浙江省 · 杭州市", "省市国家应拼成层级地名，实际：\(hangzhou ?? "nil")")

    let beijing = PlaceNaming.compose(country: "中国", administrativeArea: "北京市",
                                      subAdministrativeArea: nil, locality: "北京市")
    try require(beijing == "中国 · 北京市", "重复的省/市名应去重，实际：\(beijing ?? "nil")")

    let county = PlaceNaming.compose(country: "中国", administrativeArea: "四川省",
                                     subAdministrativeArea: "甘孜藏族自治州", locality: nil)
    try require(county == "中国 · 四川省 · 甘孜藏族自治州", "没有城市时应退回下级行政区，实际：\(county ?? "nil")")

    let empty = PlaceNaming.compose(country: " ", administrativeArea: nil,
                                    subAdministrativeArea: "", locality: nil)
    try require(empty == nil, "没有有效字段时应返回 nil")
}

func checkSearchMatchesPlaceName() throws {
    let hangzhou = makeAsset(id: 1, fileName: "a.jpg")
    let other = makeAsset(id: 2, fileName: "b.jpg")
    let places: [Int64: String] = [1: "中国 · 浙江省 · 杭州市"]

    let cityHits = LibrarySearch.search(query: "杭州", assets: [hangzhou, other],
                                        peopleByAsset: [:], placesByAsset: places)
    try require(cityHits.count == 1 && cityHits[0].assetID == hangzhou.id,
                "按城市名应命中对应照片，实际：\(cityHits.map(\.assetID))")
    try require(cityHits[0].place == "中国 · 浙江省 · 杭州市", "候选应带上地点供回答引用")

    let provinceHits = LibrarySearch.search(query: "浙江的照片", assets: [hangzhou, other],
                                            peopleByAsset: [:], placesByAsset: places)
    try require(provinceHits.contains { $0.assetID == hangzhou.id }, "按省名应命中对应照片")

    let misses = LibrarySearch.search(query: "上海", assets: [hangzhou, other],
                                      peopleByAsset: [:], placesByAsset: places)
    try require(misses.isEmpty, "不相关地名不应命中")
}

// MARK: - 全库去重

/// 有起伏的 16×16 灰度缩略图：标准差远高于「纯色不参与近似合并」的下限。
func makeGray(seed: Int = 0) -> [UInt8] {
    (0..<256).map { index in
        UInt8((index * 7 + seed * 13) % 200 + 20)
    }
}

func makeFingerprint(_ asset: PhotoAsset, sha: String? = nil, dhash: UInt64 = 0,
                     gray: [UInt8]? = nil) -> AssetFingerprint {
    AssetFingerprint(assetID: asset.id, signature: asset.thumbKey,
                     sha256: sha, dhash: dhash, gray: gray ?? makeGray())
}

/// 测试用阈值：保持旧标定值，单独验证阈值变化时再传别的值。
func duplicateThresholds(hamming: Int = 6, gray: Double = 24,
                         scene: Float = 0.45) -> CleanupThresholds {
    CleanupThresholds(burstFeatureDistance: 0.45,
                      duplicateHamming: hamming,
                      duplicateGrayLimit: gray,
                      duplicateFeatureDistance: scene,
                      similarSearchDistance: 0.45)
}

func checkDuplicateExactGrouping() throws {
    let a = makeAsset(id: 1, fileName: "a.jpg")
    let b = makeAsset(id: 2, fileName: "b.jpg")
    let fingerprints: [Int64: AssetFingerprint] = [
        1: makeFingerprint(a, sha: "deadbeef", dhash: 0b1010),
        2: makeFingerprint(b, sha: "deadbeef", dhash: 0b0101),
    ]
    let groups = DuplicateDetector.group(assets: [a, b], thresholds: duplicateThresholds(), fingerprints: fingerprints)
    try require(groups.count == 1, "相同 SHA-256 应合成一组，实际 \(groups.count) 组")
    let group = try require(groups.first, "缺少重复组")
    try require(group.match == .exact, "应判为完全重复，实际 \(group.match)")
    try require(group.items.count == 2, "组内应有 2 张")
    try require(group.others.count == 1, "应建议保留 1 张")
    try require(group.best.reason == "建议保留", "保留建议的理由不对：\(group.best.reason)")
}

func checkDuplicateSimilarThresholdAndGrayGuard() throws {
    let a = makeAsset(id: 1, fileName: "a.jpg")
    let b = makeAsset(id: 2, fileName: "b.jpg")
    // 两个哈希相差低 5 位。
    let near: [Int64: AssetFingerprint] = [
        1: makeFingerprint(a, dhash: 0),
        2: makeFingerprint(b, dhash: 0b11111),
    ]
    try require(DuplicateDetector.group(assets: [a, b], thresholds: duplicateThresholds(hamming: 4), fingerprints: near).isEmpty,
                "阈值 4 时差异 5 位不应成组")
    let groups = DuplicateDetector.group(assets: [a, b], thresholds: duplicateThresholds(), fingerprints: near)
    try require(groups.count == 1, "阈值 6 时差异 5 位应成组，实际 \(groups.count) 组")
    try require(groups.first?.match == .similar, "应判为画面近乎相同")

    // dHash 命中但灰度分布差太多：挡住版式相似、内容不同的误判。
    let farGray = makeGray().map { UInt8((Int($0) + 128) % 256) }
    let guarded: [Int64: AssetFingerprint] = [
        1: makeFingerprint(a, dhash: 42),
        2: makeFingerprint(b, dhash: 42, gray: farGray),
    ]
    try require(DuplicateDetector.group(assets: [a, b], thresholds: duplicateThresholds(), fingerprints: guarded).isEmpty,
                "灰度复核不通过时不应成组")
    try require(DuplicateDetector.grayDistance(makeGray(), farGray) > duplicateThresholds().duplicateGrayLimit,
                "测试用灰度图差异应超过上限")

    // 灰度复核容差可调：平均差 15 的轻微差异，在标准容差 16 下放行，收紧到 12 时被挡住。
    let mildGray = makeGray().map { UInt8(clamping: Int($0) + 15) }
    try require(abs(DuplicateDetector.grayDistance(makeGray(), mildGray) - 15) < 0.001,
                "测试用轻微灰度差异应为 15")
    let mildPrints: [Int64: AssetFingerprint] = [
        1: makeFingerprint(a, dhash: 42),
        2: makeFingerprint(b, dhash: 42, gray: mildGray),
    ]
    try require(DuplicateDetector.group(assets: [a, b],
                                        thresholds: duplicateThresholds(gray: 16),
                                        fingerprints: mildPrints).count == 1,
                "灰度容差 16 时应放行平均差 15 的近似图")
    try require(DuplicateDetector.group(assets: [a, b],
                                        thresholds: duplicateThresholds(gray: 12),
                                        fingerprints: mildPrints).isEmpty,
                "灰度容差收紧到 12 时应挡住平均差 15 的图")

    // 纯色画面 dHash 全一样，不能互相合并。
    let plain = [UInt8](repeating: 128, count: 256)
    let plainPrints: [Int64: AssetFingerprint] = [
        1: makeFingerprint(a, dhash: 0, gray: plain),
        2: makeFingerprint(b, dhash: 0, gray: plain),
    ]
    try require(DuplicateDetector.group(assets: [a, b], thresholds: duplicateThresholds(), fingerprints: plainPrints).isEmpty,
                "纯色画面不应参与画面近似合并")
}

func checkDuplicateScreenshotGuard() throws {
    let shotA = makeAsset(id: 1, fileName: "截屏2026-01-01.png", camera: nil, width: 1170, height: 2532)
    let shotB = makeAsset(id: 2, fileName: "截屏2026-01-02.png", camera: nil, width: 1170, height: 2532)
    let visualOnly: [Int64: AssetFingerprint] = [
        1: makeFingerprint(shotA, dhash: 7),
        2: makeFingerprint(shotB, dhash: 7),
    ]
    try require(DuplicateDetector.group(assets: [shotA, shotB], thresholds: duplicateThresholds(), fingerprints: visualOnly).isEmpty,
                "截图版式相近不应按画面近似合并")
    let exact: [Int64: AssetFingerprint] = [
        1: makeFingerprint(shotA, sha: "same", dhash: 7),
        2: makeFingerprint(shotB, sha: "same", dhash: 8),
    ]
    try require(DuplicateDetector.group(assets: [shotA, shotB], thresholds: duplicateThresholds(), fingerprints: exact).count == 1,
                "内容完全相同的截图仍应成组")
}

func checkDuplicateBestSelection() throws {
    // 同一画面：高分辨率原图优先于低分辨率副本。
    let original = makeAsset(id: 1, fileName: "original.jpg", width: 4000, height: 3000)
    let reduced = makeAsset(id: 2, fileName: "reduced.jpg", width: 1200, height: 900)
    let prints: [Int64: AssetFingerprint] = [
        1: makeFingerprint(original, dhash: 9),
        2: makeFingerprint(reduced, dhash: 9),
    ]
    let groups = DuplicateDetector.group(assets: [original, reduced], thresholds: duplicateThresholds(), fingerprints: prints)
    try require(groups.count == 1 && groups[0].best.id == original.id,
                "应建议保留高分辨率原图")

    // 同分辨率同质量：优先保留照片图库那份，默认勾选隔离本地副本可还原，更安全。
    let local = makeAsset(id: 1, fileName: "local.jpg", source: .file)
    let library = makeAsset(id: 2, fileName: "library.jpg", source: .photos)
    let samePrints: [Int64: AssetFingerprint] = [
        1: makeFingerprint(local, dhash: 9),
        2: makeFingerprint(library, dhash: 9),
    ]
    let sameGroups = DuplicateDetector.group(assets: [local, library], thresholds: duplicateThresholds(), fingerprints: samePrints)
    try require(sameGroups.first?.best.id == library.id,
                "同分辨率和质量时应优先保留照片图库来源")
    try require(sameGroups.first?.others.first?.asset.id == local.id,
                "默认应勾选本地副本")
    try require(sameGroups.first?.reclaimableBytes == local.fileSize,
                "可回收体积应为本地副本大小")
}

func checkDuplicateSceneLayer() throws {
    let base = Date(timeIntervalSince1970: 1_700_000_000)
    let a = makeAsset(id: 1, fileName: "a.jpg", takenAt: base)
    let b = makeAsset(id: 2, fileName: "b.jpg", takenAt: base.addingTimeInterval(600))
    let far = makeAsset(id: 3, fileName: "c.jpg", takenAt: base.addingTimeInterval(4 * 3600))
    let vectors: [Int64: [Float]] = [
        1: [1, 0, 0],
        2: [0.99, 0.01, 0],
        3: [0.99, 0.01, 0],
    ]
    let nearGroups = DuplicateDetector.group(assets: [a, b], thresholds: duplicateThresholds(),
                                             fingerprints: [:], featureVectors: vectors)
    try require(nearGroups.count == 1, "同一时段特征相近应成组，实际 \(nearGroups.count) 组")
    try require(nearGroups.first?.match == .scene, "应判为画面相近")

    let farGroups = DuplicateDetector.group(assets: [a, far], thresholds: duplicateThresholds(),
                                            fingerprints: [:], featureVectors: vectors)
    try require(farGroups.isEmpty, "相隔超过时间窗口不应做特征近似合并")

    let different = makeAsset(id: 4, fileName: "d.jpg", takenAt: base.addingTimeInterval(120))
    let otherVectors: [Int64: [Float]] = [1: [1, 0, 0], 4: [0, 1, 0]]
    try require(DuplicateDetector.group(assets: [a, different], thresholds: duplicateThresholds(),
                                        fingerprints: [:], featureVectors: otherVectors).isEmpty,
                "特征距离超过阈值不应成组")
}

func checkDuplicateSnapshotRestore() throws {
    let a = makeAsset(id: 1, fileName: "a.jpg", width: 4000, height: 3000)
    let b = makeAsset(id: 2, fileName: "b.jpg", width: 4000, height: 3000)
    let c = makeAsset(id: 3, fileName: "c.jpg", width: 1000, height: 800)
    let assets = [a, b, c]
    let fingerprints: [Int64: AssetFingerprint] = [
        1: makeFingerprint(a, sha: "same"),
        2: makeFingerprint(b, sha: "same"),
        3: makeFingerprint(c, sha: "same"),
    ]
    let groups = DuplicateDetector.group(assets: assets, thresholds: duplicateThresholds(), fingerprints: fingerprints)
    try require(groups.count == 1 && groups[0].items.count == 3, "三张应合成一组")
    try require(groups[0].best.id == a.id, "同分辨率同来源时按 id 稳定排序")

    let snapshot = DuplicateDetector.snapshot(from: groups, assets: assets, thresholds: duplicateThresholds())
    let restored = try require(DuplicateDetector.restore(from: snapshot, assets: assets, thresholds: duplicateThresholds()),
                               "签名一致时应能还原")
    try require(!restored.needsRefresh && restored.groups.count == 1, "还原分组数不对")
    try require(restored.groups[0].items.count == 3, "还原后组内张数不对")

    try require(DuplicateDetector.restore(from: snapshot, assets: assets, thresholds: duplicateThresholds(hamming: 4)) == nil,
                "阈值变化后快照不应复用")
    try require(DuplicateDetector.signature(for: assets, thresholds: duplicateThresholds())
                != DuplicateDetector.signature(for: assets, thresholds: duplicateThresholds(hamming: 4)),
                "签名应随阈值变化")

    // 隔离一张后只剩两张，仍是一组。
    let pruned = try require(DuplicateDetector.restore(from: snapshot, assets: [b, c], thresholds: duplicateThresholds()),
                             "删掉一张后应能修剪复用")
    try require(!pruned.needsRefresh, "单纯删照片不应要求重算")
    try require(pruned.groups.count == 1 && pruned.groups[0].items.count == 2, "修剪后组内应剩 2 张")

    // 全部处理完（只剩一张）应还原成空组，而不是要求全库重算。
    let emptied = try require(DuplicateDetector.restore(from: snapshot, assets: [c], thresholds: duplicateThresholds()),
                              "只剩一张时应能修剪成空结果")
    try require(emptied.groups.isEmpty && !emptied.needsRefresh, "不足两张的组应直接丢弃")

    // 新增了照片则必须重算。
    let added = makeAsset(id: 4, fileName: "d.jpg")
    try require(DuplicateDetector.restore(from: snapshot, assets: assets + [added], thresholds: duplicateThresholds()) == nil,
                "新增照片后快照不应复用")
}

func checkDuplicateStorageRoundTrip() throws {
    try withDatabase { db in
        let root = try require(db.addRoot(path: "/tmp/photonest-\(UUID().uuidString)"), "addRoot 失败")
        db.upsert([
            makeRecord(path: "\(root.path)/dup-a.jpg", rootID: root.id, thumbKey: "key-a"),
            makeRecord(path: "\(root.path)/dup-b.jpg", rootID: root.id, thumbKey: "key-b"),
        ])
        let assets = db.assets().sorted { $0.id < $1.id }
        try require(assets.count == 2, "应写入两张照片")
        let first = assets[0]
        let second = assets[1]

        // 用最高位为 1 的哈希验证 UInt64 按位模式存取不丢符号。
        let hash: UInt64 = 0xFEDC_BA98_7654_3210
        db.saveDuplicateFingerprints([
            AssetFingerprint(assetID: first.id, signature: first.thumbKey,
                             sha256: "abc123", dhash: hash, gray: makeGray()),
            AssetFingerprint(assetID: second.id, signature: second.thumbKey,
                             sha256: "abc123", dhash: hash, gray: makeGray()),
        ])
        let loaded = db.duplicateFingerprints()
        try require(loaded[first.id]?.dhash == hash, "dHash 存取往返不一致")
        try require(loaded[first.id]?.sha256 == "abc123", "SHA-256 没写进去")
        try require(loaded[first.id]?.gray == makeGray(), "灰度缩略图往返不一致")

        let groups = DuplicateDetector.group(assets: assets, thresholds: duplicateThresholds(), fingerprints: loaded)
        let snapshot = DuplicateDetector.snapshot(from: groups, assets: assets, thresholds: duplicateThresholds())
        try require(db.saveDuplicateSnapshot(snapshot), "保存重复照片快照失败")
        let readBack = try require(db.duplicateSnapshot(), "读不出重复照片快照")
        try require(readBack.signature == snapshot.signature, "快照签名不一致")
        try require(readBack.thresholds?.matches(duplicateThresholds()) == true,
                    "快照阈值不一致")
        try require(readBack.groups.count == 1 && readBack.groups[0].match == .exact,
                    "快照分组内容不对")

        seedFaceAndFeature(db, assetID: second.id)
        let vectors = db.allFeatureVectors()
        try require(vectors[second.id]?.count == 3, "整图特征没有读出来")

        db.deleteAssets(ids: [first.id])
        let afterDelete = db.duplicateFingerprints()
        try require(afterDelete[first.id] == nil, "删除照片后仍残留去重指纹")
        try require(afterDelete[second.id] != nil, "其他照片的指纹不应受影响")
    }
}

func checkDuplicateDHashComputation() throws {
    // 9×8 灰度图：每行前 4 个像素白、后 5 个黑。第 3 个相邻比较（白 > 黑）应置位。
    let space = CGColorSpaceCreateDeviceGray()
    var pixels: [UInt8] = []
    for _ in 0..<8 {
        pixels += [255, 255, 255, 255, 0, 0, 0, 0, 0]
    }
    let provider = try require(CGDataProvider(data: Data(pixels) as CFData), "创建像素数据失败")
    let image = try require(CGImage(width: 9, height: 8, bitsPerComponent: 8, bitsPerPixel: 8,
                                    bytesPerRow: 9, space: space,
                                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                                    provider: provider, decode: nil, shouldInterpolate: false,
                                    intent: .defaultIntent),
                              "生成测试图片失败")

    let hash = try require(DuplicateDetector.dHash(in: image), "dHash 计算失败")
    var expected: UInt64 = 0
    for row in 0..<8 {
        expected |= UInt64(1) << UInt64(row * 8 + 3)
    }
    try require(hash == expected, "dHash 结果不对：\(String(hash, radix: 16))")

    let gray = try require(DuplicateDetector.graySignature(in: image), "灰度缩略图计算失败")
    try require(gray.count == 256, "灰度缩略图应为 16×16")
    try require(DuplicateDetector.isInformative(gray), "黑白分明的图应视为有信息量")
    try require(DuplicateDetector.hammingDistance(hash, hash) == 0, "自身汉明距离应为 0")
    try require(DuplicateDetector.hammingDistance(hash, ~hash) == 64, "按位取反应 64 位全不同")
}

func checkCleanupThresholdsClampAndPresets() throws {
    try require(CleanupThresholds.standard.duplicateHamming == 3,
                "推荐默认 dHash 阈值应为更保守的 3")
    try require(CleanupThresholds.standard.burstFeatureDistance == 0.30,
                "推荐默认连拍距离应为 0.30")
    try require(CleanupThresholds.standard.duplicateFeatureDistance == 0.12,
                "推荐默认重复相似特征距离应为 0.12，避免把同场景不同照片并组")
    try require(CleanupThresholds().matches(.standard), "默认初始化应与 standard 一致")
    try require(CleanupThresholds.relaxed.duplicateHamming == 6
                && CleanupThresholds.relaxed.duplicateGrayLimit == 24
                && CleanupThresholds.relaxed.burstFeatureDistance == 0.45
                && CleanupThresholds.relaxed.duplicateFeatureDistance == 0.25,
                "宽松预设数值不对")

    let clamped = CleanupThresholds(burstFeatureDistance: 0.99,
                                    duplicateHamming: 99,
                                    duplicateGrayLimit: 0,
                                    duplicateFeatureDistance: 0.01,
                                    similarSearchDistance: 1).clamped()
    try require(clamped.burstFeatureDistance == 0.60, "连拍距离应钳到上限 0.60")
    try require(clamped.duplicateHamming == 12, "汉明阈值应钳到上限 12")
    try require(clamped.duplicateGrayLimit == 2, "灰度容差应钳到下限 2")
    try require(clamped.duplicateFeatureDistance == 0.02, "特征距离应钳到下限 0.02")
    try require(clamped.similarSearchDistance == 0.60, "相似搜索距离应钳到上限 0.60")
    try require(CleanupThresholds.standard.matches(CleanupThresholds.standard), "同一阈值应匹配")
    try require(!CleanupThresholds.standard.matches(.relaxed), "严格与宽松不应匹配")
}

func checkFeatureDistanceIsEuclidean() throws {
    try require(abs(DuplicateDetector.sceneDistance([1, 0, 0], [0, 0, 0]) - 1) < 0.0001,
                "三维特征 (1,0,0) 到原点的 L2 距离应为 1（RMS 会算成 0.577）")
    try require(abs(DuplicateDetector.sceneDistance([1, 0, 0], [0, 1, 0]) - Float(2.0.squareRoot())) < 0.0001,
                "两单位向量的 L2 距离应为 √2")

    try withDatabase { db in
        let root = try require(db.addRoot(path: "/tmp/photonest-\(UUID().uuidString)"), "addRoot 失败")
        db.upsert([makeRecord(path: "\(root.path)/f.jpg", rootID: root.id, thumbKey: "key-f")])
        let id = try require(db.assets().first?.id, "写入照片失败")
        db.saveAIResults([AIResult(assetID: id, kind: .featurePrint,
                                   payload: "3", featureVector: [1, 0, 0])])
        let hits = db.nearestFeatures(to: [0, 0, 0], limit: 5, excluding: nil)
        let hit = try require(hits.first, "应返回近邻")
        try require(abs(hit.distance - 1) < 0.0001,
                    "近邻检索距离应为欧氏距离 L2，实际 \(hit.distance)")
    }
}

func checkBurstSignatureTracksThreshold() throws {
    let a = makeAsset(id: 1)
    try require(BurstDetector.signature(for: [a], featureThreshold: 0.40)
                != BurstDetector.signature(for: [a], featureThreshold: 0.45),
                "连拍特征阈值变化应改变快照签名")
}

/// 删来源与清除编辑配方时，引用的主体蒙版缓存文件必须一起删掉，否则 Masks 目录只增不减。
func checkPhotoLibraryClearsEditMasks() throws {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("photonest-checks-\(UUID().uuidString).sqlite")
    defer { try? FileManager.default.removeItem(at: url) }
    let db = try PhotoDatabase(url: url)
    let library = PhotoLibrary(db: db)
    let fileManager = FileManager.default

    let root = try require(db.addRoot(path: "/tmp/photonest-\(UUID().uuidString)"), "addRoot 失败")
    db.upsert([makeRecord(path: "\(root.path)/m.jpg", rootID: root.id, thumbKey: "key-m")])
    let id = try require(db.assets().first?.id, "写入照片失败")

    let key = "check-mask-\(UUID().uuidString)"
    let maskURL = Storage.maskURL(for: key)
    try Data([1, 2, 3]).write(to: maskURL)
    defer { try? fileManager.removeItem(at: maskURL) }

    var recipe = EditRecipe(kind: .beautify)
    recipe.subjectMaskKey = key
    try require(library.saveEdits([(assetID: id, recipe: recipe)]), "保存编辑配方失败")

    // 删来源必须清掉该来源照片引用的蒙版文件。
    try require(library.removeRoot(root), "移除来源失败")
    try require(!fileManager.fileExists(atPath: maskURL.path), "移除来源后仍残留主体蒙版缓存")

    // 还原编辑（清配方）同样要清掉蒙版，且写入结果通过返回值暴露。
    let root2 = try require(db.addRoot(path: "/tmp/photonest-\(UUID().uuidString)"), "addRoot 失败")
    db.upsert([makeRecord(path: "\(root2.path)/n.jpg", rootID: root2.id, thumbKey: "key-n")])
    let id2 = try require(db.assets().first?.id, "写入照片失败")
    let key2 = "check-mask-\(UUID().uuidString)"
    let maskURL2 = Storage.maskURL(for: key2)
    try Data([1, 2, 3]).write(to: maskURL2)
    defer { try? fileManager.removeItem(at: maskURL2) }

    var recipe2 = EditRecipe(kind: .beautify)
    recipe2.subjectMaskKey = key2
    try require(library.saveEdits([(assetID: id2, recipe: recipe2)]), "保存编辑配方失败")
    try require(library.clearEdits(assetIDs: [id2]), "清除编辑配方失败")
    try require(library.editCount() == 0, "清除编辑配方后仍有记录")
    try require(!fileManager.fileExists(atPath: maskURL2.path), "清除编辑配方后仍残留主体蒙版缓存")
}

func checkStopSignal() throws {
    let signal = AIStopSignal()
    try require(!signal.isStopped, "新建停止信号不应已停止")
    signal.requestStop()
    try require(signal.isStopped, "请求停止后应立即生效")
}

// MARK: - 索引结构 / 投影回归

func scalarInt(at url: URL, sql: String) throws -> Int {
    var handle: OpaquePointer?
    guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let handle else {
        throw CheckFailure(message: "打开测试库失败")
    }
    defer { sqlite3_close(handle) }
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
        throw CheckFailure(message: "无法执行测试查询: \(sql)")
    }
    defer { sqlite3_finalize(stmt) }
    guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
    return Int(sqlite3_column_int64(stmt, 0))
}

func temporaryDatabaseURL() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("photonest-checks-\(UUID().uuidString).sqlite")
}

func removeTemporaryDatabase(_ url: URL) {
    for suffix in ["", "-wal", "-shm"] {
        try? FileManager.default.removeItem(atPath: url.path + suffix)
    }
}

/// 整图 AI 结果按 kind 预连接投影：空 OCR 仍算「已识别」，各字段与 payload 一一对应。
func checkAssetAIProjection() throws {
    try withDatabase { db in
        let root = try require(db.addRoot(path: "/tmp/photonest-\(UUID().uuidString)"), "addRoot 失败")
        db.upsert([makeRecord(path: "\(root.path)/ai.jpg", rootID: root.id, thumbKey: "key-ai")])
        let id = try require(db.assets().first?.id, "写入照片失败")

        let before = try require(db.assets().first, "读取照片失败")
        try require(!before.didOCR && !before.didClassify, "未分析时不应标记已识别")
        try require(before.visionLabels.isEmpty && before.faceCount == nil && before.caption == nil,
                    "未分析时 AI 字段应为空")

        db.saveAIResults([
            AIResult(assetID: id, kind: .ocr, payload: ""),
            AIResult(assetID: id, kind: .classify, payload: "猫\n狗"),
            AIResult(assetID: id, kind: .aesthetics, payload: "0.7500"),
            AIResult(assetID: id, kind: .quality,
                     payload: ImageQuality(sharpness: 0.5, edgeDensity: 0.25).payload),
            AIResult(assetID: id, kind: .caption, payload: "窗边的猫"),
            AIResult(assetID: id, kind: .faces, payload: "2", faces: []),
            AIResult(assetID: id, kind: .featurePrint, payload: "3", featureVector: [1, 0, 0]),
        ])

        let asset = try require(db.assets().first, "读取照片失败")
        try require(asset.didOCR, "空文本 OCR 结果仍应标记已识别")
        try require(asset.ocrText == nil, "空文本 OCR 不应产生文字")
        try require(asset.didClassify, "分类结果应标记已识别")
        try require(asset.visionLabels == ["猫", "狗"], "内容标签投影错误: \(asset.visionLabels)")
        try require(asset.aestheticScore == 0.75, "美感分投影错误")
        try require(asset.faceCount == 2, "人脸数投影错误")
        try require(abs((asset.imageQuality?.sharpness ?? 0) - 0.5) < 0.001, "清晰度投影错误")
        try require(asset.caption == "窗边的猫", "描述投影错误")
    }
}

/// schema 里每个带 asset_id 的子表都必须登记进清理清单（隔离表保留用于还原，是唯一例外）。
func checkAssetChildTablesCoverSchema() throws {
    let url = temporaryDatabaseURL()
    defer { removeTemporaryDatabase(url) }
    do {
        let db = try PhotoDatabase(url: url)
        _ = db.roots()
    }

    var handle: OpaquePointer?
    guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let handle else {
        throw CheckFailure(message: "打开测试库失败")
    }
    defer { sqlite3_close(handle) }

    var tables = Set<String>()
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(handle,
                             "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%';",
                             -1, &stmt, nil) == SQLITE_OK else {
        throw CheckFailure(message: "读取表清单失败")
    }
    while sqlite3_step(stmt) == SQLITE_ROW, let raw = sqlite3_column_text(stmt, 0) {
        let table = String(cString: raw)
        var info: OpaquePointer?
        if sqlite3_prepare_v2(handle, "PRAGMA table_info(\(table));", -1, &info, nil) == SQLITE_OK {
            var hasAssetID = false
            while sqlite3_step(info) == SQLITE_ROW {
                if let column = sqlite3_column_text(info, 1), String(cString: column) == "asset_id" {
                    hasAssetID = true
                }
            }
            sqlite3_finalize(info)
            if hasAssetID { tables.insert(table) }
        }
    }
    sqlite3_finalize(stmt)

    let covered = Set(PhotoDatabase.assetChildTables)
    let expected = tables.subtracting(["quarantine"])
    try require(covered == expected,
                "assetChildTables 与 schema 不一致：差异 \(covered.symmetricDifference(expected).sorted())")
}

/// 删除照片时相册成员行一并清掉，避免相册残留幽灵照片直到下次重建。
func checkDeleteAssetsClearsAlbumMembers() throws {
    let url = temporaryDatabaseURL()
    defer { removeTemporaryDatabase(url) }
    do {
        let db = try PhotoDatabase(url: url)
        let root = try require(db.addRoot(path: "/tmp/photonest-\(UUID().uuidString)"), "addRoot 失败")
        let path = "\(root.path)/album.jpg"
        db.upsert([makeRecord(path: path, rootID: root.id, thumbKey: "key-album")])
        let id = try require(db.assets().first?.id, "写入照片失败")
        db.replaceAlbums([AlbumSnapshot(collectionID: "c1", name: "旅行", assetPaths: [path])])
        _ = db.assets()
        db.deleteAssets(ids: [id])
        _ = db.assets()
    }
    try require(try scalarInt(at: url, sql: "SELECT COUNT(*) FROM album_assets;") == 0,
                "删除照片后相册仍残留幽灵成员")
}

/// 来源重叠检测：相同目录、子目录、符号链接指向同一目录都必须拒绝，同来源直接复用。
func checkAddRootRejectsOverlap() throws {
    let fm = FileManager.default
    let base = fm.temporaryDirectory
        .appendingPathComponent("photonest-checks-\(UUID().uuidString)", isDirectory: true)
    let child = base.appendingPathComponent("child", isDirectory: true)
    let link = fm.temporaryDirectory
        .appendingPathComponent("photonest-link-\(UUID().uuidString)")
    try fm.createDirectory(at: child, withIntermediateDirectories: true)
    try fm.createSymbolicLink(at: link, withDestinationURL: base)
    defer {
        try? fm.removeItem(at: base)
        try? fm.removeItem(at: link)
    }

    let url = temporaryDatabaseURL()
    defer { removeTemporaryDatabase(url) }
    let db = try PhotoDatabase(url: url)
    let library = PhotoLibrary(db: db)

    let root = try require(library.addRoot(base), "添加来源失败")
    try require(library.addRoot(base)?.id == root.id, "同一来源应复用已有记录")
    try require(library.addRoot(child) == nil, "子目录不应作为重叠来源")
    try require(library.addRoot(link)?.id == root.id, "符号链接指向同一目录应复用已有来源")
    try require(library.addRoot(base.deletingLastPathComponent()) == nil, "上级目录不应作为重叠来源")
}

// MARK: - 集成检查（真实文件 / Vision / Core Image / 隔离还原 / 迁移）

final class AsyncResultBox<T>: @unchecked Sendable {
    var value: T?
}

/// 在同步自检里驱动 async 接口（隔离区的文件搬运在后台任务里执行）。
func awaitResult<T>(_ operation: @escaping @Sendable () async -> T) throws -> T {
    let box = AsyncResultBox<T>()
    let semaphore = DispatchSemaphore(value: 0)
    Task.detached {
        box.value = await operation()
        semaphore.signal()
    }
    semaphore.wait()
    return try require(box.value, "异步操作没有返回结果")
}

/// 生成一张带高频纹理的测试图，保证清晰度、特征向量与渲染都有可测信号。
func makeTestImage(width: Int = 128, height: Int = 96, inverted: Bool = false) -> CGImage? {
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    for y in 0..<height {
        for x in 0..<width {
            let index = (y * width + x) * 4
            let r = UInt8((x * 17 + y * 31) & 255)
            let g = UInt8((x * 7 + y * 53 + 64) & 255)
            let b = UInt8((x * 29 + y * 11 + 128) & 255)
            if inverted {
                pixels[index] = 255 - r
                pixels[index + 1] = 255 - g
                pixels[index + 2] = 255 - b
            } else {
                pixels[index] = r
                pixels[index + 1] = g
                pixels[index + 2] = b
            }
            pixels[index + 3] = 255
        }
    }
    guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
    return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                   bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                   bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                   provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
}

func averageLuma(_ image: CGImage) -> Double {
    let side = 8
    var pixels = [UInt8](repeating: 0, count: side * side)
    let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
        guard let base = buffer.baseAddress,
              let context = CGContext(data: base, width: side, height: side,
                                      bitsPerComponent: 8, bytesPerRow: side,
                                      space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        return true
    }
    guard drawn else { return 0 }
    return Double(pixels.reduce(0) { $0 + Int($1) }) / Double(side * side) / 255.0
}

func makeFileAsset(id: Int64, url: URL, fileSize: Int64, thumbKey: String) -> PhotoAsset {
    PhotoAsset(id: id, path: url.path, fileName: url.lastPathComponent, fileSize: fileSize,
               mtime: Date(timeIntervalSince1970: 1_700_000_000), width: 96, height: 72,
               takenAt: Date(timeIntervalSince1970: 1_700_000_000), camera: nil, lens: nil,
               iso: nil, gpsLat: nil, gpsLon: nil, thumbKey: thumbKey)
}

/// 真实走一遍 Vision 清晰度与整图特征管道，验证结果按表结构落库、待处理数归零。
func checkAIEngineVisionPipeline() throws {
    let thumbKey = "check-ai-\(UUID().uuidString)"
    let thumbURL = Storage.thumbnailURL(for: thumbKey)
    defer { try? FileManager.default.removeItem(at: thumbURL) }
    let image = try require(makeTestImage(), "生成测试图失败")
    try require(ImageInspector.writeThumbnail(image: image, key: thumbKey), "写缩略图失败")

    let url = temporaryDatabaseURL()
    defer { removeTemporaryDatabase(url) }
    let db = try PhotoDatabase(url: url)
    let root = try require(db.addRoot(path: "/tmp/photonest-\(UUID().uuidString)"), "addRoot 失败")
    db.upsert([AssetRecord(path: "/tmp/photonest-missing-\(UUID().uuidString).jpg",
                           rootID: root.id, fileSize: 1024,
                           mtime: Date(timeIntervalSince1970: 1_700_000_000),
                           width: image.width, height: image.height, takenAt: nil,
                           camera: nil, lens: nil, iso: nil, gpsLat: nil, gpsLon: nil,
                           thumbKey: thumbKey)])
    let engine = AIEngine(db: db)

    let quality = try awaitResult {
        await engine.run(kind: .quality, onProgress: { _ in }, shouldStop: { false })
    }
    try require(quality.scanned == 1 && quality.failed == 0,
                "清晰度分析应成功 1 张，实际 scanned=\(quality.scanned) failed=\(quality.failed)")
    let asset = try require(db.assets().first, "读取照片失败")
    let measured = try require(asset.imageQuality, "清晰度结果没有落库")
    try require(measured.sharpness > 0 && measured.edgeDensity > 0,
                "高频测试图应算出非零清晰度与边缘占比")

    let feature = try awaitResult {
        await engine.run(kind: .featurePrint, onProgress: { _ in }, shouldStop: { false })
    }
    try require(feature.scanned == 1 && feature.failed == 0,
                "特征提取应成功 1 张，实际 scanned=\(feature.scanned) failed=\(feature.failed)")
    try require(db.featureCount() == 1, "整图特征没有落库")
    try require(db.featureVector(for: asset.id)?.isEmpty == false, "特征向量为空")
    try require(db.pendingAICount(kind: .quality) == 0 && db.pendingAICount(kind: .featurePrint) == 0,
                "完成后的分析类型不应再计入待处理")
}

/// 真实走一遍 Core Image 渲染：尺寸保持、曝光提升后画面应更亮。
func checkEditEngineRenderPipeline() throws {
    let image = try require(makeTestImage(width: 160, height: 120), "生成测试图失败")
    var recipe = EditRecipe(kind: .beautify)
    recipe.exposureEV = 0.8
    recipe.contrast = 1.1
    recipe.sharpen = 0.2
    let rendered = try require(EditEngine.shared.render(cgImage: image, recipe: recipe), "渲染失败")
    try require(rendered.width == image.width && rendered.height == image.height,
                "渲染后尺寸应保持不变")
    let before = averageLuma(image)
    let after = averageLuma(rendered)
    try require(after > before + 0.02,
                "提高曝光后画面应更亮：before=\(before) after=\(after)")
}

/// 真实文件移入隔离区再从批次还原：路径、内容与索引可见性都要恢复。
func checkQuarantineAndRestoreRoundTrip() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory
        .appendingPathComponent("photonest-q-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    let fileURL = dir.appendingPathComponent("keep.jpg")
    let payload = Data("quarantine-roundtrip".utf8)
    try payload.write(to: fileURL)
    defer { try? fm.removeItem(at: dir) }

    let url = temporaryDatabaseURL()
    defer { removeTemporaryDatabase(url) }
    let db = try PhotoDatabase(url: url)
    let library = PhotoLibrary(db: db)
    let root = try require(db.addRoot(path: dir.path), "addRoot 失败")
    db.upsert([AssetRecord(path: fileURL.path, rootID: root.id,
                           fileSize: Int64(payload.count),
                           mtime: Date(timeIntervalSince1970: 1_700_000_000),
                           width: 100, height: 100, takenAt: nil, camera: nil, lens: nil,
                           iso: nil, gpsLat: nil, gpsLon: nil, thumbKey: "q-thumb")])
    let asset = try require(library.assets().first, "写入照片失败")

    let outcome = try awaitResult { await library.quarantine([asset]) }
    try require(outcome.moved == 1 && outcome.skipped == 0,
                "应隔离 1 张：moved=\(outcome.moved) skipped=\(outcome.skipped)")
    try require(!fm.fileExists(atPath: fileURL.path), "隔离后原路径文件应被移走")
    try require(library.assets().isEmpty, "隔离照片不应出现在可见索引")
    let summary = try require(library.latestQuarantineSummary(), "缺少隔离批次摘要")
    let quarantineDir = Storage.quarantineDirectory
        .appendingPathComponent(summary.batch, isDirectory: true)
    defer { try? fm.removeItem(at: quarantineDir) }
    try require(fm.fileExists(atPath: quarantineDir.path), "隔离目录应存在")

    let restored = try awaitResult { await library.restoreLatestQuarantine() }
    try require(restored.restored == 1 && restored.failed == 0,
                "还原失败：restored=\(restored.restored) failed=\(restored.failed)")
    try require(fm.fileExists(atPath: fileURL.path), "还原后文件应回到原路径")
    try require((try? Data(contentsOf: fileURL)) == payload, "还原文件内容应一致")
    try require(library.assets().count == 1, "还原后照片应重新可见")
    try require(library.latestQuarantineSummary() == nil, "还原后不应再有隔离批次")
    try require(!fm.fileExists(atPath: quarantineDir.path), "空的隔离批次目录应被清掉")
}

/// 真实文件读取：完全相同的字节合并为完全重复组，不同画面不误判；指纹回调可落库。
func checkDuplicateDetectorRealFilePipeline() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory
        .appendingPathComponent("photonest-dup-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }

    let payload = Data("duplicate-bytes-\(UUID().uuidString)".utf8)
    let otherPayload = Data("different-bytes-\(UUID().uuidString)".utf8) + Data(repeating: 0, count: 64)
    let fileA = dir.appendingPathComponent("a.jpg")
    let fileB = dir.appendingPathComponent("b.jpg")
    let fileC = dir.appendingPathComponent("c.jpg")
    try payload.write(to: fileA)
    try payload.write(to: fileB)
    try otherPayload.write(to: fileC)

    let keys = (0..<3).map { _ in "check-dup-\(UUID().uuidString)" }
    defer { keys.forEach { try? fm.removeItem(at: Storage.thumbnailURL(for: $0)) } }
    let imageA = try require(makeTestImage(width: 96, height: 72), "生成测试图失败")
    let imageC = try require(makeTestImage(width: 96, height: 72, inverted: true), "生成测试图失败")
    try require(ImageInspector.writeThumbnail(image: imageA, key: keys[0]), "写缩略图失败")
    try require(ImageInspector.writeThumbnail(image: imageA, key: keys[1]), "写缩略图失败")
    try require(ImageInspector.writeThumbnail(image: imageC, key: keys[2]), "写缩略图失败")

    let assets = [
        makeFileAsset(id: 1, url: fileA, fileSize: Int64(payload.count), thumbKey: keys[0]),
        makeFileAsset(id: 2, url: fileB, fileSize: Int64(payload.count), thumbKey: keys[1]),
        makeFileAsset(id: 3, url: fileC, fileSize: Int64(otherPayload.count), thumbKey: keys[2]),
    ]
    var fingerprints: [Int64: AssetFingerprint] = [:]
    var saved: [AssetFingerprint] = []
    let groups = DuplicateDetector.detect(in: assets, thresholds: .standard,
                                          fingerprints: &fingerprints,
                                          onFingerprints: { saved.append(contentsOf: $0) })
    try require(groups.count == 1, "应只有一组完全重复，实际 \(groups.count) 组")
    let group = try require(groups.first, "缺少重复组")
    try require(group.match == .exact, "相同字节应判为完全重复，实际 \(group.match)")
    try require(Set(group.items.map(\.asset.id)) == [1, 2], "重复组应只含 a / b 两张")
    try require(fingerprints.count == 3 && Set(saved.map(\.assetID)) == [1, 2, 3],
                "三张照片都应生成并落盘指纹（fingerprints=\(fingerprints.count) saved=\(saved.map(\.assetID))）")
    try require(fingerprints[1]?.sha256 != nil && fingerprints[1]?.sha256 == fingerprints[2]?.sha256,
                "同大小候选应算出相同 SHA-256")
}

/// 旧版数据库（缺新列）打开后自动补列并保留原记录，且用 mtime 归零触发增量重扫。
func checkLegacyDatabaseMigration() throws {
    let url = temporaryDatabaseURL()
    defer { removeTemporaryDatabase(url) }
    var handle: OpaquePointer?
    try require(sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
                "创建旧库失败")
    defer { if let handle { sqlite3_close(handle) } }
    let legacySchema = """
    CREATE TABLE roots(id INTEGER PRIMARY KEY AUTOINCREMENT, path TEXT NOT NULL UNIQUE, added_at REAL NOT NULL);
    CREATE TABLE assets(id INTEGER PRIMARY KEY AUTOINCREMENT, path TEXT NOT NULL UNIQUE, root_id INTEGER NOT NULL,
        file_name TEXT NOT NULL, file_size INTEGER NOT NULL, mtime REAL NOT NULL,
        width INTEGER NOT NULL, height INTEGER NOT NULL, taken_at REAL, camera TEXT, lens TEXT, iso INTEGER,
        gps_lat REAL, gps_lon REAL, thumb_key TEXT NOT NULL);
    INSERT INTO roots(id, path, added_at) VALUES(1, '/tmp/legacy', 1);
    INSERT INTO assets(path, root_id, file_name, file_size, mtime, width, height, thumb_key)
        VALUES('/tmp/legacy/a.jpg', 1, 'a.jpg', 123, 1700000000, 640, 480, 'legacy-thumb');
    """
    try require(sqlite3_exec(handle, legacySchema, nil, nil, nil) == SQLITE_OK, "写入旧 schema 失败")
    sqlite3_close(handle)
    handle = nil

    let db = try PhotoDatabase(url: url)
    let asset = try require(db.assets().first, "旧库迁移后应能读到照片")
    try require(asset.fileName == "a.jpg" && asset.width == 640, "迁移不应丢原字段")
    try require(asset.rating == 0 && asset.source == .file && !asset.favorite, "迁移应补默认值")
    try require(abs(asset.mtime.timeIntervalSince1970) < 0.001,
                "缺新列时迁移应把 mtime 归零，触发增量重扫补元数据")
}

/// 近邻检索必须与逐维暴力计算一致：排序、limit、排除指定照片与不等长特征都保持原语义。
func checkNearestFeaturesMatchesReference() throws {
    try withDatabase { db in
        let library = PhotoLibrary(db: db)
        let root = try require(db.addRoot(path: "/tmp/photonest-\(UUID().uuidString)"), "addRoot 失败")
        let paths = (0..<4).map { "\(root.path)/n\($0).jpg" }
        db.upsert(paths.enumerated().map { index, path in
            makeRecord(path: path, rootID: root.id, thumbKey: "key-near-\(index)")
        })
        var idByPath: [String: Int64] = [:]
        for asset in db.assets() { idByPath[asset.path] = asset.id }
        let ids = try paths.map { path in try require(idByPath[path], "缺少照片 id: \(path)") }
        let vectors: [[Float]] = [
            [1, 0, 0, 0],
            [0, 1, 0, 0],
            [1, 1, 0, 0],
            [3, 4, 0],
        ]
        for (index, id) in ids.enumerated() {
            library.saveFeatureVector(vectors[index], for: id)
        }
        let query: [Float] = [1, 2, 0, 0]
        func reference(excluding: Int64?) -> [(Int64, Float)] {
            var best: [(Int64, Float)] = []
            for (index, id) in ids.enumerated() where id != excluding {
                let candidate = vectors[index]
                let dims = min(query.count, candidate.count)
                var sum = 0.0
                for i in 0..<dims {
                    let delta = Double(query[i] - candidate[i])
                    sum += delta * delta
                }
                best.append((id, Float(sum.squareRoot())))
            }
            return best.sorted { $0.1 < $1.1 }
        }

        let excluded = ids[2]
        let hits = db.nearestFeatures(to: query, limit: 2, excluding: excluded)
        let expected = Array(reference(excluding: excluded).prefix(2))
        try require(hits.count == 2, "应返回 2 条近邻，实际 \(hits.count)")
        for (hit, want) in zip(hits, expected) {
            try require(hit.assetID == want.0, "近邻排序不一致：得到 \(hit.assetID)，期望 \(want.0)")
            try require(abs(hit.distance - want.1) < 0.0001,
                        "近邻距离不一致：得到 \(hit.distance)，期望 \(want.1)")
        }
        try require(db.nearestFeatures(to: query, limit: 99, excluding: nil).count == 4,
                    "limit 大于候选数时应返回全部候选")
        try require(db.nearestFeatures(to: query, limit: 0, excluding: nil).isEmpty, "limit 0 应返回空")
        try require(db.nearestFeatures(to: [], limit: 3, excluding: nil).isEmpty, "空向量应返回空")
    }
}

// MARK: - 运行

final class CheckResults: @unchecked Sendable {
    var passed = 0
    var failed: [String] = []
}

let results = CheckResults()

func run(_ name: String, _ body: () throws -> Void) {
    do {
        try body()
        results.passed += 1
        print("✓ \(name)")
    } catch {
        results.failed.append(name)
        print("✗ \(name)：\(error)")
    }
}

run("配方兼容：旧 JSON 缺省字段", checkEditRecipeDecodesLegacyJSON)
run("配方兼容：编解码往返", checkEditRecipeRoundTrip)
run("规则：文本条件", checkRuleEngineMatchesText)
run("规则：数值范围", checkRuleEngineMatchesNumericRange)
run("规则：任一 / 全部", checkRuleEngineAnyAndAll)
run("截图：取件码 / 单号 / 手机号", checkScreenshotCodes)
run("连拍：签名忽略人脸数", checkBurstSignatureIgnoresFaceCount)
run("连拍：签名跟随评分输入", checkBurstSignatureChangesWithScoreInputs)
run("连拍：签名跟随特征阈值", checkBurstSignatureTracksThreshold)
run("阈值：默认值、预设与越界钳制", checkCleanupThresholdsClampAndPresets)
run("特征：距离量纲与 Vision 一致（L2）", checkFeatureDistanceIsEuclidean)
run("智能相册：关键词搜索", checkSmartAlbumSearch)
run("截图：聊天记录归类", checkScreenshotChatClassification)
run("截图：二维码内容归类", checkScreenshotQRCodeInjection)
run("截图：普通照片不因二维码变身", checkBarcodeDoesNotPromotePhoto)
run("索引：删根目录清理人脸 / 特征", checkRemoveRootCleanup)
run("索引：删照片清理人脸 / 特征", checkDeleteAssetsCleanup)
run("截图：千分位金额与中文紧贴单号", checkScreenshotMoneyAndChineseTracking)
run("检索：上星期 / 上月时间词", checkSearchTimeWords)
run("隔离：不进入扫描清理与 AI 待处理", checkQuarantineHiddenFromCleanupAndAI)
run("规则：评分幂等与手动评分保护", checkRuleRatingIdempotentAndManualProtected)
run("智能相册：删标签清理幽灵引用", checkDeleteTagCleansSmartAlbum)
run("缩略图：同秒内不同修改时间键不同", checkThumbnailKeyKeepsSubsecond)
run("规则：多条规则共享标签归属", checkSharedRuleTagOwnership)
run("描述：只允许本机端点", checkCaptionEndpointMustBeLocal)
run("地点：地名层级拼接与去重", checkPlaceNamingCompose)
run("检索：按城市 / 省名命中地点", checkSearchMatchesPlaceName)
run("去重：内容哈希精确分组", checkDuplicateExactGrouping)
run("去重：画面近似阈值与灰度复核", checkDuplicateSimilarThresholdAndGrayGuard)
run("去重：截图不参与画面近似", checkDuplicateScreenshotGuard)
run("去重：保留建议的选择规则", checkDuplicateBestSelection)
run("去重：整图特征相近分层", checkDuplicateSceneLayer)
run("去重：快照还原 / 修剪 / 失效", checkDuplicateSnapshotRestore)
run("去重：索引存取与删除清理", checkDuplicateStorageRoundTrip)
run("去重：dHash 与灰度缩略图计算", checkDuplicateDHashComputation)
run("索引：删来源 / 清配方清理主体蒙版缓存", checkPhotoLibraryClearsEditMasks)
run("并发：停止信号立即生效", checkStopSignal)
run("索引：AI 结果预连接投影", checkAssetAIProjection)
run("索引：关联子表清单覆盖全部 asset_id 表", checkAssetChildTablesCoverSchema)
run("索引：删照片同步清理相册成员", checkDeleteAssetsClearsAlbumMembers)
run("索引：来源重叠检测覆盖子目录与符号链接", checkAddRootRejectsOverlap)
run("集成：AIEngine 清晰度与特征 Vision 管道", checkAIEngineVisionPipeline)
run("集成：EditEngine Core Image 渲染", checkEditEngineRenderPipeline)
run("集成：隔离区移入与还原往返", checkQuarantineAndRestoreRoundTrip)
run("集成：DuplicateDetector 真实文件与指纹落库", checkDuplicateDetectorRealFilePipeline)
run("集成：旧版数据库自动迁移", checkLegacyDatabaseMigration)
run("检索：近邻向量与暴力参考实现一致", checkNearestFeaturesMatchesReference)

print("")
print(results.failed.isEmpty
      ? "全部通过（\(results.passed) 项）"
      : "失败 \(results.failed.count) 项：\(results.failed.joined(separator: "、"))")
exit(results.failed.isEmpty ? 0 : 1)
