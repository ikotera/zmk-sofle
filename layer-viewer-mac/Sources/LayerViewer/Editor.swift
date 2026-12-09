// キーマップの編集の窓（S4。PLAN §8.10）。ZMK Studio と同じく「動作＋引数」を選んで 1 キーずつ割り当てる。
//   - 割り当てはキーボードの RAM だけ（set_layer_binding）。「保存」で save_changes、「破棄」で discard_changes
//   - 保存の直前に前後の値を edits.jsonl に追記し、「元に戻す」で前の値に戻せる。最初の割り当ての前にキーマップ全体を控える
//   - 窓を開いている間だけシリアルポートを開いたままにする。通信は専用のキューで行い、UI を止めない
//   - 「キーを押して割り当て」（S5）: 待ち受け中だけ全キーボードの HID を読み、押したキーと修飾を &kp の候補にする。
//     確定は「割り当て」ボタン（S4 と同じ経路）。待ち受け中と、押したキーを離し終えるまでは窓へのキー入力を飲み込む
//   - 複数のキーの一括変更（S6。PLAN §8.11）: Shift＋クリックで選択に足す・外す。「割り当て」は選んだ全キーへ位置の昇順に送り、
//     失敗したらそこで止める。一括の割り当ては 1 つの操作（同じ操作の id）として記録し、「元に戻す」1 回で全キーを戻す
import AppKit
import LayerViewerCore

// MARK: - シリアル接続（編集の窓を開いている間だけ）

final class StudioLink {
    private let queue = DispatchQueue(label: "layerviewer.studio")
    private var client: StudioClient?  // queue の上だけで触る

    /// 通信を queue で行い、結果を main で返す。送受信の失敗のあとは次の要求でつなぎ直す
    func run<T>(_ work: @escaping (StudioClient) throws -> T, done: @escaping (Result<T, Error>) -> Void) {
        queue.async { [self] in
            let result = Result<T, Error> {
                if client == nil { client = try StudioClient.connect() }
                return try work(client!)
            }
            // 一括の書き込みで読み直しに失敗したときは、元の誤りで判断する（S6）
            if case .failure(let f) = result, let se = ((f as? EditorWindowController.PartialWrite)?.underlying ?? f) as? StudioError {
                switch se {
                case .timeout, .io, .decode: client = nil
                default: break
                }
            }
            DispatchQueue.main.async { done(result) }
        }
    }

    /// ポートを離す（ZMK Studio アプリなど他のアプリが使えるように）
    func close() { queue.async { [self] in client = nil } }
}

// MARK: - キーボードの絵（選んだレイヤーの割り当てをそのまま描く。クリックで選択）

final class EditorKeyboardView: NSView {
    var km: KeymapData?
    var layers: [Layer] = []
    var layerIndex = 0
    var selected = Set<Int>()  // 選んでいるキー（S6 で複数）
    var changed = Set<Int>()   // 未保存の変更があるキー
    var capturing = false      // 「キーを押して割り当て」の待ち受け中（選んだキーを橙で出す）
    var onSelect: ((_ position: Int, _ extend: Bool) -> Void)?

    static let unit: CGFloat = 46, margin: CGFloat = 10

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    private var origin: CGPoint {
        let b = KeyPainter.bounds(km?.keys ?? [])
        return CGPoint(x: Self.margin - b.minX * Self.unit, y: Self.margin - b.minY * Self.unit)
    }

    override var intrinsicContentSize: NSSize {
        let b = KeyPainter.bounds(km?.keys ?? [])
        return NSSize(width: b.width * Self.unit + Self.margin * 2, height: b.height * Self.unit + Self.margin * 2)
    }

    override func draw(_ dirtyRect: NSRect) {
        Palette.bg.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 10, yRadius: 10).fill()
        guard let km, layerIndex < layers.count else {
            KeyPainter.text("キーマップを読み込んでいます…", at: CGPoint(x: bounds.midX, y: bounds.midY), size: 13, color: Palette.muted)
            return
        }
        let o = origin, host = Settings.host
        let bindings = layers[layerIndex].bindings
        for (pos, k) in km.keys.enumerated() {
            let lab = pos < bindings.count ? Labels.label(bindings[pos], km: km, host: host) : KeyLabel(main: "", kind: .none)
            let isSel = selected.contains(pos)
            let selColor = capturing ? Palette.sys : Palette.accent
            let style = KeyStyle(fill: isSel ? selColor.withAlphaComponent(0.35) : Palette.key,
                                 stroke: isSel ? selColor : Palette.edge, strokeWidth: isSel ? 2.5 : 1,
                                 text: KeyPainter.color(for: lab.kind), sub: Palette.muted, hold: Palette.layer,
                                 mark: changed.contains(pos) ? Palette.sys : nil)
            KeyPainter.draw(k, label: lab, unit: Self.unit, ox: o.x, oy: o.y, style: style, showShift: Settings.showShift)
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard let km else { return }
        let p = convert(event.locationInWindow, from: nil), o = origin
        if let i = KeyGeometry.keyIndex(atX: Double((p.x - o.x) / Self.unit), y: Double((p.y - o.y) / Self.unit), keys: km.keys) {
            onSelect?(i, event.modifierFlags.contains(.shift))  // Shift＋クリックで選択に足す・外す
        }
    }
}

// MARK: - 編集の窓

final class EditorWindowController: NSWindowController, NSWindowDelegate {
    /// キーボードの割り当てが変わった（小窓の表示へ）。persist は keymap.json にも書くか
    var onKeymapChanged: ((KeymapData, _ persist: Bool) -> Void)?
    /// 未保存の状態が変わった（メニューの表示へ）
    var onStateChanged: (() -> Void)?

    private let link = StudioLink()
    private var km: KeymapData?
    private var details: [BehaviorDetails] = []
    private var session: EditSession?
    private var deviceUnsaved = false
    private var reverts: [String: String] = [:]  // 「元に戻す」で変えたキー → 戻した記録の id
    private var backupWritten = false
    private var busy = false
    private var ops: [String: String] = [:]      // キー → そのキーを最後に変えた割り当ての操作の id（S6）
    private var layerIndex = 0
    private var selection = KeySelection()       // 表示中のレイヤーで選んでいるキー（S6）
    /// 編集欄の値。複数のキーを選んで値が揃わず、まだ動作を選んでいないときは nil（「（複数の値）」）
    private var draft: Binding?
    private var afterLoad: (() -> Void)?

