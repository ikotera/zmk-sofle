// 編集の状態（保存済みとキーボードの RAM の差）、編集の記録（edits.jsonl）、キーマップの控え、キーの当たり判定。
// 通信と画面から切り離して単体テストする。
import Foundation

// MARK: - 編集の状態

/// 1 キー分の変更（保存済みの値 → いまの値）
public struct EditChange: Codable, Equatable {
    public var layerId: Int
    public var layerName: String
    public var position: Int
    public var before: Binding
    public var after: Binding
}

/// 保存済み（フラッシュにあるとみなす）割り当てと、キーボードの RAM にあるいまの割り当て。
/// いまの値はキーボードから読み直した値で置き換える（要求した値ではなく、キーボードが受け付けた値を正とする）
public struct EditSession {
    public private(set) var saved: [Layer]
    public private(set) var current: [Layer]

    public init(layers: [Layer]) { saved = layers; current = layers }

    /// キーボードから読み直したいまの割り当て
    public mutating func update(current layers: [Layer]) { current = layers }

    /// 保存したら、いまの割り当てを保存済みにする
    public mutating func markSaved() { saved = current }

    /// 破棄したら、キーボードから読み直した値で両方を置き換える
    public mutating func reset(_ layers: [Layer]) { saved = layers; current = layers }

    public func binding(layerId: Int, position: Int) -> Binding? {
        guard let l = current.first(where: { $0.id == layerId }), position < l.bindings.count else { return nil }
        return l.bindings[position]
    }

    public var changes: [EditChange] {
        var out: [EditChange] = []
        for l in current {
            guard let s = saved.first(where: { $0.id == l.id }) else { continue }
            for (pos, b) in l.bindings.enumerated() where pos < s.bindings.count && s.bindings[pos] != b {
                out.append(EditChange(layerId: l.id, layerName: l.name, position: pos, before: s.bindings[pos], after: b))
            }
        }
        return out
    }

    public func isChanged(layerId: Int, position: Int) -> Bool {
        guard let c = current.first(where: { $0.id == layerId }), let s = saved.first(where: { $0.id == layerId }),
              position < c.bindings.count, position < s.bindings.count else { return false }
        return c.bindings[position] != s.bindings[position]
    }
}

// MARK: - 編集の記録（~/Library/Application Support/LayerViewer/edits.jsonl）

/// 保存の直前に書く 1 行。revertOf は「元に戻す」で書いた行のとき、戻した行の id
public struct EditRecord: Codable, Equatable {
    public var id: String
    public var time: String
    public var layerId: Int
    public var layerName: String
    public var position: Int
    public var before: Binding
    public var after: Binding
    public var revertOf: String?

    public init(id: String = UUID().uuidString, time: String, layerId: Int, layerName: String, position: Int,
                before: Binding, after: Binding, revertOf: String? = nil) {
        self.id = id; self.time = time; self.layerId = layerId; self.layerName = layerName
        self.position = position; self.before = before; self.after = after; self.revertOf = revertOf
    }
}

public enum EditJournal {
    public static var url: URL { KeymapData.supportDirectory.appendingPathComponent("edits.jsonl") }

    public static func line(_ r: EditRecord) -> String {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: (try? e.encode(r)) ?? Data(), as: UTF8.self)
    }

    /// 読めない行は飛ばす（手で編集されても他の行を使えるように）
    public static func parse(_ text: String) -> [EditRecord] {
        text.split(separator: "\n").compactMap { try? JSONDecoder().decode(EditRecord.self, from: Data($0.utf8)) }
    }

    public static func load(_ url: URL = url) -> [EditRecord] {
        (try? String(contentsOf: url, encoding: .utf8)).map(parse) ?? []
    }

    public static func append(_ records: [EditRecord], to url: URL = url) throws {
        guard !records.isEmpty else { return }
        let text = records.map(line).joined(separator: "\n") + "\n"
        if !FileManager.default.fileExists(atPath: url.path) {
            try Data().write(to: url)
        }
        let h = try FileHandle(forWritingTo: url)
        defer { try? h.close() }
        try h.seekToEnd()
        try h.write(contentsOf: Data(text.utf8))
    }

    /// 保存する変更を記録の行にする。reverts は（レイヤー id, 位置）→ 戻した記録の id
    public static func records(_ changes: [EditChange], date: Date, reverts: [String: String] = [:]) -> [EditRecord] {
        let t = ISO8601DateFormatter().string(from: date)
        return changes.map {
            EditRecord(time: t, layerId: $0.layerId, layerName: $0.layerName, position: $0.position,
                       before: $0.before, after: $0.after, revertOf: reverts[key(layerId: $0.layerId, position: $0.position)])
        }
    }

    public static func key(layerId: Int, position: Int) -> String { "\(layerId):\(position)" }

    /// 「元に戻す」の対象: 新しい方から、まだ戻していない通常の変更（「元に戻す」で書いた行は対象にしない）
    public static func undoCandidate(_ records: [EditRecord]) -> EditRecord? {
        let reverted = Set(records.compactMap(\.revertOf))
        return records.last { $0.revertOf == nil && !reverted.contains($0.id) }
    }
}

// MARK: - キーマップの控え

public enum KeymapBackup {
    public static func fileName(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return "keymap-backup-\(f.string(from: date)).json"
    }

    @discardableResult
    public static func write(_ km: KeymapData, date: Date = Date(), dir: URL = KeymapData.supportDirectory) throws -> URL {
        let url = dir.appendingPathComponent(fileName(date))
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try e.encode(km).write(to: url)
        return url
    }
}

// MARK: - キーの当たり判定（物理配列の座標、キー単位）

public enum KeyGeometry {
    /// 点（キー単位）がどのキーの上か。回転したキーは、点を逆に回してから矩形と比べる
    public static func keyIndex(atX px: Double, y py: Double, keys: [KeyAttr]) -> Int? {
        for (i, k) in keys.enumerated().reversed() {
            let rx = Double(k.rx) / 100, ry = Double(k.ry) / 100
            let rad = -Double(k.r) / 100 * .pi / 180
            let dx = px - rx, dy = py - ry
            let lx = rx + dx * cos(rad) - dy * sin(rad), ly = ry + dx * sin(rad) + dy * cos(rad)
            let x = Double(k.x) / 100, y = Double(k.y) / 100
            if lx >= x && lx < x + Double(k.width) / 100 && ly >= y && ly < y + Double(k.height) / 100 { return i }
        }
        return nil
    }
}
