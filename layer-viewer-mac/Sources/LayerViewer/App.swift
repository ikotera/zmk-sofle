// Layer Viewer（macOS ネイティブ版）
// アクティブなレイヤーと押下中のキーを、常に最前面の小窓に表示する。
import AppKit
import IOKit.hid
import LayerViewerCore
import ServiceManagement

/// 版（Info.plist の CFBundleShortVersionString。build.sh が VERSION ファイルから入れる）
/// LAYERVIEWER_DEBUG=1 で起動すると、観測の流れを標準エラー出力に出す（調査用）
let debugLog = ProcessInfo.processInfo.environment["LAYERVIEWER_DEBUG"] != nil
let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"

// MARK: - 設定

enum Settings {
    static let d = UserDefaults.standard
    static var host: HostLayout {
        get { HostLayout(rawValue: d.string(forKey: "host") ?? "") ?? .us }
        set { d.set(newValue.rawValue, forKey: "host") }
    }
    static var showShift: Bool {
        get { d.object(forKey: "showShift") as? Bool ?? true }
        set { d.set(newValue, forKey: "showShift") }
    }
    static var unit: Double {
        get { d.object(forKey: "unit") as? Double ?? 40 }
        set { d.set(newValue, forKey: "unit") }
    }
    static var opacity: Double {
        get { d.object(forKey: "opacity") as? Double ?? 0.92 }
        set { d.set(newValue, forKey: "opacity") }
    }
    static var clickThrough: Bool {
        get { d.bool(forKey: "clickThrough") }
        set { d.set(newValue, forKey: "clickThrough") }
    }
    static var recording: Bool {
        get { d.object(forKey: "recording") as? Bool ?? true }
        set { d.set(newValue, forKey: "recording") }
    }
}

// MARK: - Raw HID（ファームウェアの src/layer_report.c からの通知）

final class HIDLink {
    /// time はカーネルがレポートを受け取った時刻（秒、システムの稼働時間）
    var onReport: ((_ report: LayerReport, _ time: Double) -> Void)?
    var onConnection: ((_ name: String?) -> Void)?

    private let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    private var devices: [IOHIDDevice] = []
    private let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
    private var keepalive: Timer?

    func start() {
        IOHIDManagerSetDeviceMatching(manager, [
            kIOHIDDeviceUsagePageKey: 0xFF60,
            kIOHIDDeviceUsageKey: 0x61,
        ] as CFDictionary)
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { ctx, _, _, device in
            Unmanaged<HIDLink>.fromOpaque(ctx!).takeUnretainedValue().attach(device)
        }, ctx)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { ctx, _, _, device in
            Unmanaged<HIDLink>.fromOpaque(ctx!).takeUnretainedValue().detach(device)
        }, ctx)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        // ファームウェアは最後の問い合わせから 5 秒間だけ通知を送るので、2 秒ごとに購読を続ける
        keepalive = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            self?.devices.forEach { self?.requestState($0) }
        }
    }

    /// 購読の要求。IOHIDDeviceSetReport はキーボードの応答を待って呼び出し元を止めるので、メインスレッドではなく
    /// 専用のキューで送る（キーボードの応答が遅れたときに、表示と記録まで止まらないように。v1.1.1）。
    /// 応答を待たない IOHIDDeviceSetReportWithCallback は、このアプリでは以後の入力レポートが届かなくなったので使わない
    private static let request: UnsafeMutablePointer<UInt8> = {
        let p = UnsafeMutablePointer<UInt8>.allocate(capacity: 32)
        p.initialize(repeating: 0, count: 32)
        p[0] = 0x4C
        return p
    }()
    private let requestQueue = DispatchQueue(label: "layerviewer.raw-hid-request")
    private var requestInFlight = false  // メインスレッドだけで読み書きする

    private func requestState(_ device: IOHIDDevice) {
        guard !requestInFlight else { return }  // 前の要求の応答待ちなら重ねない
        requestInFlight = true
        if debugLog { FileHandle.standardError.write(Data("raw hid request\n".utf8)) }
        requestQueue.async { [weak self] in
            IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, 0, Self.request, 32)
            DispatchQueue.main.async { self?.requestInFlight = false }
        }
    }

    private func attach(_ device: IOHIDDevice) {
        devices.append(device)
        if debugLog { FileHandle.standardError.write(Data("raw hid attach\n".utf8)) }
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDDeviceRegisterInputReportWithTimeStampCallback(device, buffer, 64, { ctx, _, _, _, _, report, length, stamp in
            Unmanaged<HIDLink>.fromOpaque(ctx!).takeUnretainedValue()
                .handle(UnsafeBufferPointer(start: report, count: length), time: Clock.seconds(machTicks: stamp))
        }, ctx)
        onConnection?(IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String ?? "Keyboard")
        requestState(device)  // 接続直後に現在の状態を問い合わせる
    }

    private func detach(_ device: IOHIDDevice) {
        devices.removeAll { $0 == device }
        if devices.isEmpty { onConnection?(nil) }
    }

    private func handle(_ r: UnsafeBufferPointer<UInt8>, time: Double) {
        if debugLog { FileHandle.standardError.write(Data("raw hid report len=\(r.count) first=\(r.first ?? 0)\n".utf8)) }
        guard let report = LayerReport.parse(Array(r)) else { return }
        onReport?(report, time)
    }
}