    // キーを押して割り当て（S5）
    private enum CaptureState { case idle, listening(KeyCapture), draining }
    private var captureState = CaptureState.idle
    private var captureMonitor: KeyCaptureMonitor?
    private var keySwallower: Any?            // 窓へのキー入力を飲み込む（NSEvent のローカルモニター）
    private var hidHeld = Set<UInt64>()       // 待ち受けを始めてから押されて、まだ離されていないキー（page << 32 | usage）
    private var drainDeadline: DispatchWorkItem?
    private var draftBeforeCapture: Binding?
    private var isListening: Bool { if case .listening = captureState { return true } else { return false } }
    /// 通信中または待ち受け中は、編集欄の操作を受け付けない
    private var locked: Bool { busy || isListening }

    // 画面の部品
    private let tabs = NSSegmentedControl()
    private let keyboard = EditorKeyboardView()
    private let keyTitle = NSTextField(labelWithString: "")
    private let behaviorPopup = NSPopUpButton()
    private let paramStack = NSStackView()
    /// 割り当ての操作を並べる行。S5 で「キーを押して割り当て」をここに足す
    let actionRow = NSStackView()
    private let captureButton = NSButton(title: "キーを押して割り当て", target: nil, action: nil)
    private let captureNote = NSTextField(labelWithString: "")
    private let assignButton = NSButton(title: "割り当て", target: nil, action: nil)
    private let preview = NSTextField(labelWithString: "")
    private let status = NSTextField(wrappingLabelWithString: "")
    private let reloadButton = NSButton(title: "読み直す", target: nil, action: nil)
    private let undoButton = NSButton(title: "元に戻す", target: nil, action: nil)
    private let discardButton = NSButton(title: "破棄", target: nil, action: nil)
    private let saveButton = NSButton(title: "保存", target: nil, action: nil)

    var isOpen: Bool { window?.isVisible ?? false }
    var changeCount: Int { session?.changes.count ?? 0 }
    var hasUnsaved: Bool { session != nil && (deviceUnsaved || changeCount > 0) }
    private var layerIds: [Int] { session?.current.map(\.id) ?? [] }

