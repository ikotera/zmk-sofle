import XCTest
@testable import LayerViewerCore

/// 複数のキーの選択と一括の割り当て・元に戻す（S6。PLAN §8.11）
final class KeySelectionTests: XCTestCase {
    func testClickAndShiftClick() {
        var s = KeySelection()
        XCTAssertTrue(s.isEmpty)
        s.click(5, extend: false)
        XCTAssertEqual(s.positions, [5])
        XCTAssertEqual(s.single, 5)
        s.click(2, extend: true)          // Shift＋クリックで足す（位置の昇順）
        s.click(9, extend: true)
        XCTAssertEqual(s.positions, [2, 5, 9])
        XCTAssertNil(s.single)
        s.click(5, extend: true)          // 選択済みを Shift＋クリックで外す
        XCTAssertEqual(s.positions, [2, 9])
        s.click(7, extend: false)         // 修飾なしのクリックはそのキーだけ
        XCTAssertEqual(s.positions, [7])
        s.click(7, extend: true)          // 最後の 1 キーも外せる
        XCTAssertTrue(s.isEmpty)
        s.click(3, extend: true)          // 空から Shift＋クリックでも足せる
        XCTAssertEqual(s.positions, [3])
    }

    func testClearAndClamp() {
        var s = KeySelection([60, 1, 1, 30])
        XCTAssertEqual(s.positions, [1, 30, 60])  // 重複を除き昇順
        s.clamp(count: 59)
        XCTAssertEqual(s.positions, [1, 30])
        s.clear()
        XCTAssertTrue(s.isEmpty)
    }

    func testCommonValue() {
        let a = Binding(behaviorId: 8, param1: 4), b = Binding(behaviorId: 8, param1: 5)
        XCTAssertEqual(KeySelection.common([a, a, a]), a)
        XCTAssertNil(KeySelection.common([a, b]))   // 「（複数の値）」
        XCTAssertNil(KeySelection.common([]))
        XCTAssertNil(KeySelection.common([a, Binding(behaviorId: 8, param1: 4, param2: 1)]))  // param2 も比べる
    }

    func testDescribe() {
        XCTAssertEqual(KeySelection.describe([1, 2]), "位置 1, 2")
        XCTAssertEqual(KeySelection.describe(Array(0..<10), limit: 3), "位置 0, 1, 2 ほか 7 キー")
    }
}

final class BulkAssignTests: XCTestCase {
    private let t = Binding(behaviorId: 13), f24 = Binding(behaviorId: 8, param1: 0x0007_0073)

    func testPlanSortsAndSkipsUnchanged() {
        let cur: [Int: Binding] = [1: t, 2: f24, 5: t]
        let p = BulkAssign.plan(layerId: 4, positions: [5, 1, 2], binding: f24) { cur[$0] }
        XCTAssertEqual(p.send.map(\.position), [1, 5])   // 位置の昇順、同じ値の位置 2 は送らない
        XCTAssertEqual(p.unchanged, [2])
        XCTAssertTrue(p.send.allSatisfy { $0.layerId == 4 && $0.binding == f24 && $0.revertOf == nil })
    }

    func testRunSendsAllInOrder() {
        var sent: [Int] = []
        let targets = [1, 2, 5].map { BulkTarget(layerId: 4, position: $0, binding: f24) }
        let o = BulkAssign.run(targets) { sent.append($0.position) }
        XCTAssertEqual(sent, [1, 2, 5])
        XCTAssertTrue(o.completed)
        XCTAssertEqual(o.succeeded, targets)
        XCTAssertTrue(o.notSent.isEmpty)
        XCTAssertEqual(BulkAssign.report(o, revert: false, unchanged: [7]),
                       "3 キー（位置 1, 2, 5）に割り当てました。位置 7 はすでに同じ値のため送っていません（キーボードの RAM のみ。「保存」までフラッシュには書かれず、キーボードを再起動すると元に戻ります）")
    }

    func testRunStopsAtFirstFailure() {
        var sent: [Int] = []
        let targets = [1, 2, 5, 9].map { BulkTarget(layerId: 4, position: $0, binding: f24) }
        let o = BulkAssign.run(targets) { t in
            sent.append(t.position)
            if t.position == 2 { throw StudioError.rpc("引数が正しくありません") }
        }
        XCTAssertEqual(sent, [1, 2])                       // 失敗の後は送らない
        XCTAssertFalse(o.completed)
        XCTAssertEqual(o.succeeded.map(\.position), [1])
        XCTAssertEqual(o.failed?.position, 2)
        XCTAssertEqual(o.failure, "引数が正しくありません")
        XCTAssertEqual(o.notSent.map(\.position), [5, 9])
        XCTAssertEqual(BulkAssign.report(o, revert: false),
                       "1 キー（位置 1）に割り当てました。位置 2 で止めました: 引数が正しくありません。残りの位置 5, 9 には送っていません。送った分は RAM にだけあり「破棄」で戻せます")
    }

    func testRunFailsOnFirstKey() {
        let o = BulkAssign.run([BulkTarget(layerId: 4, position: 1, binding: f24)]) { _ in throw StudioError.timeout }
        XCTAssertTrue(o.succeeded.isEmpty)
        XCTAssertEqual(BulkAssign.report(o, revert: false), "割り当てられません。位置 1 で止めました: キーボードから応答がありません")
    }

