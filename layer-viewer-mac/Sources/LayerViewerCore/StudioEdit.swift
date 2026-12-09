// キーマップの書き込みと動作の一覧（ZMK Studio RPC）。メッセージの番号は zmk-studio-messages の .proto
// （proto/zmk/keymap.proto・behaviors.proto）による。組み立てと解釈は通信から切り離し、実機で記録した
// 応答のバイト列で単体テストする。
import Foundation

// MARK: - 動作と引数の種類（behaviors.get_behavior_details の metadata）

/// 引数 1 つ分の値の種類（BehaviorParameterValueDescription の value_type）
public enum ParamKind: Codable, Equatable {
    case empty                                            // nil（引数なし）
    case constant(UInt32)                                 // 定数（名前付きの選択肢）
    case range(min: Int32, max: Int32)                    // 範囲の数値
    case hidUsage(keyboardMax: UInt32, consumerMax: UInt32)  // キー（HID usage＋修飾）
    case layerId                                          // レイヤー
}

public struct ParamDesc: Codable, Equatable {
    public var name: String
    public var kind: ParamKind
    public init(name: String, kind: ParamKind) { self.name = name; self.kind = kind }
}

/// 引数の組（BehaviorBindingParametersSet）。param1 の値によって param2 の種類が変わる動作（Bluetooth 等）は組が複数ある
public struct ParamSet: Codable, Equatable {
    public var param1: [ParamDesc]
    public var param2: [ParamDesc]
    public init(param1: [ParamDesc] = [], param2: [ParamDesc] = []) { self.param1 = param1; self.param2 = param2 }
}

public struct BehaviorDetails: Codable, Equatable {
    public var id: Int
    public var name: String
    public var sets: [ParamSet]
    public init(id: Int, name: String, sets: [ParamSet] = []) { self.id = id; self.name = name; self.sets = sets }
}

/// set_layer_binding の結果（SetLayerBindingResponse）
public enum SetBindingResult: Equatable {
    case ok, invalidLocation, invalidBehavior, invalidParameters, unknown(UInt64)
    public var message: String {
        switch self {
        case .ok: return "OK"
        case .invalidLocation: return "キーの位置またはレイヤーが不正です"
        case .invalidBehavior: return "動作が不正です"
        case .invalidParameters: return "引数が不正です（キーボードが受け付けない値）"
        case .unknown(let n): return "割り当てに失敗しました（応答 \(n)）"
        }
    }
}

// MARK: - メッセージの組み立てと解釈

public enum StudioMessages {
    // keymap サブシステム（5）の Request
    public static let getKeymap = Proto.field(1, varint: 1)
    public static let checkUnsavedChanges = Proto.field(3, varint: 1)
    public static let saveChanges = Proto.field(4, varint: 1)
    public static let discardChanges = Proto.field(5, varint: 1)
    // behaviors サブシステム（4）の Request
    public static let listAllBehaviors = Proto.field(1, varint: 1)
    public static func getBehaviorDetails(id: Int) -> [UInt8] { Proto.field(2, bytes: Proto.field(1, varint: UInt64(id))) }

    /// BehaviorBinding { sint32 behavior_id = 1; uint32 param1 = 2; uint32 param2 = 3 }
    static func binding(_ b: Binding) -> [UInt8] {
        Proto.field(1, varint: Proto.zigzagEncode(b.behaviorId)) + Proto.field(2, varint: UInt64(b.param1))
            + Proto.field(3, varint: UInt64(b.param2))
    }

    /// keymap.set_layer_binding = 2 { uint32 layer_id = 1; int32 key_position = 2; BehaviorBinding binding = 3 }
    public static func setLayerBinding(layerId: Int, position: Int, binding b: Binding) -> [UInt8] {
        Proto.field(2, bytes: Proto.field(1, varint: UInt64(layerId)) + Proto.field(2, varint: UInt64(position))
                    + Proto.field(3, bytes: binding(b)))
    }

    static func parseBinding(_ data: Data) throws -> Binding {
        let b = try Proto.parse(data)
        return Binding(behaviorId: Proto.zigzag(b.first(1)?.varint ?? 0),
                       param1: UInt32(truncatingIfNeeded: b.first(2)?.varint ?? 0),
                       param2: UInt32(truncatingIfNeeded: b.first(3)?.varint ?? 0))
    }

    /// keymap.Response の get_keymap（1）→ Keymap { repeated Layer layers = 1 }
    static func parseKeymap(_ resp: [ProtoField]) throws -> [Layer] {
        guard let kmf = resp.first(1) else { throw StudioError.decode }
        var layers: [Layer] = []
        for (i, lf) in try Proto.parse(kmf.bytes).all(1).enumerated() {
            let f = try Proto.parse(lf.bytes)
            var layer = Layer()
            layer.id = Int(f.first(1)?.varint ?? 0)
            layer.name = String(decoding: f.first(2)?.bytes ?? Data(), as: UTF8.self)
            if layer.name.isEmpty { layer.name = "Layer \(i)" }
            layer.bindings = try f.all(3).map { try parseBinding($0.bytes) }
            layers.append(layer)
        }
        return layers
    }