// MARK: - 描画

/// 色（ZMK Studio のキーマップ画面に合わせた暗い配色）
enum Palette {
    static func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat(hex >> 16 & 0xff) / 255, green: CGFloat(hex >> 8 & 0xff) / 255,
                blue: CGFloat(hex & 0xff) / 255, alpha: a)
    }
    static let bg = rgb(0x14171c), key = rgb(0x222730), edge = rgb(0x2b313b)
    static let text = rgb(0xe8eaee), muted = rgb(0x8a919d), dim = rgb(0x5b6270)
    static let accent = rgb(0x7b7cf6), layer = rgb(0x4fb3a9), sys = rgb(0xd79b5a), ok = rgb(0x57c78a)
}

/// 1 キーの描き方。常駐の小窓と編集の窓で共用する
struct KeyStyle {
    var fill: NSColor?
    var stroke: NSColor
    var strokeWidth: CGFloat = 1
    var text: NSColor
    var sub: NSColor            // Shift 時の文字
    var hold: NSColor           // ホールド時の動作
    var mark: NSColor? = nil    // 左上の印（編集の窓: 未保存の変更）
}

enum KeyPainter {
    /// キー配置全体の範囲（キー単位）。回転したキーは四隅で計算する
    static func bounds(_ keys: [KeyAttr]) -> CGRect {
        var minX = CGFloat.infinity, minY = CGFloat.infinity, maxX = -CGFloat.infinity, maxY = -CGFloat.infinity
        for k in keys {
            let x = CGFloat(k.x) / 100, y = CGFloat(k.y) / 100, w = CGFloat(k.width) / 100, h = CGFloat(k.height) / 100
            let rad = CGFloat(k.r) / 100 * .pi / 180, rx = CGFloat(k.rx) / 100, ry = CGFloat(k.ry) / 100
            for (px, py) in [(x, y), (x + w, y), (x, y + h), (x + w, y + h)] {
                let dx = px - rx, dy = py - ry
                let qx = rx + dx * cos(rad) - dy * sin(rad), qy = ry + dx * sin(rad) + dy * cos(rad)
                minX = min(minX, qx); minY = min(minY, qy); maxX = max(maxX, qx); maxY = max(maxY, qy)
            }
        }
        return keys.isEmpty ? CGRect(x: 0, y: 0, width: 14, height: 5) : CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// (ox, oy) はキー座標の原点が来る位置（ビューの座標、上が 0 の flipped）
    static func draw(_ k: KeyAttr, label lab: KeyLabel, unit U: CGFloat, ox: CGFloat, oy: CGFloat,
                     style: KeyStyle, showShift: Bool) {
        NSGraphicsContext.saveGraphicsState()
        let t = NSAffineTransform()
        t.translateX(by: ox + CGFloat(k.rx) / 100 * U, yBy: oy + CGFloat(k.ry) / 100 * U)
        t.rotate(byDegrees: CGFloat(k.r) / 100)
        t.translateX(by: -CGFloat(k.rx) / 100 * U, yBy: -CGFloat(k.ry) / 100 * U)
        t.concat()

        let x = CGFloat(k.x) / 100 * U, y = CGFloat(k.y) / 100 * U
        let w = CGFloat(k.width) / 100 * U, h = CGFloat(k.height) / 100 * U
        let rect = CGRect(x: x + 2, y: y + 2, width: w - 4, height: h - 4)
        let path = NSBezierPath(roundedRect: rect, xRadius: U * 0.12, yRadius: U * 0.12)
        if let fill = style.fill { fill.setFill(); path.fill() }
        style.stroke.setStroke()
        path.lineWidth = style.strokeWidth
        path.stroke()
        if let mark = style.mark {
            mark.setFill()
            NSBezierPath(ovalIn: CGRect(x: x + U * 0.1, y: y + U * 0.1, width: U * 0.14, height: U * 0.14)).fill()
        }

        let lines = lab.main.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let longest = lines.map { $0.count }.max() ?? 0
        let base: CGFloat = lines.count > 1 ? 13 : longest <= 1 ? 26 : longest <= 2 ? 20 : longest <= 4 ? 15 : longest <= 6 ? 12 : 10
        let fs = base * U / 60, lh = fs * 1.15
        let cx = x + w / 2, cy = y + h / 2 - (lab.hold != nil ? U * 0.1 : 0)
        for (i, s) in lines.enumerated() {
            text(s, at: CGPoint(x: cx, y: cy + (CGFloat(i) - CGFloat(lines.count - 1) / 2) * lh), size: fs, color: style.text)
        }
        if showShift, let s = lab.shift {
            text(s, at: CGPoint(x: x + w - U * 0.2, y: y + U * 0.22), size: 11 * U / 60, color: style.sub)
        }
        if let hold = lab.hold {
            text(hold, at: CGPoint(x: cx, y: y + h - U * 0.2), size: 10 * U / 60, color: style.hold)
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    static func text(_ s: String, at p: CGPoint, size: CGFloat, color: NSColor, weight: NSFont.Weight = .regular) {
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color]
        let sz = (s as NSString).size(withAttributes: attrs)
        (s as NSString).draw(at: CGPoint(x: p.x - sz.width / 2, y: p.y - sz.height / 2), withAttributes: attrs)
    }

    /// ラベルの種類ごとの文字色
    static func color(for kind: LabelKind) -> NSColor {
        switch kind {
        case .layer: return Palette.layer
        case .sys: return Palette.sys
        case .trans: return Palette.dim
        default: return Palette.text
        }
    }
}

final class KeyboardView: NSView {
    var km: KeymapData?
    var layerMask: UInt32 = 1
    var pressed = Set<Int>()
    var connected: String?
    var message: String?
    var recording = false
    var unsaved = false   // 編集の窓に未保存の変更がある

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { true }

    private let cBg = Palette.bg, cKey = Palette.key, cEdge = Palette.edge
    private let cMuted = Palette.muted, cDim = Palette.dim
    private let cAccent = Palette.accent, cLayer = Palette.layer, cOk = Palette.ok

    static let header: CGFloat = 24, margin: CGFloat = 8

    static func bounds(_ keys: [KeyAttr]) -> CGRect { KeyPainter.bounds(keys) }

    override func draw(_ dirtyRect: NSRect) {
        let bg = NSBezierPath(roundedRect: bounds, xRadius: 10, yRadius: 10)
        cBg.withAlphaComponent(0.96).setFill()
        bg.fill()

        guard let km, !km.layers.isEmpty else {
            text(message ?? "キーマップ未取得：左手を USB 接続し、メニューバーの ⌨ →「キーマップ再取得」",
                 at: CGPoint(x: bounds.midX, y: bounds.midY), size: 12, color: cMuted)
            return
        }
        let active = km.activeIndices(layerMask: layerMask)
        let top = active.last ?? 0
        drawHeader(km, active: active, top: top)

        let U = CGFloat(Settings.unit), host = Settings.host, showShift = Settings.showShift
        let b = Self.bounds(km.keys)
        let ox = Self.margin - b.minX * U, oy = Self.header + Self.margin - b.minY * U

        for (pos, k) in km.keys.enumerated() {
            // 透過キーは下のアクティブなレイヤーへ落ちる（ZMK と同じ解決順）
            let resolved = km.resolve(position: pos, layerMask: layerMask)
            let from = resolved?.layerIndex ?? top
            let lab = resolved.map { Labels.label($0.binding, km: km, host: host) } ?? KeyLabel(main: "", kind: .none)
            let isPressed = pressed.contains(pos)

            var color = KeyPainter.color(for: lab.kind)
            if from != top && lab.kind != .none { color = cDim }
            if isPressed { color = .white }
            let style = KeyStyle(fill: isPressed ? cAccent : lab.kind != .none ? cKey : nil,
                                 stroke: isPressed ? cAccent : cEdge, text: color,
                                 sub: isPressed ? .white : cMuted, hold: isPressed ? .white : cLayer)
            KeyPainter.draw(k, label: lab, unit: U, ox: ox, oy: oy, style: style, showShift: showShift)
        }
    }

    private func drawHeader(_ km: KeymapData, active: [Int], top: Int) {
        var x = Self.margin + 4
        let y = Self.header / 2 + 4
        for (i, l) in km.layers.enumerated() {
            let isTop = i == top
            let font = NSFont.systemFont(ofSize: 11, weight: isTop ? .bold : .regular)
            let size = (l.name as NSString).size(withAttributes: [.font: font])
            let chip = CGRect(x: x, y: y - 8, width: size.width + 12, height: 16)
            if isTop {
                cAccent.setFill()
                NSBezierPath(roundedRect: chip, xRadius: 8, yRadius: 8).fill()
            } else if active.contains(i) {
                cAccent.setStroke()
                NSBezierPath(roundedRect: chip.insetBy(dx: 0.5, dy: 0.5), xRadius: 8, yRadius: 8).stroke()
            }
            text(l.name, at: CGPoint(x: chip.midX, y: y), size: 11, color: isTop ? .white : cMuted, weight: isTop ? .bold : .regular)
            x += chip.width + 4
        }
        // 右上：レイヤー通知の接続状態、版、メッセージ
        let dot = CGRect(x: bounds.maxX - Self.margin - 12, y: y - 4, width: 8, height: 8)
        (connected != nil ? cOk : cDim).setFill()
        NSBezierPath(ovalIn: dot).fill()
        let font = NSFont.systemFont(ofSize: 10)
        var right = dot.minX - 6
        let status = (unsaved ? "未保存の編集あり  " : "") + (recording ? "● 記録中  " : "") + "v\(appVersion)"
        let sw = (status as NSString).size(withAttributes: [.font: font]).width
        text(status, at: CGPoint(x: right - sw / 2, y: y), size: 10, color: unsaved ? Palette.sys : cDim)
        right -= sw + 10
        if let message {
            let w = (message as NSString).size(withAttributes: [.font: font]).width
            text(message, at: CGPoint(x: right - w / 2, y: y), size: 10, color: cMuted)
        }
    }

    private func text(_ s: String, at p: CGPoint, size: CGFloat, color: NSColor, weight: NSFont.Weight = .regular) {
        KeyPainter.text(s, at: p, size: size, color: color, weight: weight)
    }
}

// MARK: - アプリ本体

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var panel: NSPanel!
    private let view = KeyboardView()
    private let hid = HIDLink()
    private var statusItem: NSStatusItem!
    private var fetching = false
    /// 編集の窓は初めて開くときに作る（常駐中のメモリを増やさない）
    private var editorIfCreated: EditorWindowController?
    private var editorUnsaved: Bool { editorIfCreated?.hasUnsaved ?? false }
    private var editor: EditorWindowController {
        if let e = editorIfCreated { return e }
        let e = EditorWindowController()
        e.onKeymapChanged = { [weak self] km, persist in
            guard let self else { return }
            if persist { km.saveCache() }
            self.view.km = km
            self.resize()
        }
        e.onStateChanged = { [weak self] in self?.editorStateChanged() }
        editorIfCreated = e
        return e
    }

    // 記録（キーリピートの調査）
    private let keyboardMonitor = SofleKeyboardMonitor()
    private let eventTap = KeyEventTap()
    private lazy var recorder = Recorder { [weak self] position, mask in
        self?.view.km?.hidUsage(position: position, layerMask: mask)
    }
    private var tickTimer: Timer?
    private var permissionPoll: Timer?
    private var now: Double { ProcessInfo.processInfo.systemUptime }

    func applicationDidFinishLaunching(_ note: Notification) {
        if let dir = ProcessInfo.processInfo.environment["LAYERVIEWER_SNAPSHOT"] {
            return runSnapshot(dir: URL(fileURLWithPath: dir))
        }
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.contentView = view
        applyWindowSettings()

        view.km = KeymapData.loadCache()
        resize()
        if let s = UserDefaults.standard.string(forKey: "origin") {
            panel.setFrameOrigin(NSPointFromString(s))
        } else {
            panel.center()
        }
        panel.orderFrontRegardless()
        NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: panel, queue: .main) { [weak self] _ in
            guard let self else { return }
            UserDefaults.standard.set(NSStringFromPoint(self.panel.frame.origin), forKey: "origin")
        }

        hid.onReport = { [weak self] report, time in
            let mask = report.layerMask, pressed = report.pressed
            guard let self else { return }
            if debugLog { FileHandle.standardError.write(Data("firmware mask=\(mask) pressed=\(pressed.sorted()) t=\(time) now=\(self.now) recording=\(self.view.recording)\n".utf8)) }
            self.view.layerMask = mask
            self.view.pressed = pressed
            self.view.needsDisplay = true
            if self.view.recording {
                let now = self.now
                self.handle(self.recorder.feed(.firmware(pressed: pressed, layerMask: mask), at: time, deliveredAt: now))
                if let diag = report.diag { self.handle(self.recorder.feed(.diag(diag), at: time, deliveredAt: now)) }
            }
        }
        hid.onConnection = { [weak self] name in
            guard let self else { return }
            self.view.connected = name
            if name == nil { self.view.layerMask = 1; self.view.pressed = [] }
            self.view.needsDisplay = true
        }
        hid.start()

        keyboardMonitor.onKey = { [weak self] usage, down, time in
            guard let self else { return }
            self.handle(self.recorder.feed(.hid(usage: usage, down: down), at: time, deliveredAt: self.now))
        }
        eventTap.onKey = { [weak self] keyCode, down, autorepeat, rawTime in
            guard let self else { return }
            let now = self.now
            self.handle(self.recorder.feed(.os(keyCode: keyCode, down: down, autorepeat: autorepeat),
                                           at: Clock.normalize(rawTime, now: now), deliveredAt: now))
        }

        setupMenu()
        if view.km == nil { fetchKeymap() }
        if Settings.recording { startRecording() }
    }

