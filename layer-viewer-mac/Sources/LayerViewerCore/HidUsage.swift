// キーの引数（HID usage＋修飾）の組み立てと分解、編集欄に出すキーの一覧。
// ZMK の値は「上位 8bit = 修飾（暗黙の修飾）, 次の 8bit = Usage Page, 下位 16bit = Usage ID」
// （zmk/include/dt-bindings/zmk/keys.h の APPLY_MODS・ZMK_HID_USAGE）。
import Foundation

public struct HidKey: Equatable, Hashable {
    public var page: UInt8   // 0x07 = キーボード, 0x0C = コンシューマ（メディア）
    public var id: UInt16
    public var mods: UInt8   // 修飾のビット（HidMods）

    public init(page: UInt8, id: UInt16, mods: UInt8 = 0) { self.page = page; self.id = id; self.mods = mods }
    public init(param: UInt32) {
        mods = UInt8(param >> 24); page = UInt8(param >> 16 & 0xff); id = UInt16(param & 0xffff)
    }
    public var param: UInt32 { UInt32(mods) << 24 | UInt32(page) << 16 | UInt32(id) }

    /// 修飾を外したキー
    public var base: HidKey { HidKey(page: page, id: id) }

    /// keymap ファイルでの書き方（例: 右 Shift＋2 → `RS(N2)`、Ctrl＋Shift＋a → `LC(LS(A))`）
    public var zmkExpression: String {
        var s = HidCatalog.entry(for: base)?.zmk ?? String(format: page == 0x0C ? "C:0x%02X" : "0x%02X", id)
        for m in HidMods.all.reversed() where mods & m.bit != 0 { s = "\(m.zmk)(\(s))" }
        return s
    }
}

public enum HidMods {
    /// ビット・表示名・keymap での関数名
    public static let all: [(bit: UInt8, name: String, zmk: String)] = [
        (0x01, "左 Ctrl", "LC"), (0x02, "左 Shift", "LS"), (0x04, "左 Option", "LA"), (0x08, "左 Command", "LG"),
        (0x10, "右 Ctrl", "RC"), (0x20, "右 Shift", "RS"), (0x40, "右 Option", "RA"), (0x80, "右 Command", "RG"),
    ]
}

public enum HidCategory: String, CaseIterable {
    case letter = "文字", digit = "数字", symbol = "記号", modifier = "修飾", function = "ファンクション"
    case navigation = "移動・編集", media = "メディア", japanese = "日本語", keypad = "テンキー"
}

public struct HidEntry: Equatable {
    public var category: HidCategory
    public var key: HidKey
    public var zmk: String
}

public enum HidCatalog {
    public static let entries: [HidEntry] = {
        var e: [HidEntry] = []
        func add(_ c: HidCategory, _ page: UInt8, _ id: Int, _ zmk: String) {
            e.append(HidEntry(category: c, key: HidKey(page: page, id: UInt16(id)), zmk: zmk))
        }
        for i in 0..<26 { add(.letter, 0x07, 0x04 + i, String(UnicodeScalar(UInt8(65 + i)))) }
        for i in 0..<9 { add(.digit, 0x07, 0x1E + i, "N\(i + 1)") }
        add(.digit, 0x07, 0x27, "N0")
        for (id, n) in [(0x2D, "MINUS"), (0x2E, "EQUAL"), (0x2F, "LBKT"), (0x30, "RBKT"), (0x31, "BSLH"),
                        (0x32, "NON_US_HASH"), (0x33, "SEMI"), (0x34, "SQT"), (0x35, "GRAVE"), (0x36, "COMMA"),
                        (0x37, "DOT"), (0x38, "FSLH"), (0x64, "NON_US_BSLH")] { add(.symbol, 0x07, id, n) }
        for (id, n) in [(0xE0, "LCTRL"), (0xE1, "LSHFT"), (0xE2, "LALT"), (0xE3, "LGUI"),
                        (0xE4, "RCTRL"), (0xE5, "RSHFT"), (0xE6, "RALT"), (0xE7, "RGUI")] { add(.modifier, 0x07, id, n) }
        for i in 0..<12 { add(.function, 0x07, 0x3A + i, "F\(i + 1)") }
        for i in 0..<12 { add(.function, 0x07, 0x68 + i, "F\(i + 13)") }
        for (id, n) in [(0x28, "RET"), (0x29, "ESC"), (0x2A, "BSPC"), (0x2B, "TAB"), (0x2C, "SPACE"), (0x39, "CAPS"),
                        (0x4F, "RIGHT"), (0x50, "LEFT"), (0x51, "DOWN"), (0x52, "UP"), (0x4A, "HOME"), (0x4D, "END"),
                        (0x4B, "PG_UP"), (0x4E, "PG_DN"), (0x49, "INS"), (0x4C, "DEL"), (0x46, "PSCRN"),
                        (0x47, "SLCK"), (0x48, "PAUSE_BREAK"), (0x65, "K_APP")] { add(.navigation, 0x07, id, n) }
        for (id, n) in [(0xE2, "C_MUTE"), (0xE9, "C_VOL_UP"), (0xEA, "C_VOL_DN"), (0xCD, "C_PP"), (0xB5, "C_NEXT"),
                        (0xB6, "C_PREV"), (0xB7, "C_STOP"), (0xB8, "C_EJECT"), (0x6F, "C_BRI_UP"), (0x70, "C_BRI_DN")] {
            add(.media, 0x0C, id, n)
        }
        for (id, n) in [(0x7F, "K_MUTE"), (0x80, "K_VOL_UP"), (0x81, "K_VOL_DN")] { add(.media, 0x07, id, n) }
        for (id, n) in [(0x90, "LANG1"), (0x91, "LANG2"), (0x8A, "INT_HENKAN"), (0x8B, "INT_MUHENKAN"),
                        (0x88, "INT_KATAKANAHIRAGANA"), (0x87, "INT_RO"), (0x89, "INT_YEN")] {
            add(.japanese, 0x07, id, n)
        }
        add(.keypad, 0x07, 0x53, "KP_NUM")
        for i in 0..<9 { add(.keypad, 0x07, 0x59 + i, "KP_N\(i + 1)") }
        for (id, n) in [(0x62, "KP_N0"), (0x63, "KP_DOT"), (0x54, "KP_SLASH"), (0x55, "KP_MULTIPLY"),
                        (0x56, "KP_MINUS"), (0x57, "KP_PLUS"), (0x58, "KP_ENTER"), (0x67, "KP_EQUAL")] {
            add(.keypad, 0x07, id, n)
        }
        return e
    }()

    private static let byKey: [HidKey: HidEntry] = Dictionary(entries.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })

    public static func entry(for key: HidKey) -> HidEntry? { byKey[key.base] }

    /// 分類の中のキー（キーボードが受け付ける usage の上限で絞る）
    public static func entries(in c: HidCategory, keyboardMax: UInt32 = 0xFF, consumerMax: UInt32 = 0xFFF) -> [HidEntry] {
        entries.filter {
            $0.category == c && UInt32($0.key.id) <= ($0.key.page == 0x0C ? consumerMax : keyboardMax)
        }
    }
}