    /// keymap.Response の set_layer_binding（2）。oneof の enum なので 0（OK）も送られる
    static func parseSetLayerBinding(_ resp: [ProtoField]) throws -> SetBindingResult {
        guard let f = resp.first(2) else { throw StudioError.decode }
        switch f.varint {
        case 0: return .ok
        case 1: return .invalidLocation
        case 2: return .invalidBehavior
        case 3: return .invalidParameters
        default: return .unknown(f.varint)
        }
    }

    /// keymap.Response の bool の応答（check_unsaved_changes = 3、discard_changes = 5）
    static func parseBool(_ resp: [ProtoField], field: Int) throws -> Bool {
        guard let f = resp.first(field) else { throw StudioError.decode }
        return f.varint != 0
    }

    /// keymap.Response の save_changes（4）→ SaveChangesResponse { bool ok = 1 | SaveChangesErrorCode err = 2 }
    static func parseSaveChanges(_ resp: [ProtoField]) throws {
        guard let f = resp.first(4) else { throw StudioError.decode }
        let r = try Proto.parse(f.bytes)
        if let e = r.first(2) {
            let names = [1: "一般的なエラー", 2: "保存に未対応", 3: "保存領域が足りない"]
            throw StudioError.rpc("保存に失敗しました（\(names[Int(e.varint)] ?? "コード \(e.varint)")）")
        }
        guard r.first(1) != nil else { throw StudioError.decode }
    }

    /// behaviors.Response の list_all_behaviors（1）→ { repeated uint32 behaviors = 1 }（packed）
    static func parseBehaviorList(_ resp: [ProtoField]) throws -> [Int] {
        guard let lbf = resp.first(1) else { throw StudioError.decode }
        var ids: [Int] = []
        for f in try Proto.parse(lbf.bytes).all(1) {
            ids += f.bytes.isEmpty ? [Int(f.varint)] : try Proto.packedVarints(f.bytes).map { Int($0) }
        }
        return ids
    }

    /// behaviors.Response の get_behavior_details（2）
    static func parseBehaviorDetails(_ resp: [ProtoField]) throws -> BehaviorDetails {
        guard let df = resp.first(2) else { throw StudioError.decode }
        let d = try Proto.parse(df.bytes)
        var out = BehaviorDetails(id: Int(d.first(1)?.varint ?? 0),
                                  name: String(decoding: d.first(2)?.bytes ?? Data(), as: UTF8.self))
        for sf in d.all(3) {
            let s = try Proto.parse(sf.bytes)
            out.sets.append(ParamSet(param1: try s.all(1).map { try parseParamDesc($0.bytes) },
                                     param2: try s.all(2).map { try parseParamDesc($0.bytes) }))
        }
        return out
    }

    static func parseParamDesc(_ data: Data) throws -> ParamDesc {
        let f = try Proto.parse(data)
        let name = String(decoding: f.first(1)?.bytes ?? Data(), as: UTF8.self)
        func int32(_ v: UInt64) -> Int32 { Int32(truncatingIfNeeded: v) }
        let kind: ParamKind
        if let c = f.first(3) {
            kind = .constant(UInt32(truncatingIfNeeded: c.varint))
        } else if let r = f.first(4) {
            let rf = try Proto.parse(r.bytes)
            kind = .range(min: int32(rf.first(1)?.varint ?? 0), max: int32(rf.first(2)?.varint ?? 0))
        } else if let h = f.first(5) {
            let hf = try Proto.parse(h.bytes)
            kind = .hidUsage(keyboardMax: UInt32(truncatingIfNeeded: hf.first(1)?.varint ?? 0),
                             consumerMax: UInt32(truncatingIfNeeded: hf.first(2)?.varint ?? 0))
        } else if f.first(6) != nil {
            kind = .layerId
        } else {
            kind = .empty
        }
        return ParamDesc(name: name, kind: kind)
    }
}

// MARK: - 書き込み（キーボードの RAM へ。フラッシュへは saveChanges で）

public extension StudioClient {
    /// 1 キーの割り当てを変える（キーボードの RAM だけ。保存するまでフラッシュには書かれない）
    func setLayerBinding(layerId: Int, position: Int, binding: Binding) throws {
        let r = try StudioMessages.parseSetLayerBinding(
            call(subsystem: 5, StudioMessages.setLayerBinding(layerId: layerId, position: position, binding: binding)))
        guard r == .ok else { throw StudioError.rpc(r.message) }
    }

    func hasUnsavedChanges() throws -> Bool {
        try StudioMessages.parseBool(call(subsystem: 5, StudioMessages.checkUnsavedChanges), field: 3)
    }

    /// フラッシュへ保存する
    func saveChanges() throws {
        try StudioMessages.parseSaveChanges(call(subsystem: 5, StudioMessages.saveChanges, timeout: 5))
    }

