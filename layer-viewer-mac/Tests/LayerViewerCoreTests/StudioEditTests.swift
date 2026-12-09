import XCTest
@testable import LayerViewerCore

/// 実機で記録した応答（Fixtures）で、書き込みの RPC の組み立てと解釈を確かめる
final class StudioEditRPCTests: XCTestCase {
    private func resp(_ hex: String, id: UInt64, sub: Int) throws -> [ProtoField] {
        try XCTUnwrap(StudioClient.response(Fixtures.data(hex), requestId: id, subsystem: sub))
    }

    func testSetLayerBindingRequestBytes() {
        // layer_id 4, key_position 1, binding { behavior_id 8 (zigzag 16), param1 0x070073 (F24) }
        let body = StudioMessages.setLayerBinding(layerId: 4, position: 1,
                                                  binding: Binding(behaviorId: 8, param1: 0x0007_0073))
        XCTAssertEqual(body, [0x12, 0x0E, 0x08, 0x04, 0x10, 0x01, 0x1A, 0x08,
                              0x08, 0x10, 0x10, 0xF3, 0x80, 0x1C, 0x18, 0x00])
        // 解釈し直すと同じ値
        let f = try! Proto.parse(Data(body)).first(2)!
        let inner = try! Proto.parse(f.bytes)
        XCTAssertEqual(try! StudioMessages.parseBinding(inner.first(3)!.bytes), Binding(behaviorId: 8, param1: 0x0007_0073))
    }

    func testNegativeBehaviorIdUsesZigzag() throws {
        XCTAssertEqual(Proto.zigzagEncode(-1), 1)
        XCTAssertEqual(Proto.zigzagEncode(8), 16)
        XCTAssertEqual(Proto.zigzag(Proto.zigzagEncode(-300)), -300)
    }

    func testFrameEscapesControlBytes() {
        // 0xAB（SOF）を含む本体はエスケープされ、受信側で元に戻る
        var frame = StudioClient.frame(requestId: 0xAB, subsystem: 5, [0xAD])
        XCTAssertEqual(frame.first, 0xAB)
        XCTAssertEqual(frame.last, 0xAD)
        XCTAssertTrue(frame.contains(0xAC))
        let msg = StudioClient.takeFrame(&frame)
        XCTAssertEqual(msg.map { [UInt8]($0) }, [0x08, 0xAB, 0x01, 0x2A, 0x01, 0xAD])
        XCTAssertTrue(frame.isEmpty)
    }

    func testRecordedWriteResponses() throws {
        XCTAssertEqual(try StudioMessages.parseSetLayerBinding(resp(Fixtures.setLayerBindingOk, id: 34, sub: 5)), .ok)
        XCTAssertEqual(try StudioMessages.parseSetLayerBinding(resp(Fixtures.setLayerBindingInvalid, id: 37, sub: 5)),
                       .invalidParameters)
        XCTAssertFalse(try StudioMessages.parseBool(resp(Fixtures.checkUnsavedFalse, id: 2, sub: 5), field: 3))
        XCTAssertTrue(try StudioMessages.parseBool(resp(Fixtures.checkUnsavedTrue, id: 36, sub: 5), field: 3))
        XCTAssertTrue(try StudioMessages.parseBool(resp(Fixtures.discardOk, id: 39, sub: 5), field: 5))
    }

    func testOtherRequestIdIsSkipped() throws {
        XCTAssertNil(try StudioClient.response(Fixtures.data(Fixtures.setLayerBindingOk), requestId: 35, subsystem: 5))
    }

    func testSaveChangesResponse() throws {
        // SaveChangesResponse { ok = true } / { err = NO_SPACE }
        let ok = Proto.field(4, bytes: Proto.field(1, varint: 1))
        XCTAssertNoThrow(try StudioMessages.parseSaveChanges(Proto.parse(Data(ok))))
        let err = Proto.field(4, bytes: Proto.field(2, varint: 3))
        XCTAssertThrowsError(try StudioMessages.parseSaveChanges(Proto.parse(Data(err))))
    }

    func testMetaErrorThrows() {
        // RequestResponse { request_id 5, meta { simple_error = RPC_NOT_FOUND } }
        let rr = Proto.field(1, varint: 5) + Proto.field(2, bytes: Proto.field(2, varint: 2))
        let msg = Data(Proto.field(1, bytes: rr))
        XCTAssertThrowsError(try StudioClient.response(msg, requestId: 5, subsystem: 5))
    }

