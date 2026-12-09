// ZMK Studio RPC（USB シリアル）でキーマップを読み書きする最小実装。
// 依存を増やさないため、必要なメッセージだけを手書きの protobuf で扱う。
// 書き込み（set_layer_binding・save_changes・discard_changes）のメッセージは StudioEdit.swift。
import Foundation

// MARK: - データモデル（取得結果。JSON でキャッシュする）

public struct KeyAttr: Codable, Equatable {
    public var width = 0, height = 0, x = 0, y = 0, r = 0, rx = 0, ry = 0  // 1/100 キー単位, r は 1/100 度
    public init(width: Int = 100, height: Int = 100, x: Int = 0, y: Int = 0, r: Int = 0, rx: Int = 0, ry: Int = 0) {
        self.width = width; self.height = height; self.x = x; self.y = y; self.r = r; self.rx = rx; self.ry = ry
    }
}

public struct Binding: Codable, Equatable {
    public var behaviorId = 0
    public var param1: UInt32 = 0
    public var param2: UInt32 = 0
    public init(behaviorId: Int = 0, param1: UInt32 = 0, param2: UInt32 = 0) {
        self.behaviorId = behaviorId; self.param1 = param1; self.param2 = param2
    }
}

public struct Layer: Codable, Equatable {
    public var id = 0
    public var name = ""
    public var bindings: [Binding] = []
    public init(id: Int = 0, name: String = "", bindings: [Binding] = []) {
        self.id = id; self.name = name; self.bindings = bindings
    }
}

public struct KeymapData: Codable {
    public var savedAt = Date()
    public var keys: [KeyAttr] = []
    public var layers: [Layer] = []
    public var behaviors: [String: String] = [:]  // behavior id → 表示名
    /// 動作ごとの引数の種類（編集の窓で使う。v1.3.0 より前のキャッシュには無い）
    public var behaviorDetails: [BehaviorDetails]? = nil

    public init(keys: [KeyAttr] = [], layers: [Layer] = [], behaviors: [String: String] = [:],
                behaviorDetails: [BehaviorDetails]? = nil) {
        self.keys = keys; self.layers = layers; self.behaviors = behaviors; self.behaviorDetails = behaviorDetails
    }

    /// ~/Library/Application Support/LayerViewer/
    public static var supportDirectory: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LayerViewer", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    public static var cacheURL: URL { supportDirectory.appendingPathComponent("keymap.json") }

    public static func loadCache() -> KeymapData? {
        guard let data = try? Data(contentsOf: cacheURL) else { return nil }
        return try? JSONDecoder().decode(KeymapData.self, from: data)
    }

    public func saveCache() {
        if let data = try? JSONEncoder().encode(self) { try? data.write(to: Self.cacheURL) }
    }
}

// MARK: - protobuf（varint / length-delimited のみ）

struct ProtoField {
    let number: Int
    let varint: UInt64
    let bytes: Data
}

enum Proto {
    static func parse(_ data: Data) throws -> [ProtoField] {
        var out: [ProtoField] = []
        var i = data.startIndex
        func varint() throws -> UInt64 {
            var v: UInt64 = 0, shift: UInt64 = 0
            while true {
                guard i < data.endIndex else { throw StudioError.decode }
                let b = data[i]; i += 1
                v |= UInt64(b & 0x7f) << shift
                if b & 0x80 == 0 { return v }
                shift += 7
            }
        }
        while i < data.endIndex {
            let tag = try varint()
            let num = Int(tag >> 3)
            switch tag & 7 {
            case 0: out.append(ProtoField(number: num, varint: try varint(), bytes: Data()))
            case 2:
                let len = Int(try varint())
                guard i + len <= data.endIndex else { throw StudioError.decode }
                out.append(ProtoField(number: num, varint: 0, bytes: data[i..<i + len]))
                i += len
            case 5: i += 4
            case 1: i += 8
            default: throw StudioError.decode
            }
        }
        return out
    }

    static func packedVarints(_ data: Data) throws -> [UInt64] {
        // packed repeated は「varint の連続」なので、フィールド番号 1 の列として読む
        var out: [UInt64] = []
        var i = data.startIndex
        while i < data.endIndex {
            var v: UInt64 = 0, shift: UInt64 = 0
            while true {
                let b = data[i]; i += 1
                v |= UInt64(b & 0x7f) << shift
                if b & 0x80 == 0 { break }
                shift += 7
            }
            out.append(v)
        }
        return out
    }

    static func zigzag(_ v: UInt64) -> Int { Int(Int64(bitPattern: (v >> 1) ^ (0 &- (v & 1)))) }
    static func zigzagEncode(_ n: Int) -> UInt64 {
        let v = Int64(n)
        return UInt64(bitPattern: (v << 1) ^ (v >> 63))
    }