    // MARK: 記録

    private func startRecording() {
        if !InputMonitoring.granted { InputMonitoring.request() }  // 初回はシステムの確認ダイアログが出る
        let keyboardOK = keyboardMonitor.start()
        let tapOK = eventTap.start()
        guard keyboardOK && tapOK else {
            keyboardMonitor.stop(); eventTap.stop()
            view.recording = false
            flash("記録には入力監視の許可が必要です（⌨ →「入力監視の設定を開く」）")
            // 許可されたら自動で始める
            permissionPoll?.invalidate()
            permissionPoll = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] t in
                guard InputMonitoring.granted else { return }
                t.invalidate()
                self?.startRecording()
            }
            return
        }
        permissionPoll?.invalidate()
        view.recording = true
        view.needsDisplay = true
        // 長押しは時間の経過で分かるので、記録中だけ定期的に調べる
        tickTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.handle(self.recorder.tick(at: self.now))
        }
        RecordStore.append("\(RecordFormat.timestamp(Date())) 記録を開始（v\(appVersion)）")
    }

    private func stopRecording() {
        keyboardMonitor.stop(); eventTap.stop()
        tickTimer?.invalidate(); permissionPoll?.invalidate()
        view.recording = false
        view.needsDisplay = true
        RecordStore.append("\(RecordFormat.timestamp(Date())) 記録を停止")
    }

    private func handle(_ findings: [Finding]) {
        for f in findings {
            RecordStore.append(RecordFormat.line(f, at: Date()))
            var dump = false
            switch f {
            case let .repeatBurst(_, _, _, verdict): dump = verdict != .keyboardHolding  // 意図した長押しは1行だけ
            case .userMark, .keyboardStall: dump = true
            default: break
            }
            if dump {
                let name = RecordStore.writeIncident(f, ring: recorder.ring, at: now, date: Date(), version: appVersion)
                flash("記録しました: \(name)")
            }
        }
    }

    private func flash(_ message: String) {
        view.message = message
        view.needsDisplay = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self, self.view.message == message else { return }
            self.view.message = nil
            self.view.needsDisplay = true
        }
    }

    private func applyWindowSettings() {
        panel.alphaValue = Settings.opacity
        panel.ignoresMouseEvents = Settings.clickThrough
    }

    private func resize() {
        let U = CGFloat(Settings.unit)
        let b = KeyboardView.bounds(view.km?.keys ?? [])
        let size = CGSize(width: b.width * U + KeyboardView.margin * 2,
                          height: b.height * U + KeyboardView.margin * 2 + KeyboardView.header)
        let top = panel.frame.maxY
        panel.setContentSize(size)
        if top > 0 { panel.setFrameTopLeftPoint(CGPoint(x: panel.frame.minX, y: top)) }
        view.needsDisplay = true
    }

    private func fetchKeymap() {
        // 編集の窓がポートを使っている間は、その窓で読み直す
        if let e = editorIfCreated, e.isOpen { return e.reload() }
        guard !fetching else { return }
        fetching = true
        view.message = "キーマップ取得中…"
        view.needsDisplay = true
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try StudioClient.fetchKeymap() }
            DispatchQueue.main.async {
                self.fetching = false
                switch result {
                case .success(let km):
                    km.saveCache()
                    self.view.km = km
                    self.view.message = nil
                    self.resize()
                case .failure(let e):
                    self.view.message = e.localizedDescription
                    self.view.needsDisplay = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
                        if self.view.message == e.localizedDescription { self.view.message = nil; self.view.needsDisplay = true }
                    }
                }
            }
        }
    }

    // MARK: メニューバー

    private func setupMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "⌨"
        rebuildMenu()
    }

    /// 編集の窓の未保存の状態を、メニューバーと小窓に出す
    private func editorStateChanged() {
        let unsaved = editorUnsaved
        statusItem?.button?.title = unsaved ? "⌨•" : "⌨"
        if view.unsaved != unsaved { view.unsaved = unsaved; view.needsDisplay = true }
        rebuildMenu()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard editorUnsaved else { return .terminateNow }
        editor.confirmUnsaved(action: "Layer Viewer を終了する") { ok in sender.reply(toApplicationShouldTerminate: ok) }
        return .terminateLater
    }

    // MARK: 画面の確認（LAYERVIEWER_SNAPSHOT=<フォルダ>。常駐の機能は動かさず、PNG を書いて終わる）

    private func runSnapshot(dir: URL) {
        let env = ProcessInfo.processInfo.environment
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if env["LAYERVIEWER_SNAPSHOT_LIVE"] == "1" {
            // キーボードから読み込む経路（StudioLink → 読み込み → 編集の窓）の確認。書き込みはしない
            let e = EditorWindowController()
            e.snapshotLive(to: dir.appendingPathComponent("editor-live.png")) { msg in
                print(msg)
                exit(0)
            }
            editorIfCreated = e
            return
        }
        let path = env["LAYERVIEWER_SNAPSHOT_KEYMAP"].map { URL(fileURLWithPath: $0) } ?? KeymapData.cacheURL
        guard let data = try? Data(contentsOf: path), let km = try? JSONDecoder().decode(KeymapData.self, from: data) else {
            FileHandle.standardError.write(Data("keymap を読めません: \(path.path)\n".utf8))
            exit(1)
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let e = EditorWindowController()
        func id(_ name: String) -> Int { Int(km.behaviors.first { $0.value == name }?.key ?? "0") ?? 0 }
        let shots: [(String, Int, Int, Binding?)] = [
            ("editor-m0-kp", 0, 1, nil),
            ("editor-m0-kp-mods", 0, 1, Binding(behaviorId: id("Key Press"), param1: HidKey(page: 7, id: 0x1F, mods: 0x22).param)),
            ("editor-m3-trans", 3, 0, nil),
            ("editor-layertap", 0, 30, Binding(behaviorId: id("Layer-Tap"), param1: 2, param2: HidKey(page: 7, id: 0x2C).param)),
            ("editor-bluetooth", 2, 7, Binding(behaviorId: id("Bluetooth"), param1: 3, param2: 2)),
        ]
        for (name, layer, pos, draft) in shots {
            e.snapshot(km: km, layer: min(layer, km.layers.count - 1), select: [pos], draft: draft,
                       to: dir.appendingPathComponent("\(name).png"))
        }
        // 複数のキーの選択（S6）: 先頭をクリック、残りを Shift＋クリックした状態。
        // LAYERVIEWER_SNAPSHOT_SELECT="<レイヤーの index>:<位置>,<位置>,…"（例 "4:1,2"）で任意の選択も書き出す
        let m4 = km.layers.firstIndex { $0.name == "M4" } ?? min(4, km.layers.count - 1)
        var multi: [(String, Int, [Int], Binding?)] = [
            ("multi-1-same", m4, [1, 2], nil),
            ("multi-2-mixed", 0, [1, 2, 3], nil),
            ("multi-3-draft", 0, [1, 2, 3], Binding(behaviorId: id("Key Press"), param1: HidKey(page: 7, id: 0x73).param)),
            ("multi-4-toggle-off", 0, [1, 2, 3, 2], nil),
        ]
        if let sel = env["LAYERVIEWER_SNAPSHOT_SELECT"] {
            let parts = sel.split(separator: ":")
            guard parts.count == 2, let li = Int(parts[0]), li < km.layers.count else {
                FileHandle.standardError.write(Data("LAYERVIEWER_SNAPSHOT_SELECT を読めません: \(sel)（例 \"4:1,2\"）\n".utf8))
                exit(1)
            }
            multi.append(("multi-custom", li, parts[1].split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }, nil))
        }
        for (name, layer, positions, draft) in multi {
            print(e.snapshot(km: km, layer: layer, select: positions, draft: draft, to: dir.appendingPathComponent("\(name).png")))
        }
        // 一括の割り当ての結果（シリアルにはつながない）: 全部成功と、途中（位置 2）で止まった場合
        let f24 = Binding(behaviorId: id("Key Press"), param1: HidKey(page: 7, id: 0x73).param)
        print(e.snapshotWriteResult(km: km, layer: m4, select: [5, 1, 2], binding: f24, failAt: nil,
                                    to: dir.appendingPathComponent("multi-5-assigned.png")))
        print(e.snapshotWriteResult(km: km, layer: m4, select: [1, 2, 5], binding: f24, failAt: 2,
                                    to: dir.appendingPathComponent("multi-6-stopped.png")))
        // キーを押して割り当て（S5）: 待ち受けに擬似の HID の列を流し込む（IOHIDManager は開かない）。
        // LAYERVIEWER_SNAPSHOT_CAPTURE_FEED="7:E5+ 7:1F+" のように渡すと、その列でも書き出す
        var captures: [[(name: String, feed: String)]] = [
            [("capture-1-waiting", ""), ("capture-2-held-rshift", "7:E5+"), ("capture-3-rs-n2", "7:1F+ 7:1F- 7:E5-")],
            [("capture-mods-only", "7:E0+ 7:E1+ 7:E1- 7:E0-")],
            [("capture-consumer", "7:E3+ C:E9+ C:E9- 7:E3-")],
            [("capture-esc-cancel", "7:29+ 7:29-")],
        ]
        if let f = env["LAYERVIEWER_SNAPSHOT_CAPTURE_FEED"] {
            guard KeyCapture.parseFeed(f) != nil else {
                FileHandle.standardError.write(Data("LAYERVIEWER_SNAPSHOT_CAPTURE_FEED を読めません: \(f)\n".utf8))
                exit(1)
            }
            captures.append([("capture-custom", f)])
        }
        for steps in captures {
            print(e.snapshotCapture(km: km, layer: 0, select: [1], steps: steps, dir: dir))
        }
        // キーを押して割り当て（S5）を複数のキー（S6）で
        print(e.snapshotCapture(km: km, layer: 0, select: [1, 2, 3],
                                steps: [("capture-multi-1-waiting", ""), ("capture-multi-2-rs-n2", "7:E5+ 7:1F+ 7:1F- 7:E5-")], dir: dir))
        if env["LAYERVIEWER_SNAPSHOT_CAPTURE_OPEN"] == "1" {
            // 全キーボードの観測を開けるか（入力は読まずにすぐ閉じる）
            let m = KeyCaptureMonitor()
            let ok = m.start()
            m.stop()
            print("全キーボードの観測: \(ok ? "開けた" : "開けない")（入力監視の許可: \(InputMonitoring.granted)）")
        }
        // 常駐の小窓（共通化した描き方で変わっていないか）
        let v = KeyboardView()
        v.km = km
        v.unsaved = true
        let U = CGFloat(Settings.unit), b = KeyboardView.bounds(km.keys)
        v.frame = NSRect(x: 0, y: 0, width: b.width * U + KeyboardView.margin * 2,
                         height: b.height * U + KeyboardView.margin * 2 + KeyboardView.header)
        if let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
            v.cacheDisplay(in: v.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("overlay.png"))
        }
        print("snapshot: \(dir.path)")
        exit(0)
    }

    private func rebuildMenu() {
        let m = NSMenu()
        func item(_ title: String, _ sel: Selector, on: Bool = false, tag: Int = 0) {
            let i = NSMenuItem(title: title, action: sel, keyEquivalent: "")
            i.target = self; i.state = on ? .on : .off; i.tag = tag
            m.addItem(i)
        }
        item(panel.isVisible ? "表示を隠す" : "表示する", #selector(toggleVisible))
        item("キーマップ再取得（USB）", #selector(refetch))
        item(editorUnsaved ? "キーマップを編集…（未保存の変更あり）" : "キーマップを編集…", #selector(openEditor))
        item("元に戻す（最後に保存したキーの編集）", #selector(undoEdit))
        m.addItem(.separator())
        item("ホスト配列: US", #selector(setHost), on: Settings.host == .us, tag: 0)
        item("ホスト配列: JIS", #selector(setHost), on: Settings.host == .jis, tag: 1)
        item("Shift 時の文字も表示", #selector(toggleShift), on: Settings.showShift)
        m.addItem(.separator())
        for (i, (name, u)) in [("小", 30.0), ("中", 40.0), ("大", 52.0)].enumerated() {
            item("サイズ: \(name)", #selector(setSize), on: Settings.unit == u, tag: i)
        }
        for (i, o) in [1.0, 0.92, 0.75, 0.55].enumerated() {
            item("不透明度: \(Int(o * 100))%", #selector(setOpacity), on: Settings.opacity == o, tag: i)
        }
        item("クリックを透過（ドラッグ移動不可）", #selector(toggleClickThrough), on: Settings.clickThrough)
        m.addItem(.separator())
        item("記録（キーリピートの調査）", #selector(toggleRecording), on: view.recording)
        item("いま異常が起きた（印を付ける）", #selector(markNow))
        item("記録フォルダを開く", #selector(openRecords))
        item("入力監視の設定を開く", #selector(openInputMonitoring))
        m.addItem(.separator())
        item("ログイン時に起動", #selector(toggleLogin), on: SMAppService.mainApp.status == .enabled)
        let version = NSMenuItem(title: "Layer Viewer v\(appVersion)", action: nil, keyEquivalent: "")
        version.isEnabled = false
        m.addItem(version)
        m.addItem(NSMenuItem(title: "終了", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = m
    }

    @objc private func toggleVisible() {
        panel.isVisible ? panel.orderOut(nil) : panel.orderFrontRegardless()
        rebuildMenu()
    }
    @objc private func refetch() { fetchKeymap() }
    @objc private func openEditor() {
        // 再取得の途中はポートを使っているので、重ねて開かない
        guard !fetching else { return flash("キーマップの取得中です。終わってから開いてください") }
        editor.show()
    }
    @objc private func undoEdit() {
        guard !fetching else { return flash("キーマップの取得中です。終わってから操作してください") }
        if editorIfCreated?.isOpen == true { editor.show(); editor.undoLastSaved() }
        else { editor.show { [weak self] in self?.editor.undoLastSaved() } }
    }
    @objc private func toggleRecording() {
        Settings.recording.toggle()
        Settings.recording ? startRecording() : stopRecording()
        rebuildMenu()
    }
    @objc private func markNow() {
        guard view.recording else { return flash("記録が止まっています") }
        handle(recorder.feed(.mark, at: now))
    }
    @objc private func openRecords() { NSWorkspace.shared.open(RecordStore.folder) }
    @objc private func openInputMonitoring() { InputMonitoring.openSettings() }
    @objc private func setHost(_ s: NSMenuItem) { Settings.host = s.tag == 1 ? .jis : .us; changed() }
    @objc private func toggleShift() { Settings.showShift.toggle(); changed() }
    @objc private func setSize(_ s: NSMenuItem) { Settings.unit = [30.0, 40.0, 52.0][s.tag]; resize(); changed() }
    @objc private func setOpacity(_ s: NSMenuItem) { Settings.opacity = [1.0, 0.92, 0.75, 0.55][s.tag]; applyWindowSettings(); changed() }
    @objc private func toggleClickThrough() { Settings.clickThrough.toggle(); applyWindowSettings(); changed() }
    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch {
            view.message = "ログイン項目の設定に失敗: \(error.localizedDescription)"
        }
        changed()
    }
    private func changed() { view.needsDisplay = true; rebuildMenu() }
}
