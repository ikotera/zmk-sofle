import XCTest
@testable import LayerViewerCore

/// 実機（左手を USB 接続）での往復。普段の `swift test` では飛ばす。
///   LAYERVIEWER_DEVICE_TEST=1 swift test --filter DeviceTests
/// 普段使わないレイヤー M4 の位置 1（&trans）を RAM だけで &kp F24 に変え、読み直して一致を確かめてから破棄し、
/// 元に戻ったことと未保存の変更が無いことを確かめる。save_changes は送らない。
/// LAYERVIEWER_DEVICE_DUMP=<ファイル> を付けると、応答のフレームを 16 進で書き出す（単体テストの入力に使う）
final class DeviceTests: XCTestCase {
    /// 読み出しだけ。LAYERVIEWER_DEVICE_KEYMAP=<ファイル> に、動作の引数の種類を含むキーマップを書き出す（画面の確認用）
    func testReadKeymapDump() throws {
        let env = ProcessInfo.processInfo.environment
        let path = env["LAYERVIEWER_DEVICE_KEYMAP"] ?? ""
        try XCTSkipIf(env["LAYERVIEWER_DEVICE_TEST"] != "1" || path.isEmpty, "LAYERVIEWER_DEVICE_TEST=1 と LAYERVIEWER_DEVICE_KEYMAP のときだけ")
        let km = try StudioClient.fetchKeymap()
        XCTAssertEqual(km.behaviorDetails?.count, km.behaviors.count)
        XCTAssertFalse(km.layers.isEmpty)
        try JSONEncoder().encode(km).write(to: URL(fileURLWithPath: path))
    }

    func testSetReadDiscardRoundTrip() throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["LAYERVIEWER_DEVICE_TEST"] == "1", "実機の往復は LAYERVIEWER_DEVICE_TEST=1 のときだけ")
        let c = try StudioClient.connect()
        var frames: [String: String] = [:]
        func note(_ k: String) { frames[k] = c.lastFrame?.map { String(format: "%02x", $0) }.joined() }

        XCTAssertFalse(try c.hasUnsavedChanges(), "始める前に未保存の変更がある（他で編集中）。中止")
        note("check_unsaved_false")
        guard try !c.hasUnsavedChanges() else { return }

        var names: [String: Int] = [:]
        for id in try c.listBehaviors() { names[try c.behaviorDetails(id: id).name] = id }
        let kp = try XCTUnwrap(names["Key Press"]), trans = try XCTUnwrap(names["Transparent"])
        let mo = try XCTUnwrap(names["Momentary Layer"])

        let before = try c.readLayers()
        let m4 = try XCTUnwrap(before.first { $0.name == "M4" })
        let pos = 1
        XCTAssertEqual(m4.bindings[pos].behaviorId, trans, "M4 の位置 1 が &trans でない。中止")
        guard m4.bindings[pos].behaviorId == trans else { return }

        var touched = false
        defer {
            // 途中で失敗しても必ず破棄する（RAM だけの変更なので、キーボードの再起動でも戻る）
            if touched { try? c.discardChanges() }
        }

        // 1 回目: &kp F24 を割り当て → 読み直して一致
        let f24 = Binding(behaviorId: kp, param1: HidKey(page: 0x07, id: 0x73).param)
        touched = true
        try c.setLayerBinding(layerId: m4.id, position: pos, binding: f24)
        note("set_layer_binding_ok")
        let changed = try c.readLayers()
        XCTAssertEqual(changed.first { $0.id == m4.id }?.bindings[pos], f24)
        XCTAssertTrue(try c.hasUnsavedChanges())
        note("check_unsaved_true")

        // 2 回目: 無いレイヤーへの MO はキーボードが拒否する（RAM も変わらない）
        XCTAssertThrowsError(try c.setLayerBinding(layerId: m4.id, position: pos, binding: Binding(behaviorId: mo, param1: 99)))
        note("set_layer_binding_invalid")
        XCTAssertEqual(try c.readLayers().first { $0.id == m4.id }?.bindings[pos], f24)

        // 破棄 → 元の値、未保存の変更なし
        try c.discardChanges()
        note("discard_ok")
        touched = false
        XCTAssertEqual(try c.readLayers(), before)
        XCTAssertFalse(try c.hasUnsavedChanges())

        if let path = env["LAYERVIEWER_DEVICE_DUMP"] {
            let data = try JSONSerialization.data(withJSONObject: frames, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: URL(fileURLWithPath: path))
        }
        print("実機の往復: レイヤー \(m4.name)（id \(m4.id)）位置 \(pos): \(m4.bindings[pos]) → \(f24) → 破棄 → \(before.first { $0.id == m4.id }!.bindings[pos])")
    }
}