    func testRecordedKeymap() throws {
        let layers = try StudioMessages.parseKeymap(resp(Fixtures.getKeymap, id: 3, sub: 5))
        XCTAssertEqual(layers.map(\.name), ["M0", "M1", "M2", "M3", "M4"])
        XCTAssertEqual(layers.map(\.id), [0, 1, 2, 3, 4])
        XCTAssertTrue(layers.allSatisfy { $0.bindings.count == 64 })
        XCTAssertEqual(layers[4].bindings[1], Binding(behaviorId: 13))  // M4 の位置 1 は &trans（往復に使ったキー）
        XCTAssertEqual(layers[2].bindings[3].param1, 0x8007_0052)        // 右 Command＋↑（修飾が上位 8bit に入る）
    }

    func testRecordedBehaviorList() throws {
        let ids = try StudioMessages.parseBehaviorList(resp(Fixtures.listAllBehaviors, id: 4, sub: 4))
        XCTAssertEqual(ids.count, 28)
        XCTAssertTrue(ids.contains(8) && ids.contains(13))
    }

    func testRecordedBehaviorDetails() throws {
        let kp = try StudioMessages.parseBehaviorDetails(resp(Fixtures.detailsKeyPress, id: 12, sub: 4))
        XCTAssertEqual(kp, BehaviorDetails(id: 8, name: "Key Press", sets: [
            ParamSet(param1: [ParamDesc(name: "Key", kind: .hidUsage(keyboardMax: 255, consumerMax: 4095))])]))

        let lt = try StudioMessages.parseBehaviorDetails(resp(Fixtures.detailsLayerTap, id: 17, sub: 4))
        XCTAssertEqual(lt.sets.first?.param1, [ParamDesc(name: "Layer", kind: .layerId)])
        XCTAssertEqual(lt.sets.first?.param2.first?.kind, .hidUsage(keyboardMax: 255, consumerMax: 4095))

        let bt = try StudioMessages.parseBehaviorDetails(resp(Fixtures.detailsBluetooth, id: 29, sub: 4))
        XCTAssertEqual(bt.name, "Bluetooth")
        XCTAssertEqual(bt.sets.count, 2)
        XCTAssertEqual(bt.sets[0].param1.last, ParamDesc(name: "Clear Selected Profile", kind: .constant(0)))  // 0 も送られる
        XCTAssertEqual(bt.sets[1].param2, [ParamDesc(name: "Profile", kind: .range(min: 0, max: 5))])

        let mm = try StudioMessages.parseBehaviorDetails(resp(Fixtures.detailsMouseMove, id: 6, sub: 4))
        XCTAssertEqual(mm, BehaviorDetails(id: 2, name: "mouse_move"))
        XCTAssertEqual(try StudioMessages.parseBehaviorDetails(resp(Fixtures.detailsNone, id: 8, sub: 4)).name, "None")
    }
}

final class BindingRulesTests: XCTestCase {
    private func bt() throws -> BehaviorDetails {
        try StudioMessages.parseBehaviorDetails(XCTUnwrap(StudioClient.response(
            Fixtures.data(Fixtures.detailsBluetooth), requestId: 29, subsystem: 4)))
    }
    private let kp = BehaviorDetails(id: 8, name: "Key Press", sets: [
        ParamSet(param1: [ParamDesc(name: "Key", kind: .hidUsage(keyboardMax: 255, consumerMax: 4095))])])
    private let lt = BehaviorDetails(id: 23, name: "Layer-Tap", sets: [
        ParamSet(param1: [ParamDesc(name: "Layer", kind: .layerId)],
                 param2: [ParamDesc(name: "Key", kind: .hidUsage(keyboardMax: 255, consumerMax: 4095))])])
    private let layerIds = [0, 1, 2, 3, 4]

    func testParam2DependsOnParam1() throws {
        let d = try bt()
        XCTAssertEqual(BindingRules.param1Descs(d).count, 6)
        XCTAssertEqual(BindingRules.param2Descs(d, param1: 1, layerIds: layerIds), [])  // Next Profile
        XCTAssertEqual(BindingRules.editor(BindingRules.param2Descs(d, param1: 3, layerIds: layerIds)),
                       .range(min: 0, max: 5))                                           // Select Profile
        if case let .choices(c) = BindingRules.editor(BindingRules.param1Descs(d)) {
            XCTAssertEqual(c.map(\.value), [1, 2, 4, 0, 3, 5])
        } else { XCTFail() }
    }