    static func varint(_ v: UInt64) -> [UInt8] {
        var v = v, out: [UInt8] = []
        repeat {
            var b = UInt8(v & 0x7f); v >>= 7
            if v != 0 { b |= 0x80 }
            out.append(b)
        } while v != 0
        return out
    }

    static func field(_ n: Int, varint v: UInt64) -> [UInt8] { varint(UInt64(n << 3)) + varint(v) }
    static func field(_ n: Int, bytes b: [UInt8]) -> [UInt8] { varint(UInt64(n << 3 | 2)) + varint(UInt64(b.count)) + b }
}

extension Array where Element == ProtoField {
    func first(_ n: Int) -> ProtoField? { first { $0.number == n } }
    func all(_ n: Int) -> [ProtoField] { filter { $0.number == n } }
}

public enum StudioError: LocalizedError, Equatable {
    case noPort, busy(String), timeout, decode, locked, rpc(String), io(String)
    public var errorDescription: String? {
        switch self {
        case .noPort: return "キーボードのシリアルポートが見つかりません（左手を USB 接続してください）"
        case .busy(let p): return "\(p) を開けません（ZMK Studio アプリを閉じてください）"
        case .timeout: return "キーボードから応答がありません"
        case .decode: return "応答を解釈できません"
        case .locked: return "Studio がロック中です（studio_unlock を押してください）"
        case .rpc(let m), .io(let m): return m
        }
    }
}

// MARK: - シリアル接続と RPC

public final class StudioClient {
    private let fd: Int32
    private var nextId: UInt64 = 1
    private var rx: [UInt8] = []
    /// 直前の応答のフレーム（エスケープを外したもの）。実機の応答を単体テストの入力に記録するため
    public private(set) var lastFrame: Data?
    public let path: String

    static let SOF: UInt8 = 0xAB, ESC: UInt8 = 0xAC, EOF: UInt8 = 0xAD

    init(path: String) throws {
        self.path = path
        fd = open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard fd >= 0 else { throw StudioError.busy(path) }
        var t = termios()
        tcgetattr(fd, &t)
        cfmakeraw(&t)
        t.c_cflag |= tcflag_t(CLOCAL | CREAD)
        tcsetattr(fd, TCSANOW, &t)
        tcflush(fd, TCIOFLUSH)
    }

    deinit { close(fd) }

    /// 送信するフレーム（SOF・ESC・EOF をエスケープする）
    static func frame(requestId: UInt64, subsystem: Int, _ body: [UInt8]) -> [UInt8] {
        let req = Proto.field(1, varint: requestId) + Proto.field(subsystem, bytes: body)
        var frame: [UInt8] = [SOF]
        for b in req {
            if b == SOF || b == ESC || b == EOF { frame.append(ESC) }
            frame.append(b)
        }
        frame.append(EOF)
        return frame
    }

    /// 受信したフレーム 1 つを解釈する。要求 id の応答でなければ nil（通知・別の応答）。
    /// 応答ならサブシステムの Response の中身を返す
    static func response(_ msg: Data, requestId: UInt64, subsystem: Int) throws -> [ProtoField]? {
        // Response { request_response = 1 | notification = 2 }
        guard let rr = try Proto.parse(msg).first(1) else { return nil }
        let fields = try Proto.parse(rr.bytes)
        guard fields.first(1)?.varint ?? 0 == requestId else { return nil }
        if let meta = fields.first(2) {
            // meta.Response { no_response = 1 | simple_error = 2 }
            let m = try Proto.parse(meta.bytes)
            if let e = m.first(2) {
                if e.varint == 1 { throw StudioError.locked }
                let names = ["一般的なエラー", "解錠が必要", "RPC が見つからない", "要求を解釈できない", "応答を組み立てられない"]
                throw StudioError.rpc("RPC エラー（\(Int(e.varint) < names.count ? names[Int(e.varint)] : "\(e.varint)")）")
            }
            throw StudioError.rpc("RPC エラー")
        }
        guard let sub = fields.first(subsystem) else { throw StudioError.decode }
        return try Proto.parse(sub.bytes)
    }

