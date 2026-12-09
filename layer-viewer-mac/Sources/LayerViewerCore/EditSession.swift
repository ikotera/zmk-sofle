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

/// 保存の直前に書く 1 行。revertOf は「元に戻す」で書いた行のとき、戻した行の id。
/// op は、そのキーを最後に変えた割り当ての操作の id（S6。一括の割り当てでは全キーが同じ id）。
/// v1.4.0 までの行には op が無い（nil）。その行は 1 行ずつ戻す
public struct EditRecord: Codable, Equatable {
    public var id: String
    public var time: String
    public var layerId: Int
    public var layerName: String
    public var position: Int
    public var before: Binding
    public var after: Binding
    public var revertOf: String?
    public var op: String?

    public init(id: String = UUID().uuidString, time: String, layerId: Int, layerName: String, position: Int,
                before: Binding, after: Binding, revertOf: String? = nil, op: String? = nil) {
        self.id = id; self.time = time; self.layerId = layerId; self.layerName = layerName
        self.position = position; self.before = before; self.after = after; self.revertOf = revertOf; self.op = op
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

    /// 保存する変更を記録の行にする。reverts は（レイヤー id, 位置）→ 戻した記録の id、ops は（レイヤー id, 位置）→ 操作の id
    public static func records(_ changes: [EditChange], date: Date, reverts: [String: String] = [:],
                               ops: [String: String] = [:]) -> [EditRecord] {
        let t = ISO8601DateFormatter().string(from: date)
        return changes.map {
            let k = key(layerId: $0.layerId, position: $0.position)
            return EditRecord(time: t, layerId: $0.layerId, layerName: $0.layerName, position: $0.position,
                              before: $0.before, after: $0.after, revertOf: reverts[k], op: ops[k])
        }
    }

    public static func key(layerId: Int, position: Int) -> String { "\(layerId):\(position)" }

    /// 「元に戻す」の対象: 新しい方から、まだ戻していない通常の変更（「元に戻す」で書いた行は対象にしない）
    public static func undoCandidate(_ records: [EditRecord]) -> EditRecord? {
        let reverted = Set(records.compactMap(\.revertOf))
        return records.last { $0.revertOf == nil && !reverted.contains($0.id) }
    }

    /// 「元に戻す」1 回で戻す行（S6）: 対象の行と同じ操作の id を持つ、まだ戻していない通常の変更を全部。
    /// 操作の id が無い行（v1.4.0 までの記録）は、その 1 行だけ。位置の昇順に並べる
    public static func undoGroup(_ records: [EditRecord]) -> [EditRecord] {
        guard let c = undoCandidate(records) else { return [] }
        guard let op = c.op else { return [c] }
        let reverted = Set(records.compactMap(\.revertOf))
        // 同じキーが同じ操作の行に 2 回あれば新しい方（後の行）を使う
        var latest: [String: EditRecord] = [:]
        for r in records where r.op == op && r.revertOf == nil && !reverted.contains(r.id) {
            latest[key(layerId: r.layerId, position: r.position)] = r
        }
        return latest.values.sorted { ($0.layerId, $0.position) < ($1.layerId, $1.position) }
    }

    /// 戻せない行: キーボードのいまの値が記録の「後」と違う（記録の後に変わった）。1 つでもあれば全部を戻さない
    public static func undoBlockers(_ group: [EditRecord], current: (_ layerId: Int, _ position: Int) -> Binding?) -> [EditRecord] {
        group.filter { current($0.layerId, $0.position) != $0.after }
    }
}

// MARK: - 複数のキーの選択（S6）

/// 表示中のレイヤーで選んでいるキー（位置の昇順）。クリックで 1 キーだけ、Shift＋クリックで足す・外す
public struct KeySelection: Equatable {
    public private(set) var positions: [Int]

    public init(_ positions: [Int] = []) { self.positions = Array(Set(positions)).sorted() }

    public var isEmpty: Bool { positions.isEmpty }
    public var count: Int { positions.count }
    /// 1 キーだけを選んでいるとき、その位置
    public var single: Int? { positions.count == 1 ? positions[0] : nil }
    public func contains(_ pos: Int) -> Bool { positions.contains(pos) }

    /// クリック。extend（Shift）なら足す（選択済みなら外す）、そうでなければそのキーだけにする
    public mutating func click(_ pos: Int, extend: Bool) {
        if !extend { positions = [pos]; return }
        if let i = positions.firstIndex(of: pos) { positions.remove(at: i) } else { positions = (positions + [pos]).sorted() }
    }