    func testValidation() throws {
        let d = try bt()
        XCTAssertTrue(BindingRules.isValid(Binding(behaviorId: 14, param1: 3, param2: 2), d, layerIds: layerIds))
        XCTAssertFalse(BindingRules.isValid(Binding(behaviorId: 14, param1: 3, param2: 9), d, layerIds: layerIds))
        XCTAssertFalse(BindingRules.isValid(Binding(behaviorId: 14, param1: 1, param2: 2), d, layerIds: layerIds))
        XCTAssertFalse(BindingRules.isValid(Binding(behaviorId: 14, param1: 7), d, layerIds: layerIds))
        XCTAssertTrue(BindingRules.isValid(Binding(behaviorId: 23, param1: 2, param2: 0x0007_0004), lt, layerIds: layerIds))
        XCTAssertFalse(BindingRules.isValid(Binding(behaviorId: 23, param1: 9, param2: 0x0007_0004), lt, layerIds: layerIds))
        // 修飾付きのキーも有効（上位 8bit は usage の上限と比べない）
        XCTAssertTrue(BindingRules.isValid(Binding(behaviorId: 8, param1: 0x2007_001F), kp, layerIds: layerIds))
        XCTAssertTrue(BindingRules.isValid(Binding(behaviorId: 8, param1: 0x000C_00E9), kp, layerIds: layerIds))
        XCTAssertFalse(BindingRules.isValid(Binding(behaviorId: 8, param1: 0x0001_0001), kp, layerIds: layerIds))
        // 引数の情報が無い動作は検証しない（キーボードが判断する）
        XCTAssertTrue(BindingRules.isValid(Binding(behaviorId: 2, param1: 5), BehaviorDetails(id: 2, name: "mouse_move"),
                                           layerIds: layerIds))
    }

    func testDefaultBindingWhenBehaviorChanges() throws {
        XCTAssertEqual(BindingRules.defaultBinding(kp, layerIds: layerIds), Binding(behaviorId: 8, param1: 0x0007_0004))
        XCTAssertEqual(BindingRules.defaultBinding(lt, layerIds: layerIds), Binding(behaviorId: 23, param1: 0, param2: 0x0007_0004))
        XCTAssertEqual(BindingRules.defaultBinding(try bt(), layerIds: layerIds), Binding(behaviorId: 14, param1: 1))
        XCTAssertEqual(BindingRules.editor([]), ParamEditor.none)
        XCTAssertEqual(BindingRules.editor(lt.sets[0].param1), .layer)
    }
}

final class HidKeyTests: XCTestCase {
    func testParamRoundTrip() {
        let k = HidKey(param: 0x2007_001F)  // RS(N2)
        XCTAssertEqual(k, HidKey(page: 0x07, id: 0x1F, mods: 0x20))
        XCTAssertEqual(k.param, 0x2007_001F)
        XCTAssertEqual(k.zmkExpression, "RS(N2)")
        XCTAssertEqual(HidKey(page: 0x07, id: 0x04, mods: 0x03).zmkExpression, "LC(LS(A))")
        XCTAssertEqual(HidKey(page: 0x0C, id: 0xE9).zmkExpression, "C_VOL_UP")
        XCTAssertEqual(HidKey(page: 0x07, id: 0xA5).zmkExpression, "0xA5")
    }

    func testCatalog() {
        XCTAssertEqual(HidCatalog.entries(in: .letter).count, 26)
        XCTAssertEqual(HidCatalog.entries(in: .function).count, 24)
        XCTAssertEqual(HidCatalog.entry(for: HidKey(param: 0x8007_0052))?.category, .navigation)  // 修飾を外して探す
        XCTAssertEqual(HidCatalog.entries(in: .media, consumerMax: 0).map(\.key.page), [0x07, 0x07, 0x07])
        // 同じキーが二つの分類に入っていない
        XCTAssertEqual(Set(HidCatalog.entries.map(\.key)).count, HidCatalog.entries.count)
    }
}

final class EditSessionTests: XCTestCase {
    private let a = Binding(behaviorId: 8, param1: 0x0007_0004), b = Binding(behaviorId: 8, param1: 0x0007_0005)
    private let t = Binding(behaviorId: 13)

    private func layers(_ x: Binding) -> [Layer] {
        [Layer(id: 0, name: "M0", bindings: [a, b]), Layer(id: 4, name: "M4", bindings: [t, x])]
    }