    /// RAM の変更を捨ててフラッシュの内容に戻す
    func discardChanges() throws {
        let ok = try StudioMessages.parseBool(call(subsystem: 5, StudioMessages.discardChanges, timeout: 5), field: 5)
        guard ok else { throw StudioError.rpc("破棄に失敗しました") }
    }
}

// MARK: - 引数の選び方（編集欄の組み立てと検証）

/// 編集欄に出す入力の種類
public enum ParamEditor: Equatable {
    case none                                             // 引数なし
    case hid(keyboardMax: UInt32, consumerMax: UInt32)    // 分類＋キー＋修飾
    case layer                                            // レイヤー名の一覧
    case choices([ParamChoice])                           // 定数の一覧（範囲があれば数値の欄も）
    case range(min: Int32, max: Int32)
}

public struct ParamChoice: Equatable {
    public var name: String
    public var value: UInt32
}

public enum BindingRules {
    /// param1 の候補（全ての組の param1。同じ定数は 1 つにまとめる）
    public static func param1Descs(_ d: BehaviorDetails) -> [ParamDesc] {
        var out: [ParamDesc] = []
        for s in d.sets { for p in s.param1 where !out.contains(p) { out.append(p) } }
        return out
    }

    public static func matches(_ v: UInt32, _ p: ParamDesc, layerIds: [Int]) -> Bool {
        switch p.kind {
        case .empty: return v == 0
        case .constant(let c): return v == c
        case let .range(lo, hi): return Int64(Int32(bitPattern: v)) >= Int64(lo) && Int64(Int32(bitPattern: v)) <= Int64(hi)
        case let .hidUsage(kmax, cmax):
            let k = HidKey(param: v)
            if k.page == 0x07 { return UInt32(k.id) <= kmax }
            if k.page == 0x0C { return UInt32(k.id) <= cmax }
            return false
        case .layerId: return layerIds.contains(Int(v))
        }
    }

    /// param1 の値に合う組（param2 の種類はこの組で決まる）
    public static func set(for param1: UInt32, in d: BehaviorDetails, layerIds: [Int]) -> ParamSet? {
        d.sets.first { $0.param1.isEmpty ? param1 == 0 : $0.param1.contains { matches(param1, $0, layerIds: layerIds) } }
    }

    public static func param2Descs(_ d: BehaviorDetails, param1: UInt32, layerIds: [Int]) -> [ParamDesc] {
        set(for: param1, in: d, layerIds: layerIds)?.param2 ?? []
    }

    /// 引数の説明の並びから、編集欄の種類を決める
    public static func editor(_ descs: [ParamDesc]) -> ParamEditor {
        let real = descs.filter { $0.kind != .empty }
        guard !real.isEmpty else { return .none }
        for p in real { if case let .hidUsage(k, c) = p.kind { return .hid(keyboardMax: k, consumerMax: c) } }
        if real.contains(where: { $0.kind == .layerId }) { return .layer }
        let consts = real.compactMap { p -> ParamChoice? in
            if case .constant(let v) = p.kind { return ParamChoice(name: p.name, value: v) }
            return nil
        }
        if !consts.isEmpty { return .choices(consts) }
        if case let .range(lo, hi) = real[0].kind { return .range(min: lo, max: hi) }
        return .none
    }

    /// 引数の既定値（動作を選び直したときの初期値）
    public static func defaultValue(_ descs: [ParamDesc], layerIds: [Int]) -> UInt32 {
        guard let p = descs.first(where: { $0.kind != .empty }) else { return 0 }
        switch p.kind {
        case .empty: return 0
        case .constant(let c): return c
        case .range(let lo, _): return UInt32(bitPattern: lo)
        case .hidUsage: return HidKey(page: 0x07, id: 0x04).param  // A
        case .layerId: return UInt32(layerIds.first ?? 0)
        }
    }

    /// 動作を選び直したときの割り当て（引数は既定値）
    public static func defaultBinding(_ d: BehaviorDetails, layerIds: [Int]) -> Binding {
        let p1 = defaultValue(param1Descs(d), layerIds: layerIds)
        let p2 = defaultValue(param2Descs(d, param1: p1, layerIds: layerIds), layerIds: layerIds)
        return Binding(behaviorId: d.id, param1: p1, param2: p2)
    }

    /// キーボードへ送る前の検証。引数の情報が無い動作（キーボードが metadata を返さない）は検証しない
    public static func isValid(_ b: Binding, _ d: BehaviorDetails, layerIds: [Int]) -> Bool {
        guard b.behaviorId == d.id else { return false }
        guard !d.sets.isEmpty else { return true }
        guard let s = set(for: b.param1, in: d, layerIds: layerIds) else { return false }
        if s.param2.isEmpty { return b.param2 == 0 }
        return s.param2.contains { matches(b.param2, $0, layerIds: layerIds) }
    }
}