    init() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 560),
                         styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: true)
        w.title = "キーマップの編集"
        w.isReleasedWhenClosed = false
        super.init(window: w)
        w.delegate = self
        buildUI()
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: 画面の組み立て

    private func buildUI() {
        tabs.segmentStyle = .automatic
        tabs.target = self; tabs.action = #selector(tabChanged)
        keyboard.onSelect = { [weak self] i, extend in self?.select(i, extend: extend) }

        behaviorPopup.target = self; behaviorPopup.action = #selector(behaviorChanged)
        paramStack.orientation = .vertical
        paramStack.alignment = .leading
        paramStack.spacing = 6

        assignButton.target = self; assignButton.action = #selector(assign)
        assignButton.keyEquivalent = "\r"
        assignButton.bezelStyle = .rounded
        preview.textColor = .secondaryLabelColor
        preview.lineBreakMode = .byTruncatingTail
        captureButton.target = self; captureButton.action = #selector(captureClicked)
        captureButton.bezelStyle = .rounded
        captureButton.toolTip = "次に押したキーと修飾の組み合わせを、Key Press（&kp）の候補にする。確定は「割り当て」"
        captureNote.font = .systemFont(ofSize: 11)
        captureNote.textColor = .secondaryLabelColor
        captureNote.lineBreakMode = .byTruncatingTail
        actionRow.orientation = .horizontal
        actionRow.spacing = 10
        actionRow.addArrangedSubview(captureButton)
        actionRow.addArrangedSubview(assignButton)
        actionRow.addArrangedSubview(preview)

        keyTitle.font = .boldSystemFont(ofSize: 13)
        keyTitle.lineBreakMode = .byTruncatingTail
        keyTitle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        status.font = .systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        status.maximumNumberOfLines = 2
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for (b, sel) in [(reloadButton, #selector(reload)), (undoButton, #selector(undoLastSaved)),
                         (discardButton, #selector(discardClicked)), (saveButton, #selector(saveClicked))] {
            b.target = self; b.action = sel; b.bezelStyle = .rounded
        }
        undoButton.toolTip = "最後に保存した変更を、記録（edits.jsonl）から前の値に戻す（キーボードの RAM のみ。保存で確定）"
        reloadButton.toolTip = "キーボードから読み直す"
        let bottom = NSStackView(views: [status, reloadButton, undoButton, discardButton, saveButton])
        bottom.orientation = .horizontal
        bottom.distribution = .fill
        bottom.spacing = 8
        status.setContentHuggingPriority(.init(1), for: .horizontal)

        let behaviorRow = NSStackView(views: [label("動作"), behaviorPopup])
        behaviorRow.spacing = 8

        // 編集欄は高さを固定し、上に詰める（引数の欄の数が変わっても窓の大きさを変えない）
        let editBox = NSStackView()
        editBox.orientation = .vertical
        editBox.alignment = .leading
        editBox.spacing = 8
        editBox.setViews([keyTitle, behaviorRow, paramStack, actionRow, captureNote], in: .top)

        let root = NSStackView(views: [tabs, keyboard, editBox, bottom])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 12
        root.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
        root.translatesAutoresizingMaskIntoConstraints = false
        bottom.translatesAutoresizingMaskIntoConstraints = false
        editBox.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            root.topAnchor.constraint(equalTo: content.topAnchor),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            bottom.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -32),
            editBox.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -32),
            editBox.heightAnchor.constraint(equalToConstant: 252),
        ])
        window?.contentView = content
        refresh()
    }

    /// 窓の大きさをキーボードの絵に合わせる（読み込んだ後に一度）
    private func fitWindow() {
        guard let w = window, let content = w.contentView else { return }
        content.layoutSubtreeIfNeeded()
        let kb = keyboard.intrinsicContentSize
        let size = NSSize(width: max(kb.width + 32, 640), height: content.fittingSize.height)
        if w.contentLayoutRect.size != size {
            let top = w.frame.maxY
            w.setContentSize(size)
            w.setFrameTopLeftPoint(NSPoint(x: w.frame.minX, y: top))
        }
    }

    private func label(_ s: String) -> NSTextField {
        let l = NSTextField(labelWithString: s)
        l.textColor = .secondaryLabelColor
        return l
    }

    private func row(_ views: [NSView]) -> NSStackView {
        let r = NSStackView(views: views)
        r.orientation = .horizontal
        r.spacing = 8
        return r
    }

    // MARK: 開く・読み込む

    func show(then: (() -> Void)? = nil) {
        NSApp.activate(ignoringOtherApps: true)
        window?.center()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        if session == nil {
            afterLoad = then
            load()
        } else {
            then?()
        }
    }

    @objc func reload() {
        guard !busy else { return }
        load()
    }

    private func load() {
        cancelCapture(nil)
        busy = true
        setStatus("キーボードから読み込んでいます…")
        link.run({ c -> (KeymapData, Bool) in (try c.readKeymap(), try c.hasUnsavedChanges()) }) { [weak self] r in
            guard let self else { return }
            self.busy = false
            switch r {
            case .success(let (km, unsaved)):
                self.apply(km: km, unsaved: unsaved)
                let then = self.afterLoad
                self.afterLoad = nil
                then?()
            case .failure(let e):
                self.afterLoad = nil
                self.setStatus("読み込めません: \(e.localizedDescription)", error: true)
                self.refresh()
            }
        }
    }

    /// 読み込んだキーマップで編集を始める（読み直しでは未保存の変更の基準を保つ）
    func apply(km: KeymapData, unsaved: Bool) {
        self.km = km
        details = (km.behaviorDetails ?? []).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if var s = session {
            s.update(current: km.layers)
            session = s
        } else {
            session = EditSession(layers: km.layers)
        }
        deviceUnsaved = unsaved
        if layerIndex >= km.layers.count { layerIndex = 0 }
        selection.clamp(count: currentLayer()?.bindings.count ?? 0)
        resetDraft()
        if unsaved && changeCount == 0 {
            setStatus("キーボードに、このアプリ以外（ZMK Studio 等）で行った未保存の変更があります。保存または破棄できます", error: true)
        } else {
            setStatus(selection.isEmpty ? "キーをクリックして選んでください（Shift＋クリックで複数）" : "読み込みました")
        }
        onKeymapChanged?(km, !unsaved && changeCount == 0)
        refresh()
        fitWindow()
    }

    // MARK: 選択と編集欄

    @objc private func tabChanged() {
        cancelCapture(nil)
        layerIndex = tabs.selectedSegment
        // 選択は表示中のレイヤーの中だけ。切り替えたら解く（見えないキーを変えないため。§8.11）
        selection.clear()
        draft = nil
        refresh()
    }

    private func currentLayer() -> Layer? {
        guard let s = session, layerIndex < s.current.count else { return nil }
        return s.current[layerIndex]
    }

    private func currentBinding(_ pos: Int) -> Binding? {
        guard let l = currentLayer(), pos < l.bindings.count else { return nil }
        return l.bindings[pos]
    }

    /// クリック（extend = Shift＋クリック）。Shift＋クリックは選択に足す・選択済みなら外す
    func select(_ pos: Int, extend: Bool = false) {
        cancelCapture(nil)
        selection.click(pos, extend: extend)
        resetDraft()
        refresh()
    }

    /// 選んでいるキーのいまの割り当て（位置の昇順）
    private var selectedBindings: [Binding] { selection.positions.compactMap { currentBinding($0) } }

    /// 編集欄を、選んだキーのいまの値にする（値が揃わなければ nil =「（複数の値）」）
    private func resetDraft() {
        draft = KeySelection.common(selectedBindings)
    }

    /// 画面全体を状態から作り直す
    private func refresh() {
        let layers = session?.current ?? []
        tabs.segmentCount = layers.count
        for (i, l) in layers.enumerated() {
            let n = session.map { s in s.changes.filter { $0.layerId == l.id }.count } ?? 0
            tabs.setLabel(n > 0 ? "\(l.name) •" : l.name, forSegment: i)
            tabs.setWidth(0, forSegment: i)
        }
        if layerIndex < layers.count { tabs.selectedSegment = layerIndex }

        keyboard.km = km
        keyboard.layers = layers
        keyboard.layerIndex = layerIndex
        keyboard.selected = Set(selection.positions)
        keyboard.capturing = isListening
        if let s = session, let l = currentLayer() {
            keyboard.changed = Set(s.changes.filter { $0.layerId == l.id }.map(\.position))
        } else {
            keyboard.changed = []
        }
        keyboard.invalidateIntrinsicContentSize()
        keyboard.needsDisplay = true

        rebuildEditor()

        let n = changeCount
        window?.title = hasUnsaved ? "キーマップの編集 — 未保存の変更あり" + (n > 0 ? "（\(n) キー）" : "") : "キーマップの編集"
        window?.isDocumentEdited = hasUnsaved
        reloadButton.isEnabled = !busy
        saveButton.isEnabled = !busy && hasUnsaved
        discardButton.isEnabled = !busy && hasUnsaved
        undoButton.isEnabled = !busy && session != nil && !hasUnsaved
        onStateChanged?()
    }

    private func setStatus(_ s: String, error: Bool = false) {
        status.stringValue = s
        status.textColor = error ? .systemOrange : .secondaryLabelColor
    }

    private func text(_ b: Binding) -> String {
        guard let km else { return "" }
        let l = Labels.label(b, km: km, host: Settings.host)
        var s = l.main.replacingOccurrences(of: "\n", with: " ")
        if s.isEmpty { s = km.behaviors[String(b.behaviorId)] ?? "?" }
        if let h = l.hold { s += "（長押し \(h.dropFirst())）" }
        return s
    }

    private func details(for id: Int) -> BehaviorDetails? { details.first { $0.id == id } }

    /// 「（複数の値）」のポップアップの項目の tag（動作の id と重ならない値）
    private static let mixedTag = Int.min

    private func rebuildEditor() {
        paramStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        behaviorPopup.removeAllItems()
        let curs = selectedBindings
        guard let s = session, let l = currentLayer(), !selection.isEmpty, curs.count == selection.count else {
            keyTitle.stringValue = session == nil ? "" : "キーを選んでください（Shift＋クリックで複数のキーを選べます）"
            behaviorPopup.isEnabled = false
            assignButton.isEnabled = false
            captureButton.isEnabled = false
            captureButton.title = "キーを押して割り当て"
            captureNote.stringValue = ""
            preview.stringValue = ""
            return
        }
        let common = KeySelection.common(curs)
        let saved = s.saved.first(where: { $0.id == l.id })
        if let pos = selection.single, let cur = common {
            var title = "\(l.name) ／ 位置 \(pos) ／ いま: \(text(cur))"
            if let saved, pos < saved.bindings.count, saved.bindings[pos] != cur {
                title += "（保存済み: \(text(saved.bindings[pos]))）"
            }
            keyTitle.stringValue = title
        } else {
            var title = "\(l.name) ／ \(selection.count) キーを選択中（\(KeySelection.describe(selection.positions))）／ いま: "
                + (common.map(text) ?? "（複数の値）")
            let unsaved = selection.positions.filter { s.isChanged(layerId: l.id, position: $0) }.count
            if unsaved > 0 { title += "（うち未保存の変更 \(unsaved) キー）" }
            keyTitle.stringValue = title
        }

        // 動作（ZMK Studio と同じ表示名）。値が揃わないときは先頭に「（複数の値）」
        behaviorPopup.isEnabled = !locked
        if common == nil {
            behaviorPopup.addItem(withTitle: "（複数の値）")
            behaviorPopup.lastItem?.tag = Self.mixedTag
        }
        for d in details {
            behaviorPopup.addItem(withTitle: d.name)
            behaviorPopup.lastItem?.tag = d.id
        }
        updateCaptureUI()
        guard let draft else {
            behaviorPopup.selectItem(withTag: Self.mixedTag)
            paramStack.addArrangedSubview(label("選んだキーの割り当てが揃っていません。動作を選ぶか「キーを押して割り当て」で、全キーに同じ値を割り当てます"))
            preview.stringValue = "→ （まだ選んでいません）"
            preview.textColor = .secondaryLabelColor
            assignButton.isEnabled = false
            overlayListeningPreview()
            return
        }
        if details(for: draft.behaviorId) == nil {
            behaviorPopup.addItem(withTitle: km?.behaviors[String(draft.behaviorId)] ?? "動作 \(draft.behaviorId)")
            behaviorPopup.lastItem?.tag = draft.behaviorId
        }
        behaviorPopup.selectItem(withTag: draft.behaviorId)

        if let d = details(for: draft.behaviorId) {
            let ids = layerIds
            let e1 = BindingRules.editor(BindingRules.param1Descs(d))
            if e1 != .none { paramStack.addArrangedSubview(paramRow(e1, which: 1, name: BindingRules.param1Descs(d).first?.name)) }
            let d2 = BindingRules.param2Descs(d, param1: draft.param1, layerIds: ids)
            let e2 = BindingRules.editor(d2)
            if e2 != .none { paramStack.addArrangedSubview(paramRow(e2, which: 2, name: d2.first?.name)) }
            if d.sets.isEmpty && (draft.param1 != 0 || draft.param2 != 0) {
                paramStack.addArrangedSubview(label("引数の情報をキーボードが返さない動作です。引数は今の値（\(draft.param1), \(draft.param2)）のままにします"))
            }
        } else if details.isEmpty {
            paramStack.addArrangedSubview(label("動作の一覧を読めていません（「読み直す」を押してください）"))
        }

        let valid = details(for: draft.behaviorId).map { BindingRules.isValid(draft, $0, layerIds: layerIds) } ?? false
        var p = "→ \(text(draft))"
        if km?.behaviors[String(draft.behaviorId)] == "Key Press" { p += "　&kp \(HidKey(param: draft.param1).zmkExpression)" }
        if selection.count > 1 { p += "　（\(selection.count) キーに）" }
        if !valid { p += "　（この組み合わせはキーボードが受け付けません）" }
        preview.stringValue = p
        preview.textColor = .secondaryLabelColor
        // 選んだキーのどれかがいまの値と違えば割り当てられる（同じ値のキーには送らない）
        assignButton.isEnabled = !locked && valid && curs.contains { $0 != draft }
        overlayListeningPreview()
    }

    private func updateCaptureUI() {
        captureButton.title = isListening ? "取り消し" : "キーを押して割り当て"
        captureButton.isEnabled = !busy && keyPressId != nil
        captureNote.stringValue = "※ レイヤー切り替え（&mo 等）や Bluetooth など、HID を送らない Sofle のキーは押しても反応しません。一覧から選んでください"
        captureNote.textColor = .secondaryLabelColor
    }

    /// 待ち受け中は見込みの欄を待ち受けの文言にする
    private func overlayListeningPreview() {
        guard case .listening(let c) = captureState else { return }
        var w = "● 待ち受け中: キーを押してください（修飾は押したまま。Esc 単独で取り消し）"
        if selection.count > 1 { w += "　\(selection.count) キーに割り当てます" }
        let held = HidMods.all.filter { c.heldMods & $0.bit != 0 }.map(\.name)
        if !held.isEmpty { w += "　押下中: " + held.joined(separator: "＋") }
        preview.stringValue = w
        preview.textColor = .systemOrange
    }

    private func setParam(_ which: Int, _ v: UInt32) {
        guard var d = draft else { return }
        if which == 1 {
            d.param1 = v
            // param1 で param2 の種類が変わる動作（Bluetooth 等）は、合わなくなった param2 を既定値にする
            if let det = details(for: d.behaviorId) {
                let d2 = BindingRules.param2Descs(det, param1: v, layerIds: layerIds)
                if !d2.contains(where: { BindingRules.matches(d.param2, $0, layerIds: layerIds) }) {
                    d.param2 = BindingRules.defaultValue(d2, layerIds: layerIds)
                }
            }
        } else {
            d.param2 = v
        }
        draft = d
        rebuildEditor()
    }

    private func param(_ which: Int) -> UInt32 { which == 1 ? draft?.param1 ?? 0 : draft?.param2 ?? 0 }

    private func paramRow(_ e: ParamEditor, which: Int, name: String?) -> NSView {
        // 見出し: 選択肢の一覧は先頭の選択肢の名前になってしまうので、種類の名前にする
        let caption: NSTextField
        switch e {
        case .hid: caption = label("キー")
        case .layer: caption = label("レイヤー")
        case .choices: caption = label(which == 1 ? "操作" : "値")
        default: caption = label(name ?? "引数\(which)")
        }
        let v = param(which)
        switch e {
        case .none:
            return caption
        case let .hid(kmax, cmax):
            return hidEditor(which: which, value: v, keyboardMax: kmax, consumerMax: cmax, caption: caption)
        case .layer:
            let p = popup(which: which, kind: 0)
            for l in session?.current ?? [] { p.addItem(withTitle: l.name); p.lastItem?.tag = l.id }
            if !p.selectItem(withTag: Int(v)) { p.addItem(withTitle: "レイヤー id \(v)"); p.lastItem?.tag = Int(v); p.selectItem(withTag: Int(v)) }
            return row([caption, p])
        case .choices(let cs):
            let p = popup(which: which, kind: 0)
            for c in cs { p.addItem(withTitle: c.name); p.lastItem?.tag = Int(c.value) }
            if !p.selectItem(withTag: Int(v)) { p.addItem(withTitle: "値 \(v)"); p.lastItem?.tag = Int(v); p.selectItem(withTag: Int(v)) }
            return row([caption, p])
        case let .range(lo, hi):
            let field = NSTextField(string: "\(Int32(bitPattern: v))")
            field.alignment = .right
            field.widthAnchor.constraint(equalToConstant: 60).isActive = true
            field.identifier = NSUserInterfaceItemIdentifier("p\(which)")
            field.target = self; field.action = #selector(rangeEdited(_:))
            field.isEnabled = !locked
            let stepper = NSStepper()
            stepper.minValue = Double(lo); stepper.maxValue = Double(hi); stepper.increment = 1
            stepper.integerValue = Int(Int32(bitPattern: v))
            stepper.identifier = NSUserInterfaceItemIdentifier("p\(which)")
            stepper.target = self; stepper.action = #selector(stepped(_:))
            stepper.isEnabled = !locked
            return row([caption, field, stepper, label("（\(lo)〜\(hi)）")])
        }
    }

    /// tag に値を入れたポップアップ。kind: 0 = 値そのもの, 1 = キーの分類, 2 = キー
    private func popup(which: Int, kind: Int) -> NSPopUpButton {
        let p = NSPopUpButton()
        p.identifier = NSUserInterfaceItemIdentifier("p\(which)-\(kind)")
        p.target = self; p.action = #selector(popupChanged(_:))
        p.isEnabled = !locked
        return p
    }

    private func hidEditor(which: Int, value: UInt32, keyboardMax: UInt32, consumerMax: UInt32, caption: NSView) -> NSView {
        let key = HidKey(param: value)
        let entry = HidCatalog.entry(for: key)
        let cat = popup(which: which, kind: 1)
        for (i, c) in HidCategory.allCases.enumerated()
        where !HidCatalog.entries(in: c, keyboardMax: keyboardMax, consumerMax: consumerMax).isEmpty {
            cat.addItem(withTitle: c.rawValue); cat.lastItem?.tag = i
        }
        let keys = popup(which: which, kind: 2)
        if let entry, let ci = HidCategory.allCases.firstIndex(of: entry.category) {
            cat.selectItem(withTag: ci)
            for e in HidCatalog.entries(in: entry.category, keyboardMax: keyboardMax, consumerMax: consumerMax) {
                keys.addItem(withTitle: entryTitle(e))
                keys.lastItem?.tag = Int(e.key.param)
            }
            keys.selectItem(withTag: Int(key.base.param))
        } else {
            cat.addItem(withTitle: "その他"); cat.lastItem?.tag = -1
            cat.selectItem(withTag: -1)
            keys.addItem(withTitle: key.base.zmkExpression); keys.lastItem?.tag = Int(key.base.param)
        }
        var rows: [NSView] = [row([caption, cat, keys])]
        for (side, range) in [("左", 0..<4), ("右", 4..<8)] {
            var views: [NSView] = [label("　修飾（\(side)）")]
            for m in HidMods.all[range] {
                let b = NSButton(checkboxWithTitle: m.name.replacingOccurrences(of: "\(side) ", with: ""),
                                 target: self, action: #selector(modToggled(_:)))
                b.tag = Int(m.bit)
                b.identifier = NSUserInterfaceItemIdentifier("p\(which)")
                b.state = key.mods & m.bit != 0 ? .on : .off
                b.isEnabled = !locked
                views.append(b)
            }
            rows.append(row(views))
        }
        let v = NSStackView(views: rows)
        v.orientation = .vertical
        v.alignment = .leading
        v.spacing = 4
        return v
    }

    private func entryTitle(_ e: HidEntry) -> String {
        let l = Labels.key(e.key.param, host: Settings.host)
        let main = l.main.replacingOccurrences(of: "\n", with: " ")
        return main.isEmpty || main == e.zmk ? e.zmk : "\(main)　\(e.zmk)"
    }

    private func which(_ sender: NSView) -> Int { sender.identifier?.rawValue.hasPrefix("p2") == true ? 2 : 1 }

    @objc private func behaviorChanged() {
        guard let id = behaviorPopup.selectedItem?.tag, !selection.isEmpty else { return }
        let common = KeySelection.common(selectedBindings)
        if id == Self.mixedTag {
            draft = nil  // 「（複数の値）」に戻した
        } else if let cur = common, cur.behaviorId == id {
            draft = cur  // 元の動作に戻したら引数も元の値
        } else if let d = details(for: id) {
            draft = BindingRules.defaultBinding(d, layerIds: layerIds)
        }
        rebuildEditor()
    }

    @objc private func popupChanged(_ p: NSPopUpButton) {
        guard let tag = p.selectedItem?.tag else { return }
        let w = which(p), kind = p.identifier?.rawValue.split(separator: "-").last.map(String.init) ?? "0"
        let mods = HidKey(param: param(w)).mods
        switch kind {
        case "1":  // 分類を変えたら、その分類の最初のキー（修飾は保つ）
            guard tag >= 0, let e = HidCatalog.entries(in: HidCategory.allCases[tag]).first else { return }
            var k = e.key; k.mods = mods
            setParam(w, k.param)
        case "2":
            var k = HidKey(param: UInt32(tag)); k.mods = mods
            setParam(w, k.param)
        default:
            setParam(w, UInt32(truncatingIfNeeded: tag))
        }
    }

    @objc private func modToggled(_ b: NSButton) {
        let w = which(b)
        var k = HidKey(param: param(w))
        if b.state == .on { k.mods |= UInt8(b.tag) } else { k.mods &= ~UInt8(b.tag) }
        setParam(w, k.param)
    }

    @objc private func rangeEdited(_ f: NSTextField) {
        guard let n = Int32(f.stringValue.trimmingCharacters(in: .whitespaces)) else { return rebuildEditor() }
        setParam(which(f), UInt32(bitPattern: n))
    }

    @objc private func stepped(_ s: NSStepper) { setParam(which(s), UInt32(bitPattern: Int32(s.integerValue))) }

    // MARK: キーを押して割り当て（S5）

    /// Key Press（&kp）の動作の id
    private var keyPressId: Int? {
        details.first { $0.name == "Key Press" }?.id
            ?? km?.behaviors.first { $0.value == "Key Press" }.flatMap { Int($0.key) }
    }

    @objc private func captureClicked() {
        if isListening { cancelCapture("キーの待ち受けを取り消しました") } else { beginCapture() }
    }

    /// 待ち受けを始める。simulated は画面確認用（IOHIDManager を開かず、feedCapture で擬似の列を流し込む）
    func beginCapture(simulated: Bool = false) {
        guard !busy, !selection.isEmpty, keyPressId != nil, !isListening else { return }
        if !simulated {
            guard InputMonitoring.granted else {
                setStatus("入力監視の許可が無いため、キーの待ち受けに入れません（⌨ →「入力監視の設定を開く」で Layer Viewer を許可）", error: true)
                return
            }
            if captureMonitor == nil {
                let m = KeyCaptureMonitor()
                m.onKey = { [weak self] page, usage, down in self?.feedCapture(page: page, usage: usage, down: down) }
                guard m.start() else {
                    setStatus("キーボードの入力を読めないため、待ち受けに入れません（入力監視の許可を確かめてください）", error: true)
                    return
                }
                captureMonitor = m
            }
            if keySwallower == nil {
                // 待ち受け中（と押したキーを離し終えるまで）は、窓へのキー入力を飲み込む。nil を返すのでビープも鳴らず、
                // 「割り当て」の Return などのキーボードショートカットも動かない
                keySwallower = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] e in
                    guard let self, case .idle = self.captureState else { return nil }
                    return e
                }
            }
            NSApp.activate(ignoringOtherApps: true)
            window?.makeKeyAndOrderFront(nil)
        }
        drainDeadline?.cancel()
        draftBeforeCapture = draft
        captureState = .listening(KeyCapture())
        setStatus("キーボードのキーを押してください。押したキーは他のアプリには入力されません（まだキーボードには送りません）")
        refresh()
    }

    /// HID の押下・解放を1つ受け取る（IOHIDManager のコールバック、または画面確認用の擬似の列）
    func feedCapture(page: UInt32, usage: UInt32, down: Bool) {
        if KeyCapture.accepts(page: page, usage: usage) {
            let k = UInt64(page) << 32 | UInt64(usage)
            if down { hidHeld.insert(k) } else { hidHeld.remove(k) }
        }
        switch captureState {
        case .idle:
            return
        case .draining:
            if hidHeld.isEmpty { scheduleFinish(after: 0.2) }
            return
        case .listening(var c):
            let before = c.heldMods
            let outcome = c.feed(page: page, usage: usage, down: down)
            guard let outcome else {
                captureState = .listening(c)
                if c.heldMods != before { rebuildEditor() }  // 押下中の修飾の表示
                return
            }
            captureState = .draining
            switch outcome {
            case .cancel:
                draft = draftBeforeCapture
                setStatus("キーの待ち受けを取り消しました（Esc）。Esc を割り当てるには、一覧の「移動・編集」から ESC を選んでください")
            case .key(let k):
                guard let id = keyPressId else { break }
                let b = Binding(behaviorId: id, param1: k.param)
                draft = b
                let to = selection.count > 1 ? "選んだ \(selection.count) キーに割り当てます。" : ""
                setStatus("押されたキー: \(k.comboDescription) → &kp \(k.zmkExpression)（入力される文字: \(text(b))）。\(to)「割り当て」で確定します（まだキーボードには送っていません）")
            }
            refresh()
            // 押したキーを離し終えてから飲み込みをやめる（キーの NSEvent が HID より遅れて届いても、窓で動かないように）
            if hidHeld.isEmpty { scheduleFinish(after: 0.2) }
            drainDeadline?.cancel()
            let w = DispatchWorkItem { [weak self] in self?.finishCapture() }
            drainDeadline = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: w)
        }
    }

    private func scheduleFinish(after s: Double) {
        DispatchQueue.main.asyncAfter(deadline: .now() + s) { [weak self] in
            guard let self, case .draining = self.captureState, self.hidHeld.isEmpty else { return }
            self.finishCapture()
        }
    }

    /// 全キーボードの観測を閉じ、キー入力の飲み込みをやめる（常駐中は開かない）
    private func finishCapture() {
        if isListening { return }
        drainDeadline?.cancel(); drainDeadline = nil
        captureMonitor?.stop(); captureMonitor = nil
        if let s = keySwallower { NSEvent.removeMonitor(s); keySwallower = nil }
        hidHeld = []
        captureState = .idle
    }

    /// 待ち受けを取り消す（編集欄は待ち受けの前の値に戻す）。message が nil なら状態の文言は変えない
    private func cancelCapture(_ message: String?, error: Bool = false) {
        guard isListening else { return }
        captureState = .draining
        draft = draftBeforeCapture
        finishCapture()
        if let message { setStatus(message, error: error) }
        refresh()
    }

    // MARK: 割り当て・保存・破棄・元に戻す

    @objc func assign() {
        guard let l = currentLayer(), let b = draft, !selection.isEmpty else { return }
        // 選んだ全キーへ、位置の昇順に同じ割り当てを送る（すでに同じ値のキーには送らない）。1 つの操作として記録する
        let plan = BulkAssign.plan(layerId: l.id, positions: selection.positions, binding: b) { self.currentBinding($0) }
        write(plan.send, op: UUID().uuidString, revert: false, unchanged: plan.unchanged)
    }

    /// 書き込みの途中で読み直しにも失敗した（送れた分は outcome にある）。StudioLink に接続をつなぎ直させるため、元の誤りを持つ
    struct PartialWrite: Error, LocalizedError {
        let outcome: BulkOutcome
        let underlying: Error
        var errorDescription: String? { underlying.localizedDescription }
    }

    /// targets を渡した順に送り、失敗したら止める。送り終えたらキーボードから読み直す。
    /// op はこの操作の id（保存時に edits.jsonl の各行へ書き、「元に戻す」でまとめて戻すため）
    private func write(_ targets: [BulkTarget], op: String, revert: Bool, unchanged: [Int] = []) {
        guard !busy, !isListening, !targets.isEmpty, var km else { return }
        if !backupWritten {
            // 最初の割り当ての前に、キーマップ全体を控える（保存済みの割り当てで）
            km.layers = session?.saved ?? km.layers
            do {
                let url = try KeymapBackup.write(km)
                backupWritten = true
                if debugLog { FileHandle.standardError.write(Data("backup \(url.path)\n".utf8)) }
            } catch {
                setStatus("控えを書けないため中止しました: \(error.localizedDescription)", error: true)
                return
            }
        }
        busy = true
        refresh()
        setStatus(targets.count > 1 ? "\(targets.count) キーに割り当てています…" : "割り当てています…")
        link.run({ c -> (BulkOutcome, [Layer], Bool) in
            let out = BulkAssign.run(targets) { t in try c.setLayerBinding(layerId: t.layerId, position: t.position, binding: t.binding) }
            do {
                return (out, try c.readLayers(), try c.hasUnsavedChanges())
            } catch {
                throw PartialWrite(outcome: out, underlying: error)
            }
        }) { [weak self] r in
            guard let self else { return }
            self.busy = false
            switch r {
            case .success(let (out, layers, unsaved)):
                self.finishWrite(out, op: op, revert: revert, unchanged: unchanged, layers: layers, unsaved: unsaved)
            case .failure(let e as PartialWrite):
                self.finishWrite(e.outcome, op: op, revert: revert, unchanged: unchanged, layers: nil, unsaved: true)
                self.setStatus(BulkAssign.report(e.outcome, revert: revert, unchanged: unchanged)
                               + "。キーボードから読み直せません: \(e.underlying.localizedDescription)（「読み直す」を押してください）", error: true)
            case .failure(let e):
                self.setStatus((revert ? "戻せません: " : "割り当てられません: ") + e.localizedDescription, error: true)
            }
            self.refresh()
        }
    }

    /// 書き込みの結果を画面と記録の対応（reverts・ops）に反映する。layers はキーボードから読み直した値（読めなければ nil）
    func finishWrite(_ out: BulkOutcome, op: String, revert: Bool, unchanged: [Int], layers: [Layer]?, unsaved: Bool) {
        for t in out.succeeded {
            let key = EditJournal.key(layerId: t.layerId, position: t.position)
            reverts[key] = t.revertOf
            ops[key] = op
        }
        guard let layers else {
            if !out.succeeded.isEmpty { deviceUnsaved = unsaved }
            return
        }
        session?.update(current: layers)
        deviceUnsaved = unsaved
        km?.layers = layers
        resetDraft()
        let mismatched = out.succeeded.filter { session?.binding(layerId: $0.layerId, position: $0.position) != $0.binding }.map(\.position)
        setStatus(BulkAssign.report(out, revert: revert, unchanged: unchanged, mismatched: mismatched),
                  error: !out.completed || !mismatched.isEmpty)
        if !out.succeeded.isEmpty, let km = self.km { onKeymapChanged?(km, false) }
        refresh()
    }

    @objc private func saveClicked() { save(then: nil) }
    @objc private func discardClicked() {
        let a = NSAlert()
        a.messageText = "未保存の変更を破棄しますか？"
        a.informativeText = "キーボードの割り当てを、最後に保存した状態（フラッシュの内容）に戻します。"
        a.addButton(withTitle: "破棄")
        a.addButton(withTitle: "キャンセル")
        guard let w = window else { return }
        a.beginSheetModal(for: w) { [weak self] r in if r == .alertFirstButtonReturn { self?.discard(then: nil) } }
    }

    func save(then: ((Bool) -> Void)?) {
        guard !busy, let s = session else { then?(false); return }
        let changes = s.changes
        // 保存の直前に、前後の割り当てを記録する（失敗したら保存しない）
        let keys = Set(changes.map { EditJournal.key(layerId: $0.layerId, position: $0.position) })
        let reverts = self.reverts.filter { keys.contains($0.key) }
        let ops = self.ops.filter { keys.contains($0.key) }
        do {
            try EditJournal.append(EditJournal.records(changes, date: Date(), reverts: reverts, ops: ops))
        } catch {
            setStatus("記録（edits.jsonl）を書けないため保存しませんでした: \(error.localizedDescription)", error: true)
            then?(false)
            return
        }
        busy = true
        refresh()
        setStatus("保存しています…")
        link.run({ c -> Bool in
            try c.saveChanges()
            return try c.hasUnsavedChanges()
        }) { [weak self] r in
            guard let self else { return }
            self.busy = false
            switch r {
            case .success(let unsaved):
                self.session?.markSaved()
                self.deviceUnsaved = unsaved
                self.reverts = [:]
                self.ops = [:]
                if var km = self.km, let cur = self.session?.current {
                    km.layers = cur
                    km.savedAt = Date()
                    self.km = km
                    self.onKeymapChanged?(km, true)
                }
                self.setStatus("保存しました（\(changes.count) キー）。前後の値は edits.jsonl に記録しました")
                self.refresh()
                then?(true)
            case .failure(let e):
                self.setStatus("保存できません: \(e.localizedDescription)", error: true)
                self.refresh()
                then?(false)
            }
        }
    }

    func discard(then: ((Bool) -> Void)?) {
        guard !busy else { then?(false); return }
        busy = true
        refresh()
        setStatus("破棄しています…")
        link.run({ c -> ([Layer], Bool) in
            try c.discardChanges()
            return (try c.readLayers(), try c.hasUnsavedChanges())
        }) { [weak self] r in
            guard let self else { return }
            self.busy = false
            switch r {
            case .success(let (layers, unsaved)):
                self.session?.reset(layers)
                self.deviceUnsaved = unsaved
                self.reverts = [:]
                self.ops = [:]
                self.km?.layers = layers
                self.resetDraft()
                if let km = self.km { self.onKeymapChanged?(km, !unsaved) }
                self.setStatus(unsaved ? "破棄しましたが、キーボードはまだ未保存の変更ありと答えています" : "破棄しました（最後に保存した状態に戻しました）",
                               error: unsaved)
                self.refresh()
                then?(!unsaved)
            case .failure(let e):
                self.setStatus("破棄できません: \(e.localizedDescription)（キーボードを再起動しても元に戻ります）", error: true)
                self.refresh()
                then?(false)
            }
        }
    }

    /// 最後に保存した変更（まだ戻していないもの）を、記録の「前」の値に戻す（RAM だけ。保存で確定）。
    /// 一括の割り当て（同じ操作の id の行）は、全キーをまとめて戻す（S6）
    @objc func undoLastSaved() {
        guard !busy, let s = session else { return }
        guard !hasUnsaved else {
            setStatus("未保存の変更を保存または破棄してから「元に戻す」を使ってください", error: true)
            return
        }
        let group = EditJournal.undoGroup(EditJournal.load())
        guard let first = group.first else {
            setStatus("元に戻せる記録がありません（edits.jsonl）", error: true)
            return
        }
        // 1 キーでも記録の後に変わっていれば、どのキーも戻さない（一括の操作を半端に戻さないため）
        let blockers = EditJournal.undoBlockers(group) { s.binding(layerId: $0, position: $1) }
        guard blockers.isEmpty else {
            let b = blockers[0]
            setStatus(group.count > 1
                ? "\(b.layerName) の \(KeySelection.describe(blockers.map(\.position))) は、記録（\(b.time)）の後に変わっているため、この操作の \(group.count) キーはどれも戻しません"
                : "\(b.layerName) の位置 \(b.position) は、記録（\(b.time)）の後に変わっているため戻しません", error: true)
            return
        }
        if let i = s.current.firstIndex(where: { $0.id == first.layerId }) { layerIndex = i }
        selection = KeySelection(group.filter { $0.layerId == first.layerId }.map(\.position))
        resetDraft()
        refresh()
        write(group.map { BulkTarget(layerId: $0.layerId, position: $0.position, binding: $0.before, revertOf: $0.id) },
              op: UUID().uuidString, revert: true)
    }

    // MARK: 閉じる・終了する

    /// 未保存の変更があれば、保存／破棄／キャンセルを尋ねる。done(true) なら続けてよい
    func confirmUnsaved(action: String, done: @escaping (Bool) -> Void) {
        guard hasUnsaved else { return done(true) }
        guard !busy else { setStatus("通信中です。終わってからもう一度操作してください", error: true); return done(false) }
        let a = NSAlert()
        a.messageText = "キーマップに未保存の変更があります"
        a.informativeText = "\(action)前に、キーボードのフラッシュへ保存しますか？ 破棄すると最後に保存した状態に戻ります。"
            + (changeCount > 0 ? "（\(changeCount) キー）" : "")
        a.addButton(withTitle: "保存")
        a.addButton(withTitle: "破棄")
        a.addButton(withTitle: "キャンセル")
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        switch a.runModal() {
        case .alertFirstButtonReturn: save(then: done)
        case .alertSecondButtonReturn: discard(then: done)
        default: done(false)
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard hasUnsaved || busy else { return true }
        if busy { setStatus("通信中です", error: true); return false }
        confirmUnsaved(action: "窓を閉じる") { [weak self] ok in if ok { self?.window?.close() } }
        return false
    }

    func windowDidResignKey(_ notification: Notification) {
        // 押したキーが他のアプリに入力されないよう、窓がキーでなくなったら待ち受けをやめる
        if isListening { cancelCapture("窓が前面でなくなったため、キーの待ち受けを取り消しました", error: true) }
        else { finishCapture() }
    }

    func windowWillClose(_ notification: Notification) {
        cancelCapture(nil)
        link.close()
        session = nil
        km = nil
        selection.clear()
        draft = nil
        deviceUnsaved = false
        reverts = [:]
        ops = [:]
        backupWritten = false
        onStateChanged?()
    }

    // MARK: 画面の確認用（LAYERVIEWER_SNAPSHOT。シリアルにはつながない）

    /// positions の先頭をクリックし、残りを Shift＋クリックした状態（S6）で書き出す。選択の見出しと見込みを返す
    @discardableResult
    func snapshot(km: KeymapData, layer: Int, select positions: [Int], draft: Binding?, to url: URL) -> String {
        apply(km: km, unsaved: false)
        layerIndex = layer
        selection.clear()
        for (i, p) in positions.enumerated() { self.select(p, extend: i > 0) }
        if let draft { self.draft = draft; rebuildEditor() }
        writePNG(to: url)
        return "\(url.deletingPathExtension().lastPathComponent): 見出し=「\(keyTitle.stringValue)」 動作=「\(behaviorPopup.titleOfSelectedItem ?? "")」 見込み=「\(preview.stringValue)」 割り当て可=\(assignButton.isEnabled)"
    }

    /// 一括の割り当ての結果の表示（S6）: シリアルにはつながず、送信の結果（outcome）と読み直した値を与えて書き出す
    func snapshotWriteResult(km: KeymapData, layer: Int, select positions: [Int], binding: Binding, failAt: Int?, to url: URL) -> String {
        apply(km: km, unsaved: false)
        layerIndex = layer
        selection.clear()
        for (i, p) in positions.enumerated() { self.select(p, extend: i > 0) }
        guard let l = currentLayer() else { return "" }
        let plan = BulkAssign.plan(layerId: l.id, positions: selection.positions, binding: binding) { self.currentBinding($0) }
        let out = BulkAssign.run(plan.send) { t in if t.position == failAt { throw StudioError.rpc("引数が正しくありません（擬似）") } }
        var layers = km.layers
        if let li = layers.firstIndex(where: { $0.id == l.id }) {
            for t in out.succeeded { layers[li].bindings[t.position] = t.binding }
        }
        finishWrite(out, op: UUID().uuidString, revert: false, unchanged: plan.unchanged, layers: layers, unsaved: !out.succeeded.isEmpty)
        writePNG(to: url)
        let r = "\(url.deletingPathExtension().lastPathComponent): 見出し=「\(keyTitle.stringValue)」 状態=「\(status.stringValue)」 未保存=\(changeCount) キー 操作の id=\(Set(ops.values).count) 個"
        // 次の書き出しのために、擬似の変更を消す
        session?.reset(km.layers); self.km?.layers = km.layers; ops = [:]; reverts = [:]
        return r
    }

    /// 「キーを押して割り当て」の確認: 待ち受けに擬似の HID の列（KeyCapture.parseFeed の書き方）を流し込み、
    /// steps の各段階の後で編集欄を書き出す。最後の候補（編集欄の見込みと状態の文言）を返す
    func snapshotCapture(km: KeymapData, layer: Int, select positions: [Int], steps: [(name: String, feed: String)], dir: URL) -> String {
        apply(km: km, unsaved: false)
        layerIndex = layer
        selection.clear()
        for (i, p) in positions.enumerated() { self.select(p, extend: i > 0) }
        beginCapture(simulated: true)
        for (name, feed) in steps {
            for e in KeyCapture.parseFeed(feed) ?? [] { feedCapture(page: e.page, usage: e.usage, down: e.down) }
            writePNG(to: dir.appendingPathComponent("\(name).png"))
        }
        let result = "\(steps.last?.name ?? ""): 待ち受け中=\(isListening) 見込み=「\(preview.stringValue)」 状態=「\(status.stringValue)」"
        cancelCapture(nil)
        finishCapture()
        return result
    }

    /// キーボードから読み込んで（読み出しだけ。窓は出さない）から書き出す。読み込みの結果を返す
    func snapshotLive(to url: URL, done: @escaping (String) -> Void) {
        afterLoad = { [weak self] in
            guard let self else { return }
            self.select(1)
            self.writePNG(to: url)
            done("読み込み成功: レイヤー \(self.session?.current.count ?? 0)、動作 \(self.details.count)、未保存 \(self.deviceUnsaved)")
        }
        load()
        // 失敗したときは afterLoad が呼ばれないので、状態の文言を返す
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in done("時間切れ: \(self?.status.stringValue ?? "")") }
    }

    private func writePNG(to url: URL) {
        guard let v = window?.contentView else { return }
        window?.layoutIfNeeded()
        v.layoutSubtreeIfNeeded()
        guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
        // 窓の背景は contentView の外で描かれるので、先に塗っておく（透明のままだと文字が見えない）
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.windowBackgroundColor.setFill()
        v.bounds.fill()
        NSGraphicsContext.restoreGraphicsState()
        v.cacheDisplay(in: v.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }
}