    func testChangesAreDiffAgainstSaved() {
        var s = EditSession(layers: layers(t))
        XCTAssertTrue(s.changes.isEmpty)
        s.update(current: layers(a))
        XCTAssertEqual(s.changes, [EditChange(layerId: 4, layerName: "M4", position: 1, before: t, after: a)])
        XCTAssertTrue(s.isChanged(layerId: 4, position: 1))
        XCTAssertFalse(s.isChanged(layerId: 0, position: 1))
        s.update(current: layers(t))   // 元の値に戻したら変更なし
        XCTAssertTrue(s.changes.isEmpty)
        s.update(current: layers(b))
        s.markSaved()
        XCTAssertTrue(s.changes.isEmpty)
        XCTAssertEqual(s.binding(layerId: 4, position: 1), b)
        s.reset(layers(t))
        XCTAssertEqual(s.saved, s.current)
    }

    func testJournalLinesAndUndoCandidate() throws {
        let date = Date(timeIntervalSince1970: 1_765_263_600)
        var recs = EditJournal.records([EditChange(layerId: 4, layerName: "M4", position: 1, before: t, after: a)], date: date)
        XCTAssertEqual(recs.count, 1)
        XCTAssertNil(recs[0].revertOf)
        let line = EditJournal.line(recs[0])
        XCTAssertFalse(line.contains("\n"))
        XCTAssertEqual(EditJournal.parse(line + "\n壊れた行\n"), recs)  // 読めない行は飛ばす

        recs += EditJournal.records([EditChange(layerId: 0, layerName: "M0", position: 0, before: a, after: b)], date: date)
        XCTAssertEqual(EditJournal.undoCandidate(recs)?.position, 0)  // 新しい方から
        // 位置 0 を戻した（revertOf 付きで保存）→ 次の候補は位置 1。戻した行自体は対象にしない
        let revert = EditJournal.records([EditChange(layerId: 0, layerName: "M0", position: 0, before: b, after: a)], date: date,
                                         reverts: [EditJournal.key(layerId: 0, position: 0): recs[1].id])
        recs += revert
        XCTAssertEqual(EditJournal.undoCandidate(recs)?.id, recs[0].id)
        XCTAssertNil(EditJournal.undoCandidate([]))
    }

    func testJournalAppend() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("edits-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        let r = EditJournal.records([EditChange(layerId: 4, layerName: "M4", position: 1, before: t, after: a)], date: Date())
        try EditJournal.append(r, to: url)
        try EditJournal.append(r, to: url)
        XCTAssertEqual(EditJournal.load(url).count, 2)
    }

    func testBackupFileName() {
        var c = DateComponents()
        c.year = 2026; c.month = 12; c.day = 9; c.hour = 7; c.minute = 5; c.second = 3
        let d = Calendar.current.date(from: c)!
        XCTAssertEqual(KeymapBackup.fileName(d), "keymap-backup-20261209-070503.json")
    }

    func testOldCacheWithoutDetailsStillDecodes() throws {
        let old = #"{"savedAt":0,"keys":[],"layers":[],"behaviors":{"8":"Key Press"}}"#
        let km = try JSONDecoder().decode(KeymapData.self, from: Data(old.utf8))
        XCTAssertNil(km.behaviorDetails)
        XCTAssertEqual(km.behaviors["8"], "Key Press")
    }
}

final class KeyGeometryTests: XCTestCase {
    func testHitTestWithRotation() {
        let keys = [KeyAttr(x: 0, y: 0), KeyAttr(x: 100, y: 0),
                    KeyAttr(x: 0, y: 200, r: 9000, rx: 0, ry: 200)]  // 位置 2 は左上を中心に 90 度回転
        XCTAssertEqual(KeyGeometry.keyIndex(atX: 0.5, y: 0.5, keys: keys), 0)
        XCTAssertEqual(KeyGeometry.keyIndex(atX: 1.5, y: 0.5, keys: keys), 1)
        XCTAssertNil(KeyGeometry.keyIndex(atX: 3, y: 0.5, keys: keys))
        // 90 度回すと (0..1, 2..3) は (-1..0, 2..3) に移る
        XCTAssertEqual(KeyGeometry.keyIndex(atX: -0.5, y: 2.5, keys: keys), 2)
        XCTAssertNil(KeyGeometry.keyIndex(atX: 0.5, y: 2.5, keys: keys))
    }
}
