import Foundation
import SQLite3

extension PhotoDatabase {
    // MARK: - Schema

    func migrate() throws {
        try execute("""
        CREATE TABLE IF NOT EXISTS roots(
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            path TEXT NOT NULL UNIQUE,
            added_at REAL NOT NULL
        );
        """)
        try execute("""
        CREATE TABLE IF NOT EXISTS assets(
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            path TEXT NOT NULL UNIQUE,
            root_id INTEGER NOT NULL,
            file_name TEXT NOT NULL,
            file_size INTEGER NOT NULL,
            mtime REAL NOT NULL,
            width INTEGER NOT NULL,
            height INTEGER NOT NULL,
            taken_at REAL,
            camera TEXT,
            lens TEXT,
            iso INTEGER,
            gps_lat REAL,
            gps_lon REAL,
            thumb_key TEXT NOT NULL,
            f_number REAL,
            focal_length REAL,
            rating INTEGER NOT NULL DEFAULT 0,
            source TEXT NOT NULL DEFAULT 'file',
            photo_id TEXT,
            favorite INTEGER NOT NULL DEFAULT 0
        );
        """)
        try execute("CREATE INDEX IF NOT EXISTS idx_assets_root ON assets(root_id);")
        try execute("CREATE INDEX IF NOT EXISTS idx_assets_taken ON assets(taken_at);")

        // 老库没有光圈 / 焦距 / 评分列，补上后要求重扫一次，否则新条件永远匹配不到旧数据。
        var upgraded = false
        let columns = columnNames(of: "assets")
        if !columns.isEmpty {
            if !columns.contains("f_number") {
                try execute("ALTER TABLE assets ADD COLUMN f_number REAL;")
                upgraded = true
            }
            if !columns.contains("focal_length") {
                try execute("ALTER TABLE assets ADD COLUMN focal_length REAL;")
                upgraded = true
            }
            if !columns.contains("rating") {
                try execute("ALTER TABLE assets ADD COLUMN rating INTEGER NOT NULL DEFAULT 0;")
            }
        }
        if upgraded {
            // 老库补了新列，需要重扫这些文件才能填上光圈 / 焦距。
            // 这里只把 mtime 归零让增量扫描重读元数据，不整表删除：
            // 删除会连行 id、用户评分和标签归属一起丢掉。
            try execute("UPDATE assets SET mtime = 0;")
        }
        // 相册归属完全由 PhotoKit 派生，每次扫描整体重建，因此不需要增量迁移。
        try execute("""
        CREATE TABLE IF NOT EXISTS albums (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            collection_id TEXT NOT NULL UNIQUE,
            name TEXT NOT NULL
        );
        """)
        try execute("""
        CREATE TABLE IF NOT EXISTS album_assets (
            album_id INTEGER NOT NULL,
            asset_path TEXT NOT NULL,
            PRIMARY KEY(album_id, asset_path)
        );
        """)
        try execute("CREATE INDEX IF NOT EXISTS idx_album_assets_path ON album_assets(asset_path);")
        // 来源标记：老库里的记录都是文件来源，补列后不需要重扫。
        if !columns.isEmpty {
            if !columns.contains("source") {
                try execute("ALTER TABLE assets ADD COLUMN source TEXT NOT NULL DEFAULT 'file';")
            }
            if !columns.contains("photo_id") {
                try execute("ALTER TABLE assets ADD COLUMN photo_id TEXT;")
            }
            if !columns.contains("favorite") {
                try execute("ALTER TABLE assets ADD COLUMN favorite INTEGER NOT NULL DEFAULT 0;")
            }
        }

        try execute("""
        CREATE TABLE IF NOT EXISTS tags(
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            name TEXT NOT NULL UNIQUE COLLATE NOCASE,
            color TEXT NOT NULL,
            created_at REAL NOT NULL
        );
        """)
        try execute("""
        CREATE TABLE IF NOT EXISTS asset_tag(
            asset_id INTEGER NOT NULL,
            tag_id INTEGER NOT NULL,
            source TEXT NOT NULL,
            rule_id TEXT,
            PRIMARY KEY(asset_id, tag_id)
        );
        """)
        try execute("CREATE INDEX IF NOT EXISTS idx_asset_tag_tag ON asset_tag(tag_id);")
        // 规则与标签的多对多归属：多条规则命中同一标签时，删掉其中一条不会把另一条的标签一起删掉。
        try execute("""
        CREATE TABLE IF NOT EXISTS asset_tag_rule(
            asset_id INTEGER NOT NULL,
            tag_id INTEGER NOT NULL,
            rule_id TEXT NOT NULL,
            PRIMARY KEY(asset_id, tag_id, rule_id)
        );
        """)
        try execute("CREATE INDEX IF NOT EXISTS idx_asset_tag_rule_rule ON asset_tag_rule(rule_id);")
        // 老库的规则标签迁移到归属表（AI 视觉标签不算规则标签）。
        try execute("""
        INSERT OR IGNORE INTO asset_tag_rule(asset_id, tag_id, rule_id)
        SELECT asset_id, tag_id, rule_id FROM asset_tag
        WHERE source = 'rule' AND rule_id IS NOT NULL AND rule_id != 'ai.classify';
        """)
        try execute("""
        CREATE TABLE IF NOT EXISTS rules(
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            enabled INTEGER NOT NULL DEFAULT 1,
            definition_json TEXT NOT NULL,
            updated_at REAL NOT NULL
        );
        """)
        // AI 分析结果独立成表：新增能力只需要加一种 kind，不必反复改 assets 的列。
        try execute("""
        CREATE TABLE IF NOT EXISTS asset_ai(
            asset_id INTEGER NOT NULL,
            kind TEXT NOT NULL,
            version INTEGER NOT NULL,
            payload TEXT NOT NULL,
            updated_at REAL NOT NULL,
            PRIMARY KEY(asset_id, kind)
        );
        """)
        try execute("CREATE INDEX IF NOT EXISTS idx_asset_ai_kind ON asset_ai(kind);")
        // 隔离区：只记"哪个文件被移到了哪里"，原图不删除，随时可以还原。
        try execute("""
        CREATE TABLE IF NOT EXISTS quarantine(
            asset_id INTEGER PRIMARY KEY,
            batch TEXT NOT NULL,
            original_path TEXT NOT NULL,
            quarantine_path TEXT NOT NULL,
            file_size INTEGER NOT NULL DEFAULT 0,
            moved_at REAL NOT NULL
        );
        """)
        try execute("CREATE INDEX IF NOT EXISTS idx_quarantine_batch ON quarantine(batch);")
        // 编辑配方：只存参数，不存像素；原图永远不动，删掉记录就恢复原样。
        try execute("""
        CREATE TABLE IF NOT EXISTS asset_edit(
            asset_id INTEGER PRIMARY KEY,
            kind TEXT NOT NULL,
            recipe_json TEXT NOT NULL,
            updated_at REAL NOT NULL
        );
        """)
        try execute("CREATE INDEX IF NOT EXISTS idx_asset_edit_kind ON asset_edit(kind);")
        // 人脸：一张脸一行，特征向量只在本机参与聚类，不写进照片文件。
        try execute("""
        CREATE TABLE IF NOT EXISTS asset_face(
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            asset_id INTEGER NOT NULL,
            box_x REAL NOT NULL,
            box_y REAL NOT NULL,
            box_w REAL NOT NULL,
            box_h REAL NOT NULL,
            quality REAL NOT NULL,
            vector BLOB NOT NULL,
            face_key TEXT NOT NULL,
            person_id INTEGER,
            descriptor TEXT NOT NULL DEFAULT 'scene',
            updated_at REAL NOT NULL
        );
        """)
        try execute("CREATE INDEX IF NOT EXISTS idx_asset_face_asset ON asset_face(asset_id);")
        try execute("CREATE INDEX IF NOT EXISTS idx_asset_face_person ON asset_face(person_id);")
        // 老库的人脸记录都是系统整图特征；补列后会在下次识别时按新特征覆盖。
        if !columnNames(of: "asset_face").contains("descriptor") {
            try execute("ALTER TABLE asset_face ADD COLUMN descriptor TEXT NOT NULL DEFAULT 'scene';")
        }
        // 人物：name 为空表示自动分组出来、还没命名。
        try execute("""
        CREATE TABLE IF NOT EXISTS people(
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            name TEXT NOT NULL DEFAULT '',
            created_at REAL NOT NULL
        );
        """)
        // 相似照片特征：整图特征向量单独一张表，assets 仍然只存可展示的元数据。
        try execute("""
        CREATE TABLE IF NOT EXISTS asset_feature(
            asset_id INTEGER PRIMARY KEY,
            dims INTEGER NOT NULL,
            vector BLOB NOT NULL,
            updated_at REAL NOT NULL
        );
        """)
        // 智能相册：只存查询条件，命中结果每次现算，不会和照片状态脱节。
        try execute("""
        CREATE TABLE IF NOT EXISTS smart_albums(
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            name TEXT NOT NULL,
            query_json TEXT NOT NULL,
            created_at REAL NOT NULL
        );
        """)
        // 连拍/相似分组快照：单行保存，输入签名一致时直接复用，避免每次打开面板都重算。
        try execute("""
        CREATE TABLE IF NOT EXISTS burst_snapshot(
            id INTEGER PRIMARY KEY CHECK(id = 1),
            payload_json TEXT NOT NULL,
            updated_at REAL NOT NULL
        );
        """)
        // 去重指纹：内容哈希 + dHash 感知哈希 + 灰度缩略图。signature 记来源版本，文件没变就直接复用。
        try execute("""
        CREATE TABLE IF NOT EXISTS asset_fingerprint(
            asset_id INTEGER PRIMARY KEY,
            signature TEXT NOT NULL,
            sha256 TEXT,
            dhash INTEGER,
            gray BLOB,
            updated_at REAL NOT NULL
        );
        """)
        // 重复照片分组快照：单行保存，输入签名一致时直接复用。
        try execute("""
        CREATE TABLE IF NOT EXISTS duplicate_snapshot(
            id INTEGER PRIMARY KEY CHECK(id = 1),
            payload_json TEXT NOT NULL,
            updated_at REAL NOT NULL
        );
        """)
        // 规则评分来源：重跑或删除规则时只回滚仍由该规则写入的星级，不覆盖手动评分。
        try execute("""
        CREATE TABLE IF NOT EXISTS asset_rule_rating(
            asset_id INTEGER NOT NULL,
            rule_id TEXT NOT NULL,
            rating INTEGER NOT NULL,
            PRIMARY KEY(asset_id, rule_id)
        );
        """)
        try execute("CREATE INDEX IF NOT EXISTS idx_asset_rule_rating_rule ON asset_rule_rating(rule_id);")
    }

    /// 读取某张表已有的列名，用于给老库做增量迁移。
    private func columnNames(of table: String) -> Set<String> {
        var out = Set<String>()
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "PRAGMA table_info(\(table));", -1, &stmt, nil) == SQLITE_OK else { return out }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let name = text(stmt, 1) { out.insert(name) }
        }
        return out
    }
}
