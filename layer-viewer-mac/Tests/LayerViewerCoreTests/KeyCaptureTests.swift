import XCTest
@testable import LayerViewerCore

/// 「キーを押して割り当て」の判定（押下・解放の列 → 候補）
final class KeyCaptureTests: XCTestCase {
    private func run(_ s: String) -> KeyCaptureOutcome? {
        var c = KeyCapture()
        return c.feed(KeyCapture.parseFeed(s)!)
    }

    private func key(_ s: String) -> HidKey? {
        if case .key(let k) = run(s) { return k }
        return nil
    }

    func testRightShiftAnd2() throws {
        let k = try XCTUnwrap(key("7:E5+ 7:1F+ 7:1F- 7:E5-"))
        XCTAssertEqual(k, HidKey(page: 7, id: 0x1F, mods: 0x20))
        XCTAssertEqual(k.param, 0x2007_001F)
        XCTAssertEqual(k.zmkExpression, "RS(N2)")
        XCTAssertEqual(k.comboDescription, "右 Shift＋N2")
        // 実際に入力される文字（既存の Labels）
        XCTAssertEqual(Labels.key(k.param, host: .us).main, "@")
        XCTAssertEqual(Labels.key(k.param, host: .jis).main, "\"")
    }

    func testPlainKeyConfirmsOnPress() {
        var c = KeyCapture()
        XCTAssertEqual(c.feed(page: 7, usage: 0x04, down: true), .key(HidKey(page: 7, id: 0x04)))
        // 確定後の入力は無視する
        XCTAssertNil(c.feed(page: 7, usage: 0x04, down: false))
        XCTAssertNil(c.feed(page: 7, usage: 0x05, down: true))
        XCTAssertEqual(c.outcome, .key(HidKey(page: 7, id: 0x04)))
    }

    func testSeveralModifiersBothSides() throws {
        let k = try XCTUnwrap(key("7:E0+ 7:E1+ 7:E7+ 7:04+"))
        XCTAssertEqual(k.mods, 0x01 | 0x02 | 0x80)
        XCTAssertEqual(k.zmkExpression, "LC(LS(RG(A)))")
    }

    func testOnlyHeldModifiersAreApplied() throws {
        // 左 Shift を押したまま、左 Ctrl を押して離してから A → 左 Shift だけ
        XCTAssertEqual(key("7:E1+ 7:E0+ 7:E0- 7:04+"), HidKey(page: 7, id: 0x04, mods: 0x02))
    }

    func testModifierAloneBecomesKey() {
        XCTAssertEqual(key("7:E1+ 7:E1-"), HidKey(page: 7, id: 0xE1))
        XCTAssertEqual(key("7:E1+ 7:E1-")?.zmkExpression, "LSHFT")
        XCTAssertEqual(key("7:E6+ 7:E6-")?.zmkExpression, "RALT")
    }

    func testSeveralModifiersAloneLastReleasedIsKey() {
        // 左 Ctrl → 左 Shift を押し、左 Shift → 左 Ctrl の順に離す: キーは左 Ctrl、修飾は左 Shift
        XCTAssertEqual(key("7:E0+ 7:E1+ 7:E1- 7:E0-"), HidKey(page: 7, id: 0xE0, mods: 0x02))
        // 離す順が逆なら逆
        XCTAssertEqual(key("7:E0+ 7:E1+ 7:E0- 7:E1-"), HidKey(page: 7, id: 0xE1, mods: 0x01))
        // 修飾を離しても、他の修飾が押されている間は決まらない
        var c = KeyCapture()
        XCTAssertNil(c.feed(KeyCapture.parseFeed("7:E3+ 7:E0+ 7:E0-")!))
        XCTAssertEqual(c.heldMods, 0x08)
    }

    func testEscapeCancelsOnlyWithoutModifiers() {
        XCTAssertEqual(run("7:29+"), .cancel)
        XCTAssertEqual(key("7:E1+ 7:29+"), HidKey(page: 7, id: 0x29, mods: 0x02))
        XCTAssertEqual(key("7:E1+ 7:29+")?.zmkExpression, "LS(ESC)")
    }

    func testReleasesNotSeenPressedAreIgnored() {
        // 待ち受けの前から押されていた Return・右 Shift の解放は無視し、その後の B で確定（修飾なし）
        XCTAssertEqual(key("7:28- 7:E5- 7:05+"), HidKey(page: 7, id: 0x05))
        var c = KeyCapture()
        XCTAssertNil(c.feed(page: 7, usage: 0xE5, down: false))
        XCTAssertNil(c.outcome)
    }

    func testInvalidUsagesAreIgnored() {
        var c = KeyCapture()
        XCTAssertNil(c.feed(page: 7, usage: 0x01, down: true))         // ErrorRollOver
        XCTAssertNil(c.feed(page: 7, usage: 0xFFFF_FFFF, down: true))  // キー無し
        XCTAssertNil(c.feed(page: 7, usage: 0xE8, down: true))         // 予約
        XCTAssertNil(c.feed(page: 1, usage: 0x30, down: true))         // Generic Desktop
        XCTAssertNil(c.feed(page: 0xFF, usage: 0x03, down: true))      // Apple の fn など
        XCTAssertNil(c.outcome)
        XCTAssertEqual(c.feed(page: 7, usage: 0x3A, down: true), .key(HidKey(page: 7, id: 0x3A)))  // F1
    }

    func testConsumerKeyWithModifier() throws {
        let k = try XCTUnwrap(key("7:E3+ C:E9+"))
        XCTAssertEqual(k, HidKey(page: 0x0C, id: 0xE9, mods: 0x08))
        XCTAssertEqual(k.zmkExpression, "LG(C_VOL_UP)")
        XCTAssertEqual(key("C:CD+")?.zmkExpression, "C_PP")
    }

    func testCandidateIsValidKeyPressParam() throws {
        // 候補は Key Press の param1 の検証（keyboard_max 255・consumer_max 4095）を通る
        let kp = BehaviorDetails(id: 8, name: "Key Press",
                                 sets: [ParamSet(param1: [ParamDesc(name: "Key", kind: .hidUsage(keyboardMax: 255, consumerMax: 4095))], param2: [])])
        for s in ["7:E5+ 7:1F+", "7:E1+ 7:E1-", "C:E9+", "7:E0+ 7:E1+ 7:E7+ 7:04+"] {
            let k = try XCTUnwrap(key(s))
            XCTAssertTrue(BindingRules.isValid(Binding(behaviorId: 8, param1: k.param), kp, layerIds: [0]), s)
        }
    }

    func testParseFeed() {
        XCTAssertNil(KeyCapture.parseFeed("7:E5"))
        XCTAssertNil(KeyCapture.parseFeed("x:1+"))
        XCTAssertEqual(KeyCapture.parseFeed("7:e5+,C:E9-")?.count, 2)
        XCTAssertEqual(KeyCapture.parseFeed("")?.count, 0)
    }
}
