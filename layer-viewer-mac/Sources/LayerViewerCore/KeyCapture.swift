// 「キーを押して割り当て」の判定（S5。PLAN §8.10）。HID の押下・解放の列から、割り当ての候補（キー＋修飾）を決める。
//   - 修飾でないキーを押した瞬間に確定する。そのとき押されている修飾を、左右の区別つきで全部付ける
//   - 修飾だけを押して全部離したら、最後に離した修飾をキー、その間に押した他の修飾を修飾にする（例: 左 Shift だけ → LSHFT）
//   - 修飾なしの Esc は取り消し（修飾つきの Esc は候補。Esc 単独を割り当てるには一覧から選ぶ。§9.1 Q12）
//   - 待ち受けを始める前から押されていたキー（押下を見ていないキー）の解放は無視する
// 入力は HID usage そのもの（macOS のキー配列・IME を通さない）。画面・OS の機能には依存しない。
import Foundation

public enum KeyCaptureOutcome: Equatable {
    case key(HidKey)
    case cancel
}

public struct KeyCapture: Equatable {
    /// いま押されている修飾（HidMods のビット）
    public private(set) var heldMods: UInt8 = 0
    /// 修飾を全部離すまでの間に押した修飾
    private var seenMods: UInt8 = 0
    /// 確定した結果（確定後の入力は無視する）
    public private(set) var outcome: KeyCaptureOutcome?

    public init() {}

    public static let keyboardPage: UInt32 = 0x07, consumerPage: UInt32 = 0x0C
    static let escape: UInt32 = 0x29

    /// 修飾キー（0xE0〜0xE7）なら HidMods のビット（左 Ctrl 0x01 … 右 Command 0x80）
    public static func modifierBit(page: UInt32, usage: UInt32) -> UInt8? {
        guard page == keyboardPage, (0xE0...0xE7).contains(usage) else { return nil }
        return UInt8(1) << UInt8(usage - 0xE0)
    }

    /// 候補にできるキーか（キーボードの 0x04〜0xE7、コンシューマの 0x001〜0xFFF。0x01〜0x03 のエラーや「キー無し」は除く）
    public static func accepts(page: UInt32, usage: UInt32) -> Bool {
        switch page {
        case keyboardPage: return (0x04...0xE7).contains(usage)
        case consumerPage: return (0x001...0xFFF).contains(usage)
        default: return false
        }
    }

    /// 押下・解放を1つ渡す。候補が決まったらその結果を返す（以後は nil）
    @discardableResult
    public mutating func feed(page: UInt32, usage: UInt32, down: Bool) -> KeyCaptureOutcome? {
        guard outcome == nil, Self.accepts(page: page, usage: usage) else { return nil }
        if let bit = Self.modifierBit(page: page, usage: usage) {
            if down {
                heldMods |= bit
                seenMods |= bit
                return nil
            }
            guard heldMods & bit != 0 else { return nil }  // 押下を見ていない修飾
            heldMods &= ~bit
            guard heldMods == 0 else { return nil }
            // 修飾だけで終わった: 最後に離した修飾がキー、残りは修飾
            let result = KeyCaptureOutcome.key(HidKey(page: 0x07, id: UInt16(usage), mods: seenMods & ~bit))
            outcome = result
            return result
        }
        guard down else { return nil }  // 修飾でないキーの解放は使わない（押下で確定済み、または始める前からの押下）
        let result: KeyCaptureOutcome
        if page == Self.keyboardPage && usage == Self.escape && heldMods == 0 {
            result = .cancel
        } else {
            result = .key(HidKey(page: UInt8(page), id: UInt16(usage), mods: heldMods))
        }
        outcome = result
        return result
    }

    /// 押下・解放の列をまとめて渡す（試験・擬似の入力用）。確定した結果を返す
    public mutating func feed(_ events: [(page: UInt32, usage: UInt32, down: Bool)]) -> KeyCaptureOutcome? {
        for e in events { feed(page: e.page, usage: e.usage, down: e.down) }
        return outcome
    }

    /// 擬似の入力の書き方（環境変数 LAYERVIEWER_CAPTURE_FEED 等）を読む。
    /// 例: "7:E5+ 7:1F+ 7:1F- 7:E5-"（ページ:usage を 16 進で、+ が押下、- が解放。空白かカンマ区切り）
    public static func parseFeed(_ s: String) -> [(page: UInt32, usage: UInt32, down: Bool)]? {
        var out: [(page: UInt32, usage: UInt32, down: Bool)] = []
        for tok in s.split(whereSeparator: { $0 == " " || $0 == "," }) {
            guard let last = tok.last, last == "+" || last == "-" else { return nil }
            let parts = tok.dropLast().split(separator: ":")
            guard parts.count == 2, let p = UInt32(parts[0], radix: 16), let u = UInt32(parts[1], radix: 16) else { return nil }
            out.append((p, u, last == "+"))
        }
        return out
    }
}

public extension HidKey {
    /// 人が読む組み合わせ（例: 「右 Shift＋N2」「左 Ctrl＋左 Shift＋A」）
    var comboDescription: String {
        let names = HidMods.all.filter { mods & $0.bit != 0 }.map(\.name)
        return (names + [base.zmkExpression]).joined(separator: "＋")
    }
}