    /// サブシステム番号（3=core, 4=behaviors, 5=keymap）と、その Request の中身を送り、Response の中身を返す
    func call(subsystem: Int, _ body: [UInt8], timeout: Double = 2) throws -> [ProtoField] {
        let id = nextId; nextId += 1
        let frame = Self.frame(requestId: id, subsystem: subsystem, body)
        guard write(fd, frame, frame.count) == frame.count else { throw StudioError.io("キーボードへの送信に失敗しました") }

        let deadline = Date().addingTimeInterval(timeout)
        while true {
            while let msg = Self.takeFrame(&rx) {
                if let r = try Self.response(msg, requestId: id, subsystem: subsystem) {
                    lastFrame = msg
                    return r
                }
            }
            let remain = deadline.timeIntervalSinceNow
            guard remain > 0 else { throw StudioError.timeout }
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            if poll(&p, 1, Int32(remain * 1000)) > 0 {
                var buf = [UInt8](repeating: 0, count: 4096)
                let n = read(fd, &buf, buf.count)
                if n > 0 { rx += buf[0..<n] }
                else if n == 0 || (n < 0 && errno != EAGAIN && errno != EINTR) {
                    throw StudioError.io("シリアルポートが閉じられました（USB が外れた可能性）")
                }
            }
        }
    }

    /// 受信バッファから 1 フレーム取り出してエスケープを外す
    static func takeFrame(_ rx: inout [UInt8]) -> Data? {
        guard let start = rx.firstIndex(of: SOF) else { rx.removeAll(); return nil }
        var out: [UInt8] = []
        var i = start + 1
        while i < rx.count {
            let b = rx[i]
            if b == ESC {
                guard i + 1 < rx.count else { return nil }
                out.append(rx[i + 1]); i += 2; continue
            }
            if b == EOF {
                rx.removeSubrange(0...i)
                return Data(out)
            }
            if b == SOF { rx.removeSubrange(0..<i); return takeFrame(&rx) }
            out.append(b); i += 1
        }
        return nil
    }

    // MARK: 接続とキーマップ一式の取得

    /// キーボードのシリアルポートを探して開く（core.get_device_info で疎通確認）
    public static func connect() throws -> StudioClient {
        let ports = (try? FileManager.default.contentsOfDirectory(atPath: "/dev"))?
            .filter { $0.hasPrefix("cu.usbmodem") }.sorted().map { "/dev/" + $0 } ?? []
        guard !ports.isEmpty else { throw StudioError.noPort }
        var lastError: Error = StudioError.noPort
        for port in ports {
            do {
                let c = try StudioClient(path: port)
                _ = try c.call(subsystem: 3, Proto.field(1, varint: 1), timeout: 1)
                return c
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    public static func fetchKeymap() throws -> KeymapData { try connect().readKeymap() }

    /// 物理配列・キーマップ・動作の一覧（引数の種類を含む）を読む
    public func readKeymap() throws -> KeymapData {
        var km = KeymapData()

        // keymap.get_physical_layouts = 6 → PhysicalLayouts { active_layout_index = 1, layouts = 2 }
        let pl = try call(subsystem: 5, Proto.field(6, varint: 1))
        guard let pls = pl.first(6) else { throw StudioError.decode }
        let layouts = try Proto.parse(pls.bytes)
        let active = Int(layouts.first(1)?.varint ?? 0)
        let layoutList = layouts.all(2)
        guard active < layoutList.count else { throw StudioError.decode }
        for k in try Proto.parse(layoutList[active].bytes).all(2) {
            let f = try Proto.parse(k.bytes)
            func z(_ n: Int) -> Int { Proto.zigzag(f.first(n)?.varint ?? 0) }
            km.keys.append(KeyAttr(width: z(1), height: z(2), x: z(3), y: z(4), r: z(5), rx: z(6), ry: z(7)))
        }

        km.layers = try readLayers()

        var details: [BehaviorDetails] = []
        for id in try listBehaviors() {
            let d = try behaviorDetails(id: id)
            km.behaviors[String(id)] = d.name
            details.append(d)
        }
        km.behaviorDetails = details
        km.savedAt = Date()
        return km
    }

    /// keymap.get_keymap = 1 → Keymap { layers = 1 }
    public func readLayers() throws -> [Layer] {
        try StudioMessages.parseKeymap(call(subsystem: 5, StudioMessages.getKeymap))
    }

    /// behaviors.list_all_behaviors = 1 → { behaviors = 1 (packed) }
    public func listBehaviors() throws -> [Int] {
        try StudioMessages.parseBehaviorList(call(subsystem: 4, StudioMessages.listAllBehaviors))
    }

    /// behaviors.get_behavior_details = 2 { behavior_id = 1 } → { id = 1, display_name = 2, metadata = 3 }
    public func behaviorDetails(id: Int) throws -> BehaviorDetails {
        try StudioMessages.parseBehaviorDetails(call(subsystem: 4, StudioMessages.getBehaviorDetails(id: id)))
    }
}