    public mutating func clear() { positions = [] }

    /// 範囲外（キーの数以上）の位置を外す
    public mutating func clamp(count n: Int) { positions = positions.filter { $0 >= 0 && $0 < n } }

    /// 選んだキーの割り当てがすべて同じならその値、違えば（または空なら）nil（編集欄の「（複数の値）」）
    public static func common(_ bindings: [Binding]) -> Binding? {
        guard let f = bindings.first, bindings.allSatisfy({ $0 == f }) else { return nil }
        return f
    }

    /// 人が読む位置の並び（「位置 1, 2, 5」）。多ければ先頭だけを出して「ほか n キー」
    public static func describe(_ positions: [Int], limit: Int = 8) -> String {
        let head = positions.prefix(limit).map(String.init).joined(separator: ", ")
        return positions.count > limit ? "位置 \(head) ほか \(positions.count - limit) キー" : "位置 \(head)"
    }
}

// MARK: - 一括の割り当て（S6）

/// 1 キー分の書き込み。revertOf は「元に戻す」で書くとき、戻す記録の id
public struct BulkTarget: Equatable {
    public var layerId: Int
    public var position: Int
    public var binding: Binding
    public var revertOf: String?

    public init(layerId: Int, position: Int, binding: Binding, revertOf: String? = nil) {
        self.layerId = layerId; self.position = position; self.binding = binding; self.revertOf = revertOf
    }
}

public struct BulkOutcome: Equatable {
    public var succeeded: [BulkTarget] = []
    /// 拒否・応答なしで止めたキーと理由
    public var failed: BulkTarget?
    public var failure: String?
    /// 止めたため送っていないキー
    public var notSent: [BulkTarget] = []
    public var completed: Bool { failed == nil }
}

public enum BulkAssign {
    /// 送る順: 位置の昇順。いまの値がすでに同じキーは送らない（unchanged に入れる）
    public static func plan(layerId: Int, positions: [Int], binding: Binding,
                            current: (Int) -> Binding?) -> (send: [BulkTarget], unchanged: [Int]) {
        var send: [BulkTarget] = [], unchanged: [Int] = []
        for p in Array(Set(positions)).sorted() {
            if current(p) == binding { unchanged.append(p) } else { send.append(BulkTarget(layerId: layerId, position: p, binding: binding)) }
        }
        return (send, unchanged)
    }

    /// 渡した順に 1 キーずつ送る。失敗したらそこで止め、残りは送らない
    public static func run(_ targets: [BulkTarget], set: (BulkTarget) throws -> Void) -> BulkOutcome {
        var out = BulkOutcome()
        for (i, t) in targets.enumerated() {
            do {
                try set(t)
                out.succeeded.append(t)
            } catch {
                out.failed = t
                out.failure = error.localizedDescription
                out.notSent = Array(targets[(i + 1)...])
                break
            }
        }
        return out
    }

    /// 結果の文言（状態の行）。mismatched は読み直した値が送った値と違ったキーの位置
    public static func report(_ o: BulkOutcome, revert: Bool, unchanged: [Int] = [], mismatched: [Int] = []) -> String {
        let verb = revert ? "記録から前の値に戻しました" : "割り当てました"
        var s: String
        if o.succeeded.isEmpty {
            s = o.completed ? "送るキーがありません" : (revert ? "戻せません" : "割り当てられません")
        } else if o.succeeded.count == 1 && o.completed && unchanged.isEmpty {
            s = verb
        } else {
            s = "\(o.succeeded.count) キー（\(KeySelection.describe(o.succeeded.map(\.position)))）" + (revert ? "を" : "に") + verb
        }
        if let f = o.failed {
            s += "。位置 \(f.position) で止めました: \(o.failure ?? "")"
            if !o.notSent.isEmpty { s += "。残りの\(KeySelection.describe(o.notSent.map(\.position))) には送っていません" }
            if !o.succeeded.isEmpty { s += "。送った分は RAM にだけあり「破棄」で戻せます" }
            return s
        }
        if !unchanged.isEmpty { s += "。\(KeySelection.describe(unchanged)) はすでに同じ値のため送っていません" }
        if !mismatched.isEmpty { return s + "。ただし \(KeySelection.describe(mismatched)) は、読み直した値が送った値と違います（表示はキーボードの値）" }
        return s + (revert ? "（キーボードの RAM のみ。「保存」で確定します）"
                           : "（キーボードの RAM のみ。「保存」までフラッシュには書かれず、キーボードを再起動すると元に戻ります）")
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