    func testReportSingleAndMismatch() {
        let one = BulkOutcome(succeeded: [BulkTarget(layerId: 4, position: 1, binding: f24)])
        XCTAssertEqual(BulkAssign.report(one, revert: false),
                       "割り当てました（キーボードの RAM のみ。「保存」までフラッシュには書かれず、キーボードを再起動すると元に戻ります）")
        XCTAssertEqual(BulkAssign.report(one, revert: true), "記録から前の値に戻しました（キーボードの RAM のみ。「保存」で確定します）")
        let two = BulkOutcome(succeeded: [1, 2].map { BulkTarget(layerId: 4, position: $0, binding: f24) })
        XCTAssertEqual(BulkAssign.report(two, revert: true), "2 キー（位置 1, 2）を記録から前の値に戻しました（キーボードの RAM のみ。「保存」で確定します）")
        XCTAssertTrue(BulkAssign.report(two, revert: false, mismatched: [2]).hasSuffix("ただし 位置 2 は、読み直した値が送った値と違います（表示はキーボードの値）"))
    }
}

final class BulkJournalTests: XCTestCase {
    private let t = Binding(behaviorId: 13), a = Binding(behaviorId: 8, param1: 4), b = Binding(behaviorId: 8, param1: 5)
    private let date = Date(timeIntervalSince1970: 1_765_263_600)

    private func change(_ layer: Int, _ pos: Int, _ before: Binding, _ after: Binding) -> EditChange {
        EditChange(layerId: layer, layerName: "M\(layer)", position: pos, before: before, after: after)
    }

    func testOldLinesWithoutOpStillDecode() throws {
        // v1.4.0 までの行（op なし）は読めて、op は nil。op が nil の行を書くと op の欄は出ない
        let old = #"{"after":{"behaviorId":4,"param1":0,"param2":0},"before":{"behaviorId":13,"param1":0,"param2":0},"id":"561F2B8C-45F4-4E86-A90A-B5A5154EF069","layerId":4,"layerName":"M4","position":13,"time":"2026-12-09T10:22:57Z"}"#
        let recs = EditJournal.parse(old + "\n")
        XCTAssertEqual(recs.count, 1)
        XCTAssertNil(recs[0].op)
        XCTAssertFalse(EditJournal.line(recs[0]).contains("\"op\""))
        XCTAssertEqual(EditJournal.line(recs[0]), old)
        // op 付きの行は op を書き、読み直せる
        let withOp = EditJournal.records([change(4, 1, t, a)], date: date, ops: ["4:1": "OP-1"])
        XCTAssertTrue(EditJournal.line(withOp[0]).contains("\"op\":\"OP-1\""))
        XCTAssertEqual(EditJournal.parse(EditJournal.line(withOp[0])), withOp)
    }

    func testUndoGroupRevertsWholeOperation() {
        // 保存 1: 位置 1・2 を一括（OP-A）、位置 5 を単独（OP-B）。保存 2: 位置 3 は旧形式（op なし）
        var recs = EditJournal.records([change(4, 1, t, a), change(4, 2, t, a), change(4, 5, b, a)], date: date,
                                       ops: ["4:1": "OP-A", "4:2": "OP-A", "4:5": "OP-B"])
        // 最後の行は OP-B（位置 5）→ その 1 行だけ
        XCTAssertEqual(EditJournal.undoGroup(recs).map(\.position), [5])

        // 一括の操作が最後なら、その全キー（位置の昇順）
        recs = EditJournal.records([change(4, 5, b, a), change(4, 2, t, a), change(4, 1, t, a)], date: date,
                                   ops: ["4:1": "OP-A", "4:2": "OP-A", "4:5": "OP-B"])
        let g = EditJournal.undoGroup(recs)
        XCTAssertEqual(g.map(\.position), [1, 2])
        XCTAssertTrue(g.allSatisfy { $0.op == "OP-A" })

        // 一括を戻した（2 行とも revertOf 付きで保存、戻した操作にも別の op）→ 次は OP-B
        let reverts = EditJournal.records([change(4, 1, a, t), change(4, 2, a, t)], date: date,
                                          reverts: ["4:1": g[0].id, "4:2": g[1].id], ops: ["4:1": "OP-R", "4:2": "OP-R"])
        recs += reverts
        XCTAssertEqual(EditJournal.undoGroup(recs).map(\.position), [5])
        XCTAssertEqual(EditJournal.undoGroup(recs).first?.op, "OP-B")

        // 旧形式の行（op なし）が最後なら、その 1 行だけ（同じ時刻の行もまとめない）
        recs += EditJournal.records([change(4, 3, t, b), change(4, 4, t, b)], date: date)
        XCTAssertEqual(EditJournal.undoGroup(recs).map(\.position), [4])
        XCTAssertTrue(EditJournal.undoGroup([]).isEmpty)
    }

    func testUndoGroupSkipsAlreadyRevertedMember() {
        // 一括のうち 1 キーだけが（旧版などで）戻されていれば、残りだけを戻す
        let recs = EditJournal.records([change(4, 1, t, a), change(4, 2, t, a)], date: date, ops: ["4:1": "OP-A", "4:2": "OP-A"])
        let partial = recs + EditJournal.records([change(4, 2, a, t)], date: date, reverts: ["4:2": recs[1].id])
        XCTAssertEqual(EditJournal.undoGroup(partial).map(\.position), [1])
    }

    func testUndoBlockers() {
        let recs = EditJournal.records([change(4, 1, t, a), change(4, 2, t, a)], date: date, ops: ["4:1": "OP-A", "4:2": "OP-A"])
        var cur: [Int: Binding] = [1: a, 2: a]
        XCTAssertTrue(EditJournal.undoBlockers(recs) { _, p in cur[p] }.isEmpty)
        cur[2] = b  // 記録の後に位置 2 が変わった → 全部を戻さない
        XCTAssertEqual(EditJournal.undoBlockers(recs) { _, p in cur[p] }.map(\.position), [2])
    }
}
