# Layer Viewer → terahid 引継書

- 作成日: 2026-12-12
- 対象: terahid（Rust で作る常駐アプリ。Karabiner-Elements・BetterTouchTool・BetterMouse・Raycast の必要な機能を統合し、Layer Viewer の機能を GUI の土台として取り込む）を実装する AI エージェント
- 引き継ぐもの: Layer Viewer v1.5.0（タグ `layer-viewer-v1.5.0`、本書の作成時点の main は `8f4a7e3` の次の commit）と、ファームウェア側の `src/layer_report.c`（Raw HID のレポート v3）
- リポジトリ: https://github.com/ikotera/zmk-sofle （公開。Layer Viewer は [layer-viewer-mac/](https://github.com/ikotera/zmk-sofle/tree/main/layer-viewer-mac)）
- 正本との関係: 仕様・判断・計測の正本は [PLAN.md](PLAN.md)（[GitHub](https://github.com/ikotera/zmk-sofle/blob/main/layer-viewer-mac/PLAN.md)）。2026-12-09 の既存の引継書 [HANDOVER.md](HANDOVER.md) は「Layer Viewer に機能を足す人」向けで v1.2.0 時点の記述が残る。本書は terahid 側がこの文書だけで全体を掴めるよう自己完結に書き、細部は PLAN の節番号で参照する。食い違えば PLAN を優先する
- 本書でのパスの書き方: リポジトリ内は `layer-viewer-mac/` からの相対パス（`../` はリポジトリ直下）。GitHub の URL は `https://github.com/ikotera/zmk-sofle/blob/main/<リポジトリ直下からのパス>`。利用者の Mac 上の場所は `~` から書く

### 確度の表記

| 表記 | 意味 |
|---|---|
| 【実機】 | 実機（Eyelash Sofle、ZMK v0.3、macOS）で動かして確かめた |
| 【試験】 | 単体テスト（実機で記録したバイト列を含む）または擬似の入力・オフスクリーンの PNG で確かめた。実機の通しの操作は未確認 |
| 【ソース】 | ソースコード（ZMK・Zephyr・本リポジトリ）や .proto を読んで確かめた。動かしてはいない |
| 【未確認】 | 確かめていない |
| 【推測】 | 根拠からの推測。terahid で採用する前に確かめる |

---

## 1. 全体像

### 1.1 何をするアプリか

分割キーボード Eyelash Sofle（ZMK ファームウェア）の新しい配列に慣れるため、いまアクティブなレイヤーのキー配列と押下中のキーを、常に最前面の小窓に出す macOS のメニューバー常駐アプリ。修飾付きのキーは「Shift+2」ではなく実際に入力される文字（`@`）で出す。途中から、まれに起きる「キーリピートが止まらない」不具合の原因を調べる記録機能と、キーマップの編集機能（ZMK Studio の代わり）を足した。

### 1.2 データの流れ

```mermaid
flowchart LR
  R[右手 peripheral] -- BLE --> L[左手 central<br/>nice!nano 互換]
  L -- "USB HID（キーボード）" --> M1[macOS<br/>キーリピートを生成]
  L -- "USB Raw HID 0xFF60/0x61<br/>レポート v3（32 バイト）" --> A[Layer Viewer]
  L -- "USB CDC ACM<br/>ZMK Studio RPC" --> A
  M1 -- "CGEventTap（読むだけ）" --> A
  L -- "IOHIDManager（横取りしない）" --> A
  A --> F["~/Library/Application Support/LayerViewer/<br/>~/Library/Logs/LayerViewer/"]
```

- Mac と話すのは左手（central）だけ。Raw HID も Studio RPC も左手の USB を通る【実機】。
- キーマップ・物理配列・レイヤー名はキーボード本体から Studio RPC で読む。リポジトリの `.keymap` とは別物（Studio で編集した内容はキーボードのフラッシュにある）【実機】。
- レイヤー状態と押下中のキー位置は、ホストからは見えないので、ファームウェアに足した `src/layer_report.c` が Raw HID で送る【実機】。

### 1.3 部品と場所

| 部品 | リポジトリ内 | 言語 | 役割 |
|---|---|---|---|
| アプリのコア | [Sources/LayerViewerCore/](https://github.com/ikotera/zmk-sofle/tree/main/layer-viewer-mac/Sources/LayerViewerCore) | Swift（Foundation のみ） | レポートの解釈、Studio RPC の組み立てと解釈、キーマップの解決、ラベル、記録の判定、編集の状態と記録。画面・IOKit に依存しない（`Clock` と `KeyCodes` だけ mach の時刻・macOS のキーコードを扱う） |
| アプリ本体 | [Sources/LayerViewer/](https://github.com/ikotera/zmk-sofle/tree/main/layer-viewer-mac/Sources/LayerViewer) | Swift（AppKit・IOKit） | 小窓・メニュー・編集の窓・Raw HID・記録の観測と書き出し |
| 単体テスト | [Tests/LayerViewerCoreTests/](https://github.com/ikotera/zmk-sofle/tree/main/layer-viewer-mac/Tests/LayerViewerCoreTests) | XCTest | 76 件（実機用 3 件は既定で skip） |
| ファームウェアのモジュール | [../src/layer_report.c](https://github.com/ikotera/zmk-sofle/blob/main/src/layer_report.c)、[../CMakeLists.txt](https://github.com/ikotera/zmk-sofle/blob/main/CMakeLists.txt)、[../Kconfig](https://github.com/ikotera/zmk-sofle/blob/main/Kconfig)、[../zephyr/module.yml](https://github.com/ikotera/zmk-sofle/blob/main/zephyr/module.yml) | C（Zephyr） | Raw HID でレイヤー・押下キー・計測値を送る |
| キーボードの設定 | [../config/](https://github.com/ikotera/zmk-sofle/tree/main/config)、[../build.yaml](https://github.com/ikotera/zmk-sofle/blob/main/build.yaml)、[../boards/arm/eyelash_sofle/](https://github.com/ikotera/zmk-sofle/tree/main/boards/arm/eyelash_sofle) | devicetree・Kconfig | ZMK v0.3 固定、ボード定義、conf |
| ブラウザ版（初版） | [../layer-viewer/index.html](https://github.com/ikotera/zmk-sofle/blob/main/layer-viewer/index.html) | JS（WebHID・Web Serial） | 表示だけ。記録・編集は無い。terahid には引き継がなくてよい |

規模: Swift のソース 3,769 行（コア 1,718 行、アプリ 2,051 行）、テスト 1,008 行。外部ライブラリは使っていない。

---

## 2. 機能一覧

| 機能 | 概要 | 実装ファイル | 確認の程度 |
|---|---|---|---|
| 小窓の表示 | 枠の無い最前面の NSPanel（nonactivating。入力中のアプリからフォーカスを奪わない）。全 Space に出る。ドラッグで移動し位置を記憶。サイズ 3 段・不透明度 4 段・クリック透過 | `Sources/LayerViewer/App.swift`（`AppDelegate`・`KeyboardView`・`KeyPainter`） | 【実機】日常使用中 |
| レイヤーの追従 | Raw HID のレイヤー状態（layer **id** のビットマスク）から、アクティブなレイヤーを上から解決。透過（Transparent）は下のレイヤーの割り当てを薄く出す | `LayerViewerCore/Keymap.swift`（`activeIndices`・`resolve`）、`LayerReport.swift`、`App.swift`（`HIDLink`） | 【実機】 |
| 押下キーのハイライト | Raw HID の押下中のキー位置（128 キー分のビットマップ） | `LayerReport.swift`、`App.swift` | 【実機】 |
| 実際の文字の表示 | ZMK のキーコード（修飾 8bit＋Usage Page 8bit＋Usage 16bit）を、ホストの配列（US / JIS をメニューで選ぶ）で入力される文字にする。Shift 時の文字を右上に補助表示 | `LayerViewerCore/Labels.swift` | 【実機】【試験】 |
| キーマップの取得 | Studio RPC（USB シリアル）で物理配列・全レイヤー・動作の一覧と引数の種類を読み、`keymap.json` に保存。起動時にキャッシュが無ければ自動、以後はメニューから | `LayerViewerCore/Studio.swift`・`StudioEdit.swift` | 【実機】 |
| キーリピートの記録 | 3 か所（キーボード内部＝Raw HID、Mac の HID＝IOHIDManager、macOS のキーイベント＝読むだけのイベントタップ）を、カーネルの時刻で突き合わせて判定し、`events.log` と `incident-*.log` に書く。キーボードの停止・設定の保存の計測（v3）も記録 | `LayerViewerCore/Recorder.swift`・`RecordFormat.swift`・`KeyCodes.swift`（`Clock`）、`Sources/LayerViewer/Capture.swift`（`SofleKeyboardMonitor`・`KeyEventTap`・`RecordStore`） | 【実機】記録は日常稼働中（10-13〜）。判定は【試験】（19 件＋）。実キーを押したときの「Mac の HID」の行は incident で実際に出ている（PLAN §8.7 の 23:52 の分析） |
| キーマップの編集 | ZMK Studio と同じ「動作＋引数」を選んで割り当て（キーボードの RAM のみ）→「保存」でフラッシュへ、「破棄」で戻す。保存の前後を `edits.jsonl` に記録して「元に戻す」。最初の割り当て前にキーマップ全体を控える。未保存の表示と、閉じる・終了時の確認 | `LayerViewerCore/StudioEdit.swift`・`EditSession.swift`・`HidUsage.swift`、`Sources/LayerViewer/Editor.swift` | RPC の往復は【実機】（`DeviceTests`。`save_changes` は送っていない）。画面は【試験】（PNG）。画面のクリックからの通しは【未確認】 |
| キーを押して割り当て | 待ち受け中だけ全キーボードの HID（Usage Page 7・0x0C）を読み、押したキーと修飾（左右の区別つき）を `&kp` の候補にする。待ち受け中は窓へのキー入力を飲み込む | `LayerViewerCore/KeyCapture.swift`、`Sources/LayerViewer/Capture.swift`（`KeyCaptureMonitor`）、`Editor.swift` | 判定は【試験】（12 件）。全キーボードの観測を開けることは【実機】。実キーを押しての通しは【未確認】 |
| 一括変更 | Shift＋クリックで複数のキーを選び、同じ割り当てを位置の昇順に送る。拒否されたらそこで止め、成功・失敗・未送信を出す。一括の操作は「元に戻す」1 回で戻る（`edits.jsonl` の `op`） | `LayerViewerCore/EditSession.swift`（`KeySelection`・`BulkAssign`・`EditJournal.undoGroup`）、`Editor.swift` | RPC の往復は【実機】（`testBulkSetReadDiscardRoundTrip`）。選択・止め方・戻し方は【試験】（13 件）。実マウスの Shift＋クリックは【未確認】 |
| 版の表示・ログイン時に起動 | 小窓の右上とメニューに版。`SMAppService.mainApp` | `App.swift`、`Info.plist`、`VERSION` | 【実機】 |
| 画面の確認用の起動 | `LAYERVIEWER_SNAPSHOT=<フォルダ>` で、常駐せずに編集の窓・小窓を PNG に書き出す（擬似の HID の列も流せる）。`LAYERVIEWER_DEBUG=1` で Raw HID の流れを標準エラーへ | `App.swift`（`runSnapshot`）、`Editor.swift` | 【実機】（画面収録の許可が無い環境での確認手段） |

---

## 3. ハードウェア

| 項目 | 内容 | 確度 |
|---|---|---|
| キーボード | Eyelash Sofle（分割、左右それぞれ nice!nano 互換の nRF52840 ボード）。ボード定義は [../boards/arm/eyelash_sofle/](https://github.com/ikotera/zmk-sofle/tree/main/boards/arm/eyelash_sofle)（旧形式。HWMv2 ではない） | 【ソース】 |
| キー数 | 64 キー（行列変換 14 列 × 5 行、最下段は 12）。物理配列は `eyelash_sofle-layouts.dtsi`（幅・高さ・x・y・回転・回転中心、1/100 キー単位） | 【ソース】【実機】（`get_keymap` の 64 キー × 5 レイヤー） |
| その他の入力 | ロータリーエンコーダー（EC11）、ポインティング（ZMK のマウスキー、`CONFIG_ZMK_POINTING=y`）。エンコーダーの割り当て（sensor bindings）は Studio の `get_keymap` に含まれず、Layer Viewer は扱っていない | 【ソース】 |
| 表示・照明 | nice!view（左右）、RGB アンダーグロー（WS2812、6 個）、バックライト | 【ソース】 |
| 左右の役割 | 左手が central（USB で Mac と、BLE で右手とつながる）。右手は peripheral（Mac と直接は話さない。Raw HID も無い） | 【実機】 |
| USB の識別子 | VID `0x1D50` / PID `0x615E`。**ZMK の既定値で、ZMK のキーボードはどれも同じ**。左手は製造者 `sofle`（左手の defconfig の `CONFIG_USB_DEVICE_MANUFACTURER`）、製品名 `Eyelash Sofle` | 【実機】（knowledge-base の記録） |
| 左手の USB インターフェース | キーボードの HID（Usage Page 1 / Usage 6）、Raw HID（Usage Page `0xFF60` / Usage `0x61`、ベンダー定義）、CDC ACM が 2 本（ボード定義の `cdc_acm_uart` と、Studio 用に `studio-rpc-usb-uart` スニペットが足すもの）。macOS では `/dev/cu.usbmodem*` が 2 本見え、Studio RPC に応答するのは 1 本だけ。末尾の番号は挿す場所で変わる | 【実機】 |
| 接続 | 利用者は左手を USB でつないで使っている。**Bluetooth（USB を外した状態）での Raw HID・キーボードの HID の受信は未確認** | 【未確認】 |
| 書き込み | UF2 ブートローダー。書き込みモードで `NICENANO` という USB ドライブになり、`.uf2` をコピーする。左右とも同じ名前なので取り違えに注意（§4.5） | 【実機】 |

---

## 4. ファームウェア

### 4.1 構成

| ファイル | 内容 |
|---|---|
| [../config/west.yml](https://github.com/ikotera/zmk-sofle/blob/main/config/west.yml) | ZMK を `revision: v0.3` に固定（`main` は Zephyr 4.1 へ移行しており旧形式のボード定義が通らない見込み）。[zmk-raw-hid](https://github.com/zzeneg/zmk-raw-hid) をコミット `6a37765` に固定 |
| [../build.yaml](https://github.com/ikotera/zmk-sofle/blob/main/build.yaml) | 左手: `shield: nice_view raw_hid_adapter`、`snippet: studio-rpc-usb-uart`（成果物 `eyelash_sofle_left_display`）。右手: `shield: nice_view`（`eyelash_sofle_right_display`） |
| [../zephyr/module.yml](https://github.com/ikotera/zmk-sofle/blob/main/zephyr/module.yml) | リポジトリ自体を ZMK モジュールにする（`build: cmake: . / kconfig: Kconfig / settings: board_root: .`）。CI の `build-user-config` が自動で読み込む |
| [../CMakeLists.txt](https://github.com/ikotera/zmk-sofle/blob/main/CMakeLists.txt) | `CONFIG_ZMK_LAYER_REPORT` のとき `src/layer_report.c` を足し、`-Wl,--wrap=settings_save_one` で設定の保存の呼び出しを受ける |
| [../Kconfig](https://github.com/ikotera/zmk-sofle/blob/main/Kconfig) | `ZMK_LAYER_REPORT`（既定 y、`depends on RAW_HID`）。右手は Raw HID が無いので入らない |
| [../.github/workflows/build.yml](https://github.com/ikotera/zmk-sofle/blob/main/.github/workflows/build.yml) | `zmkfirmware/zmk/.github/workflows/build-user-config.yml@v0.3` を呼ぶ |

- ローカルの ZMK のソース（リポジトリ直下の `zmk/`、`modules/` は west のワークスペースで git の管理外）は v0.3 ブランチの `61de01ab`（2025-09-16）。zmk-studio-messages は `6cb4c283` に固定されている【ソース】。

### 4.2 conf の重要設定（[../config/eyelash_sofle.conf](https://github.com/ikotera/zmk-sofle/blob/main/config/eyelash_sofle.conf)）

| 設定 | 値 | 理由・影響 |
|---|---|---|
| `CONFIG_ZMK_STUDIO` | y | Studio RPC。`ZMK_KEYMAP_SETTINGS_STORAGE` と `ZMK_KEYMAP_LAYER_REORDERING` も自動で有効になる【ソース】 |
| `CONFIG_ZMK_STUDIO_LOCKING` | n | 解錠（`&studio_unlock`）なしで書き込める。Layer Viewer は解錠の処理を持たない（`StudioError.locked` を出すだけ） |
| `CONFIG_ZMK_SETTINGS_SAVE_DEBOUNCE` | 3600000（1 時間） | キーリピート対策（§6.1）。代償: BT プロファイルの切り替え・RGB の色などは、変更から 1 時間以内に電源が切れると前の値に戻る（キーマップの「保存」は Studio の `save_changes` で別経路。影響するかは【未確認】） |
| `CONFIG_ZMK_SPLIT_BLE_CENTRAL_POSITION_QUEUE_SIZE` | 16（既定 5） | 右手からのキーイベントの待ち行列。あふれると黙って捨てられ、解放が失われると押しっぱなしになる【ソース】 |
| `CONFIG_ZMK_RGB_UNDERGLOW_AUTO_OFF_IDLE` | y | 30 秒の無操作と再開のたびに RGB と外部電源の状態の保存を予約する。キーリピートの引き金と見ている（§6.1） |
| `CONFIG_ZMK_POINTING` | y | Sofle が「キーボード兼ポインティングデバイス」に見え、Karabiner-Elements が既定で横取りしない理由（§7） |
| `CONFIG_ZMK_HID_REPORT_TYPE_NKRO` | n | HKRO（6 キー）。ホストの HID レポートの形 |
| `CONFIG_ZMK_IDLE_SLEEP_TIMEOUT` | 3600000 | 1 時間でスリープ |

### 4.3 Raw HID のレポート v3

送信は [../src/layer_report.c](https://github.com/ikotera/zmk-sofle/blob/main/src/layer_report.c)、解釈は [Sources/LayerViewerCore/LayerReport.swift](https://github.com/ikotera/zmk-sofle/blob/main/layer-viewer-mac/Sources/LayerViewerCore/LayerReport.swift)（v2・v3 両対応）。

| バイト | 内容 |
|---|---|
| [0] | `0x4C`（'L'）。識別子 |
| [1] | 版（3。v2 は [8..31] が押下キーで計測値なし） |
| [2] | 最上位アクティブレイヤーの **index**（Layer Viewer は使っていない） |
| [3] | 予約（0） |
| [4..7] | レイヤー状態のビットマスク（layer **id** 単位、リトルエンディアン）。Layer Viewer は layer 0 を常にアクティブとして扱う（`mask \| 1`） |
| [8..23] | 押下中のキー位置のビットマップ（位置 0 = [8] の bit0、最大 128 キー） |
| [24..25] | 前回の送信以降のシステムワークキューの最大の遅れ（ms、LE） |
| [26..27] | 最後の `settings_save_one` の所要時間（ms、LE） |
| [28] | 設定の保存の回数（起動からの累計の下位 8 bit） |
| [29..31] | 最後に保存した設定の名前の先頭 3 文字 |

- **購読方式**: ホストが先頭 `0x4C` の出力レポート（32 バイト、残り 0）を送ると、現在の状態を返し、以後 5 秒間だけ変化を通知する。アプリは 2 秒ごとに送り直す。アプリがいなければ何も送らない【実機】。
- **送信は専用の低優先度ワークキュー**（`K_LOWEST_APPLICATION_THREAD_PRIO`）。システムワークキューは右手のキーイベントと左手のキー読み取りにも使われ、そこで USB / BLE の送信待ちをすると解放が遅れるため【ソース】。
- **素早いタップの取りこぼし対策**: 前回の送信以降に押されたキーを別に覚え、押下中として一度送ってから 60 ms 後に解放の状態を送り直す。
- **計測（v3）**: 20 ms ごとのタイマーから計測用の仕事（probe）をシステムワークキューへ投入し、実行までの時間を測る（前の仕事が残っていれば投入し直さないので、止まっていた時間がそのまま測れる）。100 ms 以上なら変化を待たずに送る。聞き手がいるときだけ計測する。
- 形式を変えるときは、ファームウェアとアプリの両方を直し、[1] の版を上げる。書き込み後は [1] を読んで新しい版が入ったか確かめる（10-15〜12-01 に旧版のまま運用していた失敗がある）。
- 受信側（macOS）: IOHIDManager で Usage Page `0xFF60`・Usage `0x61` に一致する機器を開き、`IOHIDDeviceRegisterInputReportWithTimeStampCallback` で受ける。ベンダー定義の HID を開くのに入力監視の許可は要らなかった【実機】。

### 4.4 ZMK Studio RPC

組み立てと解釈は [Sources/LayerViewerCore/Studio.swift](https://github.com/ikotera/zmk-sofle/blob/main/layer-viewer-mac/Sources/LayerViewerCore/Studio.swift)（読み出し・フレーム・手書きの protobuf）と [StudioEdit.swift](https://github.com/ikotera/zmk-sofle/blob/main/layer-viewer-mac/Sources/LayerViewerCore/StudioEdit.swift)（書き込み・動作の一覧・引数の規則）。メッセージの定義は [zmk-studio-messages](https://github.com/zmkfirmware/zmk-studio-messages/tree/main/proto/zmk) の `studio.proto`・`meta.proto`・`core.proto`・`behaviors.proto`・`keymap.proto`。

**ポートの探し方**: `/dev/cu.usbmodem*` を名前順に開き（`O_RDWR | O_NOCTTY | O_NONBLOCK`、`cfmakeraw`）、`core.get_device_info` に 1 秒以内に応答した最初のポートを使う。VID/PID や製品名は確かめていない（§8.3 の課題）。

**フレーミング**: `SOF 0xAB` … 本体 … `EOF 0xAD`。本体に `0xAB`・`0xAC`・`0xAD` が来たら前に `ESC 0xAC` を付ける。受信側は SOF から EOF までを取り出してエスケープを外す。要求 id が違う応答・通知（notification）は読み飛ばす。

**包み方**:

```text
Request  { uint32 request_id = 1; oneof { core = 3 | behaviors = 4 | keymap = 5 } }
Response { oneof { RequestResponse request_response = 1 | Notification notification = 2 } }
RequestResponse { uint32 request_id = 1; oneof { meta = 2 | core = 3 | behaviors = 4 | keymap = 5 } }
meta.Response { oneof { bool no_response = 1 | ErrorConditions simple_error = 2 } }
  ErrorConditions: GENERIC 0, UNLOCK_REQUIRED 1, RPC_NOT_FOUND 2, MSG_DECODE_FAILED 3, MSG_ENCODE_FAILED 4
```

**使っているメッセージ**（番号は oneof のフィールド番号）:

| サブシステム | 要求 | 応答 | Layer Viewer での用途 |
|---|---|---|---|
| core（3） | `get_device_info = 1`（bool） | `GetDeviceInfoResponse { name = 1, serial_number = 2 }` | ポートの疎通確認だけ（中身は使っていない） |
| behaviors（4） | `list_all_behaviors = 1` | `{ repeated uint32 behaviors = 1 }`（packed） | 動作の id の一覧（実機で 28 個） |
| behaviors（4） | `get_behavior_details = 2 { behavior_id = 1 }` | `{ id = 1, display_name = 2, repeated metadata = 3 }`。metadata は `{ param1 = 1, param2 = 2 }` の組、各引数は `{ name = 1; oneof nil = 2 \| constant = 3 \| range = 4 {min, max} \| hid_usage = 5 {keyboard_max, consumer_max} \| layer_id = 6 }` | 表示名と、編集欄の種類（`BindingRules`） |
| keymap（5） | `get_keymap = 1` | `Keymap { layers = 1, available_layers = 2, max_layer_name_length = 3 }` → `Layer { id = 1, name = 2, bindings = 3 }` → `BehaviorBinding { sint32 behavior_id = 1, param1 = 2, param2 = 3 }` | 全レイヤー |
| keymap（5） | `get_physical_layouts = 6` | `PhysicalLayouts { active_layout_index = 1, layouts = 2 }` → `{ name = 1, keys = 2 }` → `KeyPhysicalAttrs { sint32 width, height, x, y, r, rx, ry = 1..7 }` | 物理配列（1/100 キー、r は 1/100 度、rx・ry は回転の中心） |
| keymap（5） | `set_layer_binding = 2 { uint32 layer_id = 1, int32 key_position = 2, BehaviorBinding binding = 3 }` | enum: OK 0、INVALID_LOCATION 1、INVALID_BEHAVIOR 2、INVALID_PARAMETERS 3 | 割り当て（RAM のみ） |
| keymap（5） | `check_unsaved_changes = 3` | bool | 未保存の有無 |
| keymap（5） | `save_changes = 4` | `SaveChangesResponse { bool ok = 1 \| err = 2 }`（GENERIC 1、NOT_SUPPORTED 2、NO_SPACE 3） | 保存（フラッシュへ）。**実機では一度も送っていない** |
| keymap（5） | `discard_changes = 5` | bool | 破棄 |

使っていないが存在するもの: `move_layer = 8`・`add_layer = 9`・`remove_layer = 10`・`restore_layer = 11`・`set_layer_props = 12`（§8.2）、`set_active_physical_layout = 7`、core の `get_lock_state = 2`・`lock = 3`・`reset_settings = 4`、通知 `keymap.unsaved_changes_status_changed`・`core.lock_state_changed`。

**実機で記録した応答の癖**:

1. nanopb は oneof の値を 0 でも送る（`check_unsaved_changes` の false、`set_layer_binding` の OK、定数 0 の選択肢）。応答に欄が無ければ「既定値」ではなく解釈の失敗として扱える【実機】。逆に oneof でない普通の欄は 0 なら省かれる（`get_keymap` の応答に `available_layers` の欄が無い＝0）【実機・§8.2】。
2. `sint32` は zigzag: `behavior_id` と `KeyPhysicalAttrs` の全欄。普通の varint で読むと負の値・回転が壊れる。送るときも `behavior_id` は zigzag にする【実機】。
3. `list_all_behaviors` は packed と非 packed の両方を受けられるようにしている（実機は packed）。
4. `get_behavior_details` は、引数を取る動作でも metadata を返さないものがある（External Power・`mouse_move`・`mouse_scroll`）。「引数なし」と決めつけず今の引数を保つ【実機】。
5. 表示名（display-name）を持たない動作は devicetree のノード名で返る（`mouse_move`、`mouse_scroll`、`z_so_off`）【実機】。
6. `set_layer_binding` は引数を検証する。無いレイヤーへの `&mo 99` は INVALID_PARAMETERS（3）で拒否され、RAM も変わらない【実機】。
7. Bluetooth の動作は metadata が 2 組（param1 が定数 4 つの組と、Select・Disconnect＋範囲 0〜5 の組）。param1 の値で param2 の種類が変わる【実機】。
8. `get_keymap` の応答は 2,064 バイト（5 レイヤー × 64 キー）。`keymap.json` にはこれに物理配列と動作の情報を足して保存する。
9. ZMK Studio アプリがポートを開いていると開けない（`StudioError.busy`）。読み終えたらポートを離す。
10. HID usage の上限は Key Press・Layer-Tap 等で keyboard_max 255・consumer_max 4095【実機】。

### 4.5 CI でのビルドと書き込み

1. `config/` 等を変えて main に push すると GitHub Actions の「Build ZMK firmware」が走る（`keymap-drawer/` だけの変更では走らない）。
2. `gh run list -L 3` で run を確かめ、`gh run download <run-id> -D ../firmware/new` で UF2（`eyelash_sofle_left_display.uf2`・`eyelash_sofle_right_display.uf2`）を落とす（`../firmware/` は git の管理外と推測【未確認】）。
3. 書き込む半分をブートローダーにする: キーマップの M2 の位置 39（左手）・46（右手）が Bootloader。押したキーがある側が入る。効かないときはリセットボタンを素早く 2 回。
4. `/Volumes/NICENANO` に該当の UF2 を `cp -X` でコピーする。`could not copy extended attributes ... Device not configured` は書き込み後の再起動によるもので無害。`NICENANO` が消えれば成功。
5. **左右は 1 台ずつ**、どちらが USB から消えたか（左右の USB シリアル番号の違い）で確かめてから書く。「最初に出たドライブに左手用」と順番で書いて左手に右手用を書いた失敗がある（knowledge-base の [[UF2ブートローダー書き込み]]）。
6. 書き込み後、左手の Raw HID の [1]（版）を読んで確かめる。右手は Raw HID が無いので版を外から読めない。

---

## 5. Rust への移植

### 5.1 Swift の構成と境界

- `Package.swift`: `LayerViewerCore`（ライブラリ）← `LayerViewer`（実行ファイル）、`LayerViewerCoreTests`。依存は一方向。
- コアに入っているが純粋でないもの: `StudioClient`（POSIX の open・termios・poll。IOKit は使わない）、`KeymapData.supportDirectory`・`EditJournal.url`（保存場所）、`Clock`（`mach_timebase_info`）、`KeyCodes`（macOS の仮想キーコード）。
- OS に依存する部品はすべて `Sources/LayerViewer/` にある: `HIDLink`（Raw HID）、`SofleKeyboardMonitor`・`KeyCaptureMonitor`（IOHIDManager）、`KeyEventTap`（CGEventTap）、`InputMonitoring`（TCC）、`RecordStore`（ログの書き出し）、`StudioLink`（シリアルの専用キュー）、AppKit の画面一式、`Settings`（UserDefaults）。

terahid では、次の 3 層に分けると移植しやすい（【推測】設計の提案）:

```text
core（OS 非依存の crate）   … レポート v3、protobuf とフレーム、Studio のメッセージ、キーマップの解決、ラベル、
                               HidKey・KeyCapture、EditSession・EditJournal・BulkAssign、Recorder・RecordFormat
transport（OS ごと）        … シリアル（termios / Win32）、Raw HID の受信と購読、キーボード HID の観測、キーイベントの観測
app（GUI・常駐）            … 小窓、編集、メニュー、TCC、署名、設定の保存
```

### 5.2 コア部品の対応表

| Swift（行数） | 責務 | Rust での作り方（案） | 注意 |
|---|---|---|---|
| `LayerReport.swift`（49） | レポート v2/v3 の解釈 | `fn parse(&[u8]) -> Option<LayerReport>`。依存なし | layer 0 は常にアクティブ（`mask \| 1`）。v3 の計測値は 32 バイト以上のときだけ |
| `Studio.swift` の `Proto`（約 90） | varint・length-delimited・zigzag・packed の読み書き | 手書きを推奨（50〜100 行。テストの 16 進列をそのまま使える）。`prost` 等で .proto から生成する案もある（§5.4） | 生成コードにすると、nanopb の「oneof の 0 も送る」「普通の欄の 0 は省く」の区別を意識しにくい【推測】 |
| `Studio.swift` の `StudioClient`（約 150） | フレーム、要求 id、タイムアウト、ポート探索 | フレームの組み立て・取り出し・応答の解釈は純関数（`frame`・`take_frame`・`response`）にし、I/O は trait の後ろへ | 要求 id の違う応答・通知を捨てる。受信バッファの途中の SOF からやり直す。失敗（timeout・io・decode）の後はつなぎ直す |
| `StudioEdit.swift`（289） | 書き込みのメッセージ、動作の metadata、`BindingRules`（引数の組・検証・既定値・編集欄の種類） | そのまま移す。`ParamKind` は enum | metadata の無い動作は検証しない。param1 の値で param2 の組が決まる |
| `HidUsage.swift`（95） | `HidKey`（param ⇄ page・usage・修飾）、`RS(N2)` 等の書き方、分類つきのキーの一覧 | そのまま移す。一覧は `const` の配列 | 修飾の上位 8bit は usage の上限と比べない |
| `KeyCapture.swift`（97） | 押下・解放の列から候補を決める状態機械、擬似の列の書き方 `7:E5+ 7:1F+` | そのまま移す。`parse_feed` も移すと試験と画面確認に使える | 修飾だけのとき「最後に離した修飾がキー」。修飾なしの Esc は取り消し。待ち受け前からの押下の解放は無視 |
| `EditSession.swift`（297） | 保存済みといまの差、`edits.jsonl` の行と「元に戻す」の選び方、一括の割り当て、選択、控え、回転したキーの当たり判定 | `serde` で同じ JSON の形にする（§5.6）。`BulkAssign::run` は送る関数をクロージャで受ける | `EditRecord.op` と `revertOf` は省略可（旧い行に無い）。一括の戻しは全部か無し（Q17） |
| `Recorder.swift`（235） | 3 か所の観測の突き合わせ、長押し・配送の遅れ・キーボードの停止・設定の保存 | 時刻を外から渡す設計のまま移す（試験で時間を進められる） | 判定は発生時刻の順に並べ直して行う（受け取った順は誤る）。同じ内容の定期レポートは記録に残さない |
| `RecordFormat.swift`（60） | `events.log`・`incident` の 1 行の文言 | 文言を変えない（過去の記録と比べるため） | 時刻の形 `yyyy-MM-dd HH:mm:ss.SSS` |
| `Labels.swift`（150） | 動作＋引数 → 画面のラベル。US / JIS の文字表 | 表ごと移す | 動作を**表示名の文字列**で分岐している（ZMK v0.3 の名前に依存。§8.3） |
| `KeyCodes.swift`（75） | HID usage ⇄ macOS 仮想キーコード（kVK_*）、`Clock` | macOS 用のモジュールへ。Windows・Linux は別の表 | CGEvent の timestamp の単位が環境で違うので `Clock::normalize` で現在に近い解釈を採る |
| `Keymap.swift`（35） | アクティブなレイヤーの解決、透過の扱い、位置 → HID usage | そのまま移す | layer id は 32 未満だけ（マスクが 32 bit） |

### 5.3 OS 依存の部品（macOS）

| 部品 | Swift での実装 | Rust で作るときの要点 |
|---|---|---|
| Raw HID の受信と購読（`HIDLink`） | IOHIDManager、Usage Page `0xFF60`/Usage `0x61` で照合。`IOHIDDeviceRegisterInputReportWithTimeStampCallback`（カーネルの時刻つき）。購読の要求 `IOHIDDeviceSetReport` は**同期**なので専用のシリアルキューで送り、応答待ちの間は重ねない | 同期の送信をメインスレッド（UI・入力の処理）で呼ばない。`IOHIDDeviceSetReportWithCallback` は、このアプリでは以後の入力レポートが届かなくなった（単体のプログラムでは届く。原因不明）。記録に使うなら受信時刻はカーネルの時刻（mach の刻み）を取れる API にする |
| キーボード HID の観測（`SofleKeyboardMonitor`） | IOHIDManager、VID/PID＋Usage 1/6、`kIOHIDOptionsTypeNone`（横取りしない）、`IOHIDValueGetTimeStamp` | 入力監視の許可が要る。**`IOHIDManagerOpen` の失敗をすべて「許可が無い」と扱っている**（§9.2 の落とし穴） |
| 全キーボードの観測（`KeyCaptureMonitor`） | 待ち受け中だけ開く。Usage 1/6 と 0x0C/1。相対値・0/1 以外の値は捨てる。`kIOReturnExclusiveAccess` は成功として続ける | 専有されている機器（Karabiner が専有する内蔵キーボード等）があると `IOHIDManagerOpen` は 0xe00002c5 を返すが、他の機器は開けている |
| キーイベントの観測（`KeyEventTap`） | `CGEvent.tapCreate(.cgSessionEventTap, .headInsertEventTap, .listenOnly, keyDown|keyUp)`。止められたら（`tapDisabledByTimeout`・`ByUserInput`）再開。autorepeat の欄を読む | 入力監視の許可が要る（読むだけ）。書き換え・破棄するタップはアクセシビリティの許可（別物） |
| キー入力の飲み込み（`Editor.swift`） | `NSEvent.addLocalMonitorForEvents`（keyDown・keyUp・flagsChanged）で nil を返す。HID で確定した後も、押したキーを離し終えて 0.2 秒（最長 5 秒）まで続ける | HID のコールバックは同じ押下の NSEvent より先に届きうる（確定した瞬間にやめると Return が「割り当て」を押す）【推測】 |
| 小窓 | `NSPanel(styleMask: [.borderless, .nonactivatingPanel])`、`level = .floating`、`collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]`、`hidesOnDeactivate = false`、`isMovableByWindowBackground` | 「入力中のアプリからフォーカスを奪わない」が必須の要件。Rust の汎用ウィンドウ crate でこの組み合わせが作れるかは【未確認】。objc2 系で NSPanel を直接作る案が確実と見る【推測】 |
| メニューバー | `NSStatusItem`（`⌨`、未保存で `⌨•`） | terahid の常駐の器に合わせる |
| 入力監視の許可（TCC） | `IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)`、`IOHIDRequestAccess`、3 秒ごとに調べて許可されたら自動で開始。設定画面 `x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent` | 許可は署名とバンドル ID にひも付く（§7.3） |
| 署名 | `build.sh` が、Xcode のアカウントで作られる Apple の開発用の署名証明書があればそれで、無ければ ad-hoc で署名 | ad-hoc だと作り直すたびに許可を出し直しになる【推測・一般に知られた挙動】。開発用の証明書では許可が残った【実機】 |
| ログイン時に起動 | `SMAppService.mainApp` | |
| 設定 | `UserDefaults`（ドメイン `com.ikotera.layerviewer`） | §9.3 |
| シリアル | POSIX（コアの `StudioClient`）。専用のシリアルキュー `StudioLink` で UI の外 | 編集の窓を開いている間だけ開き、閉じたら離す |

### 5.4 crate の候補（すべて候補・本プロジェクトでは未検証）

| 用途 | 候補 | メモ |
|---|---|---|
| Raw HID | `hidapi`（macOS では IOHIDManager を使う）／IOKit を直接（`io-kit-sys`・`core-foundation`、または `objc2-io-kit` 系） | `hidapi` の読み取りはカーネルの時刻を返さない【推測】。表示だけなら足りるが、記録（発生時刻の順の判定）には IOKit 直叩きが要る見込み |
| キーボード HID の観測 | IOKit を直接（同上） | 値ごとのコールバックと `IOHIDValueGetTimeStamp` が要る |
| キーイベントの観測 | `core-graphics`（`CGEventTap`） | 利用者の別の Rust アプリ（どこでもポップアップ辞書）で `CGEventTap` を使った実績がある（knowledge-base の [[CGEventTapによる追加マウスボタンの横取り]]）。本プロジェクトでは未検証 |
| シリアル | `serialport`／`libc`・`nix` で termios を直接 | Swift は raw モード・非ブロッキング・poll。どちらでも同じことはできる【推測】 |
| protobuf | 手書き（推奨）／`prost`／`quick-protobuf` | 使うメッセージは 15 種類程度。依存を増やさない方針（terahid の WISHLIST）にも合う |
| JSON | `serde`・`serde_json` | `keymap.json`・`edits.jsonl` の互換（§5.6） |
| AppKit | `objc2`・`objc2-app-kit`・`objc2-foundation` | NSPanel・NSStatusItem・ローカルのイベントモニター |
| その他 | `uuid`（操作の id）、`time` 等（時刻の文字列） | |

### 5.5 単体テストとフィクスチャの移し方

- [Tests/LayerViewerCoreTests/Fixtures.swift](https://github.com/ikotera/zmk-sofle/blob/main/layer-viewer-mac/Tests/LayerViewerCoreTests/Fixtures.swift) に、実機（Eyelash Sofle、ZMK v0.3、2026-12-09）で記録した Studio RPC の応答フレーム（エスケープを外した `Response` 全体、16 進の文字列）がある。**言語に依存しないので、そのまま Rust のテストに貼れる。**

| 名前 | 中身 | 要求 id |
|---|---|---|
| `checkUnsavedFalse` / `checkUnsavedTrue` | `0a0608022a021800` / `0a0608242a021801` | 2 / 36 |
| `setLayerBindingOk` / `setLayerBindingInvalid` | OK / INVALID_PARAMETERS（無いレイヤーへの MO） | 34 / 37 |
| `discardOk` | `discard_changes` の true | 39 |
| `listAllBehaviors` | 動作 28 個（packed） | 4 |
| `detailsKeyPress`・`detailsLayerTap`・`detailsBluetooth`・`detailsMouseMove`・`detailsNone` | 引数の種類（hid_usage・layer_id・2 組の定数と範囲・metadata なし・引数なし） | 12・17・29・6・8 |
| `getKeymap` | `get_keymap`（2,064 バイト。M0〜M4 × 64 キー、`max_layer_name_length` 20、`available_layers` の欄なし） | 3 |

- 他のテストの入力（Raw HID のレポートの組み立て、記録の時刻の列、`edits.jsonl` の実際の行、擬似の HID の列）も、`CoreTests.swift`・`KeyCaptureTests.swift`・`BulkEditTests.swift`・`StudioEditTests.swift` に値で書いてある。同じ値で Rust の期待値を書ける。
- 実機のテストは環境変数で門を付けている（`LAYERVIEWER_DEVICE_TEST=1 swift test --filter DeviceTests`。M4 の位置 1・2 を RAM だけで変えて `discard_changes` で戻す。`save_changes` は送らない。`LAYERVIEWER_DEVICE_DUMP=<ファイル>` で応答を 16 進で書き出す）。Rust でも `#[ignore]` か環境変数で同じ門を付け、新しいメッセージ（`add_layer` 等）は実機で一度記録してからフィクスチャにする。

Rust で書くときの形の例（【推測】スケッチ。動かしていない）:

```rust
#[test]
fn check_unsaved_true() {
    let msg = hex("0a0608242a021801");                       // Fixtures.checkUnsavedTrue
    let fields = studio::response(&msg, 36, Subsystem::Keymap).unwrap().unwrap();
    assert!(keymap::parse_bool(&fields, 3).unwrap());
}
```

### 5.6 データファイルの形式（互換を保つなら）

| ファイル | 形式 | 書き手 |
|---|---|---|
| `~/Library/Application Support/LayerViewer/keymap.json` | `KeymapData` の JSON（`savedAt`（Swift の既定の Date の数値）・`keys`（width・height・x・y・r・rx・ry）・`layers`（id・name・bindings（behaviorId・param1・param2））・`behaviors`（id の文字列 → 表示名）・`behaviorDetails`（省略可）） | 取得・保存・破棄のたび |
| 同 `edits.jsonl` | 1 行 1 キー。`id`・`time`（ISO 8601）・`layerId`・`layerName`・`position`・`before`・`after`・`revertOf`（省略可）・`op`（省略可、v1.5.0〜）。キーは名前順 | 「保存」の直前 |
| 同 `keymap-backup-<yyyyMMdd-HHmmss>.json` | `KeymapData` の整形 JSON | 各窓での最初の割り当ての直前 |
| `~/Library/Logs/LayerViewer/events.log` | 1 行 1 件（`RecordFormat.line`） | 記録中ずっと |
| 同 `incident-<日時>.log` | 異常のときの直前 20 秒の観測（発生順、相対秒、届くまでの遅れ） | 異常リピート（キーボード内部で押下中を除く）・印・キーボードの停止 |

- 記録に残るのはキーの番号と時刻だけで、文字列は組み立てない。とはいえ打鍵の並びは復元しうるので、記録ファイルを公開リポジトリ・共有先に置かない。

---

## 6. トラブルシューティングの知見

### 6.1 キーリピートが止まらない問題

**経緯**

| 時期 | 出来事 | 分かったこと |
|---|---|---|
| 10-13 | 記録機能（v1.1.0）を作る | リピートを作るのは macOS。アプリ（ATOK・VSCode）も Karabiner も作らない。Karabiner は Sofle を横取りしていない |
| 10-14 01:05 | `u` が 9 回リピート（v1.1.0 の記録） | macOS は `u` の解放を約 1.2 秒受け取れず、その間 WindowServer が約 83 ms ごとにリピート。まとめて届いたのは右手のキー。記録アプリ自身も同じ 1.2 秒止まり、受け取った時刻で判定して誤った |
| 10-14 | v1.1.1: カーネルの時刻で記録し、発生順に判定。購読の要求を専用キューへ | 同期の `IOHIDDeviceSetReport` がキーボードの無応答でメインスレッドを止めていた可能性【推測】 |
| 10-14 23:52 | `e`（左手）が 8 回リピート | 配送の遅れは無い。`e` の解放は**キーボード内部（左手）の時点で**約 0.9 秒遅れ、その間の右手のキーも同じ瞬間にまとめて出た → 左手のシステムワークキューが止まった【推測】 |
| 10-15 | v1.2.0・ファームウェア v3: キューの遅れと設定の保存を計測。`CONFIG_ZMK_SETTINGS_SAVE_DEBOUNCE=3600000` | RGB の自動消灯は無操作と再開のたびに保存を予約し、RGB がオンなら実際にフラッシュへ書く【ソース】 |
| 10-15〜12-01 | v3 は CI でビルド済みだったが左手に入っていなかった | 書き込み後に [1] の版を確かめる手順を足した |
| 12-01〜12-09 | v3 を左右に書き込んで 8 日間 | Sofle 由来の文字キーの異常リピートは 0 回（書き込み前は打鍵する日に 1 日 1〜7 回、10-13〜11-30 で計 70 回程度）。RGB の保存は毎回 600〜602 ms |

**結論（推測を含む）**: 左手のシステムワークキューで走る設定の保存（RGB の状態、約 600 ms）が打鍵中に重なると、左手自身のキーの読み取りと右手から届いたキーの処理が止まり、解放が遅れて macOS がリピートし続ける。保存を 1 時間後にまとめる対策で解消した可能性が高い。

**未解決の矛盾**: 約 600 ms の保存がシステムワークキューで走っているはずなのに、「キーボードの停止」（キューの遅れ 150 ms 以上）が一度も記録されていない。

- 可能性 A: 計測用の仕事（probe）が動いていない。無操作時の遅れは常に 0 ms で、動いていて 0 なのか区別できない。
- 可能性 B: 600 ms の大半はキューを止めずに待っている（その場合は結論を見直す）。
- 確かめ方の案: レポートの予約領域 [3] に probe の実行回数の下位 8 bit を入れて増えるか見る。保存の直前直後の遅れを別に記録する。

**根本対策の案（未着手）**: ZMK をフォークして、RGB の自動点灯・消灯では保存しない、または設定の保存を低優先度のワークキューで行う。ZMK main（2026-10 時点）も同じ作りで上流では直っていない【ソース】。

**terahid への含意**: 利用者はこの調査のために記録を使い続けている（§9）。記録の判定の表（キーボード内部・Mac の HID・macOS の組み合わせ）は PLAN §4.2。

### 6.2 はまりどころ

| 落とし穴 | 対処 | 出自 |
|---|---|---|
| `IOHIDDeviceSetReport` は同期で、相手が応答しないと呼び出し元を止める | 専用のシリアルキューから送り、応答待ちの間は重ねない | S2 |
| `IOHIDDeviceSetReportWithCallback` に替えると、このアプリでは以後の入力レポートが届かなくなった（単体のプログラムでは届く。原因不明） | 使わない。Rust で同等の API を使うなら最初に確かめる | S2 |
| コールバックで受け取った時刻で判定すると、アプリが止まったときに順序を取り違える | `IOHIDValueGetTimeStamp`・入力レポートの時刻つきコールバック・CGEvent の timestamp（カーネルの時刻）を使い、発生順に並べ直す | S2 |
| CGEvent の timestamp の単位が環境で違う（ナノ秒とされるが mach の刻みのことがある） | 現在時刻に近い方の解釈を採る（`Clock.normalize`） | S1 |
| 全キーボードを IOHIDManager で開くと、Karabiner が専有する内蔵キーボードのせいで `kIOReturnExclusiveAccess`（0xe00002c5） | 成功として続ける。専有された機器の入力は Karabiner の仮想キーボードから届く【推測】 | S5 |
| CGEvent で送った擬似のキーは IOHIDManager に届かない | HID を読む画面は、コールバックと同じ関数へ擬似の列を流す入口を作って試す | S5 |
| 画面収録の許可が無く `screencapture -l` が使えない | ビューをオフスクリーンで PNG にする。AppKit では窓の背景が透明になるので先に `windowBackgroundColor` で塗る | S1・S4 |
| 許可を出した後の「終了して再度開く」で、同じバンドル ID の別の場所のアプリが開いた | 許可を出す前にインストール先へ入れ替えてから起動する | S1 |
| zsh で `log` が別のコマンドに隠れる | `/usr/bin/log show`（時刻の指定は秒まで） | S2 |
| ファームウェアを書いたつもりで旧版のままだった | 書き込み後にレポートの [1] を読む | S3 |
| UF2 のコピーで `Device not configured` | 書き込み後の再起動によるもので無害 | 初期構築 |
| ZMK の `SYS_INIT` に `zephyr/init.h` が要る（無いと分かりにくいエラー） | インクルードする | S0 |
| 32 bit の稼働時間（`k_uptime_get_32`）の比較 | 差を符号付きで見る（約 49 日で一周） | S0 |
| 右手からのイベントの待ち行列（既定 5）はあふれると黙って捨てる | 16 に広げた | S0 |
| Studio のポートが複数に見える（CDC ACM 2 本 × `cu`/`tty`） | `core.get_device_info` に応答するものを使う | 初期構築 |
| Swift の合成 Codable の Optional | `decodeIfPresent`・`encodeIfPresent`。JSON Lines に欄を足しても旧い行を読める。Rust では `#[serde(default, skip_serializing_if = "Option::is_none")]` に当たる【推測】 | S6 |
| NSStackView の distribution の既定は `.gravityAreas` | 伸ばすなら `.fill` と hugging priority | S4 |

### 6.3 計測の仕方と実測値（比較の基準）

| 項目 | 計測方法 | 上限（PLAN §11.1） | 実測 |
|---|---|---|---|
| メモリ（phys_footprint） | `footprint <pid>` | 35 MB | v1.0.0: 20〜22 MB（ピーク 23〜29）、v1.1.0 記録中: 23 MB（ピーク 29）、v1.4.0: 22 MB（ピーク 29）、v1.5.0: 27→26 MB（**ピーク 37 MB、上限超え。原因未確認**） |
| 無操作時の CPU | `ps -o time=` の 10 秒の増分 | 0.1 秒 | 0.06〜0.08 秒（各版） |
| 打鍵中の CPU | 同上（利用者の打鍵中） | ― | 0.46〜0.75 秒（v1.1.1。大半は押下キーのハイライトで全キーを描き直す処理。`sample` で確認） |
| バイナリ | `ls -l`（release） | 2 MB | v1.1.0: 0.5 MB → v1.3.0: 1.0 MB → v1.5.0: 1.1 MB（1,170,320 バイト） |
| キーボードの設定の保存 | ファームウェアの `--wrap=settings_save_one`、Raw HID [26..31] | ― | RGB の状態の保存が 600〜602 ms |
| システムワークキューの遅れ | ファームウェアの probe、Raw HID [24..25] | 150 ms で「停止」 | 無操作時は常に 0 ms（§6.1 の矛盾） |
| macOS のリピートの間隔 | 記録・`/usr/bin/log show` | ― | 約 83〜84 ms |

- 打鍵中の描画は全キーを描き直している。terahid で描画が重くなるなら、押下キーだけを描き直す余地がある。

---

## 7. terahid（Karabiner の置き換え）で特に注意すること

terahid は Karabiner-Elements を置き換える予定なので、Layer Viewer で見てきた「専有」と「観測」の関係がそのまま設計の制約になる。

### 7.1 いまの環境の事実

- Karabiner-Elements は内蔵キーボードを専有している（他のアプリが `IOHIDManagerOpen` で全キーボードを開くと `kIOReturnExclusiveAccess`）【実機】。照合された機器は Eyelash Sofle（2）・Karabiner の仮想キーボード（2）・内蔵キーボード（2、開けない）・Touch Bar・ヘッドセット【実機】。
- Sofle は Karabiner に横取りされていない。ZMK のマウスキーで「キーボード兼ポインティングデバイス」に見え、Karabiner はこの種の機器を既定で横取りしない。`/var/log/karabiner/core_service.log` に Sofle の grabbed 行が無い（2026-10-13）、または `karabiner_cli --list-connected-devices` の `is_pointing_device` で確かめられる【実機】。
- そのため、Layer Viewer の「Mac の HID」（`SofleKeyboardMonitor`）は Sofle を直接読めている。macOS のキーイベント（イベントタップ）は全キーボードの合成で、Karabiner を通った内蔵キーボードの入力も混ざる。

### 7.2 terahid の設計が記録に与える影響（推測を含む）

| terahid のやり方 | Layer Viewer の記録・機能への影響 |
|---|---|
| Sofle のキーボードのインターフェースを専有して（seize）リマップする | `SofleKeyboardMonitor` の `IOHIDManagerOpen` が失敗し、**いまのコードでは記録全体が止まり、「入力監視の許可が必要」という誤った案内を出し続ける**（§9.2）【ソース】。Raw HID（別のインターフェース）は影響を受けない見込み【推測】 |
| 仮想キーボード（Karabiner と同じ DriverKit の仕組み等）へ出し直す | macOS のリピートは仮想キーボードの押下で作られる。イベントタップに届くのは仮想キーボードの入力になり、記録の「Mac の HID」と「macOS」の間に terahid の処理が挟まる。判定の表（PLAN §4.2）の 3 列目の意味が変わるので、terahid の内部の押下・解放も記録の観測点に足すべき【推測】。DriverKit の仮想機器は署名の権限（entitlement）とシステム拡張の承認が要る【推測】 |
| 能動的な CGEventTap で書き換え・破棄・合成 | アクセシビリティの許可が要る。合成した keyDown は macOS が自動でリピートしない可能性があり、リピートを自前で作る必要が出るかもしれない【推測・未確認】。Layer Viewer の読むだけのタップ（`headInsertEventTap`）とどちらが先に見るかで、記録に入る値（書き換え前か後か）が変わる【推測】 |
| 全キーボードの観測（キーを押して割り当て） | terahid 自身が専有した機器の入力は、terahid の中から渡す必要がある。Layer Viewer の `kIOReturnExclusiveAccess` を成功として続ける処理はそのまま必要 |

### 7.3 入力監視の許可と署名

- 読むだけの HID とイベントタップは入力監視（`kTCCServiceListenEvent`）、書き換え・合成はアクセシビリティ。ベンダー定義の Raw HID には許可が要らなかった【実機】。
- 許可は署名とバンドル ID にひも付く。開発用の証明書で署名すると作り直しても許可が残った【実機】。ad-hoc 署名では作り直しのたびに出し直しになる【推測】。
- terahid は別のバンドル ID になるので、許可は新たに要る。Layer Viewer の許可は terahid に引き継がれない。

---

## 8. 未実装事項

### 8.1 メインの GUI と編集の GUI の統合（メインの GUI からキーを編集）

**いまの作り**: 常駐の小窓（`KeyboardView`、nonactivating の NSPanel、Raw HID で追従）と、編集の窓（`EditorWindowController`、通常の窓、Studio RPC で読み書き）は別物。描き方は `KeyPainter` に共通化済み。編集の窓はメニューの「キーマップを編集…」で初めて開くときに作る（常駐中のメモリを増やさないため）。

**実現に必要なこと**

1. 小窓に「編集モード」を設け、そこでだけキーの選択（クリック・Shift＋クリック）と編集欄（動作・引数・キーを押して割り当て・保存・破棄・元に戻す）を出す。
2. 表示中のレイヤーの決め方を 2 つ持つ: 追従（Raw HID のレイヤー状態で解決した結果。透過は下のレイヤーの値）と固定（タブで選んだレイヤーの割り当てをそのまま描く）。**編集は固定のときだけ**にする。追従のまま編集すると、表示されている値（下のレイヤーから落ちてきた値）と、書き込み先のレイヤー・位置が食い違う。
3. フォーカス: 小窓は「入力中のアプリからフォーカスを奪わない」が要件で、編集の欄（ポップアップ・数値）とキーの飲み込みはキー入力を受ける窓が要る。編集モードに入るときだけキーを受ける窓に切り替える（NSPanel の `becomesKeyOnlyIfNeeded` 等、またはモード中だけ別の窓）か、編集欄だけを別の小さな窓にする。どちらがよいかは【未確認】。
4. シリアルポート: いまは編集の窓を開いている間だけ開く。統合後も「編集モードの間だけ開き、終えたら離す」を保つ（ZMK Studio アプリと同時に使えないため）。
5. 未保存の状態: 小窓に出す表示（いまの「未保存の編集あり」・メニューバーの `⌨•`）と、編集モードを抜ける・アプリを終える時の「保存／破棄／キャンセル」を 1 か所にまとめる。
6. 割り当ての反映: いまは割り当てた値を小窓の表示へすぐ反映し、`keymap.json` へはフラッシュと同じになったときだけ書く。統合しても同じ規則にする。
7. 小窓のサイズ: 編集欄の高さ（いまは 252 で固定）を足すと小窓が大きくなる。編集モードの間だけ広げる。

**制約**: キー入力の飲み込みはキーを受ける窓でしか効かない（ローカルのイベントモニター）。待ち受け中に他のアプリへ切り替わったら取り消す、という今の規則は統合後も要る。

### 8.2 レイヤーの追加・削除

**RPC があるか（確かめた結果）**

- zmk-studio-messages の [proto/zmk/keymap.proto](https://github.com/zmkfirmware/zmk-studio-messages/blob/main/proto/zmk/keymap.proto)（main、2026-12-12 に取得）にある【ソース】:

| 要求（keymap サブシステム） | 中身 | 応答 |
|---|---|---|
| `move_layer = 8` | `{ uint32 start_index = 1; uint32 dest_index = 2 }` | `{ Keymap ok = 1 \| MoveLayerErrorCode err = 2 }`（GENERIC 1、INVALID_LAYER 2、INVALID_DESTINATION 3） |
| `add_layer = 9` | `{}`（空） | `{ AddLayerResponseDetails ok = 1 { uint32 index = 1; Layer layer = 2 } \| AddLayerErrorCode err = 2 }`（GENERIC 1、NO_SPACE 2） |
| `remove_layer = 10` | `{ uint32 layer_index = 1 }` | `{ RemoveLayerOk ok = 1 {} \| RemoveLayerErrorCode err = 2 }`（GENERIC 1、INVALID_INDEX 2） |
| `restore_layer = 11` | `{ uint32 layer_id = 1; uint32 at_index = 2 }` | `{ Layer ok = 1 \| RestoreLayerErrorCode err = 2 }`（GENERIC 1、INVALID_ID 2、INVALID_INDEX 3） |
| `set_layer_props = 12` | `{ uint32 layer_id = 1; string name = 2 }` | enum: OK 0、ERR_GENERIC 1、ERR_INVALID_ID 2 |

- ZMK v0.3 で使えるか: ZMK v0.3 の manifest が固定する zmk-studio-messages（`6cb4c283`）の `keymap.proto` にも `add_layer`・`remove_layer`・`available_layers` がある。ZMK 側も v0.3 ブランチの `app/src/studio/keymap_subsystem.c` に `move_layer`・`add_layer`・`remove_layer`・`restore_layer`・`set_layer_props` のハンドラーがあり、`CONFIG_ZMK_STUDIO` で有効になる `ZMK_KEYMAP_LAYER_REORDERING` が実装を入れる【ソース】。**実機で送ったことはない**【未確認】。

**レイヤー数の上限と予備のレイヤー**

- ZMK はレイヤーの記憶域をビルド時に確保する。`ZMK_KEYMAP_LAYERS_LEN` は keymap の子ノードの数で、Studio が有効なビルドでは `status = "reserved"` のノードも数える【ソース: `app/include/zmk/keymap.h`】。ZMK の文書（`docs/docs/features/studio.md`）も「Studio で使えるレイヤーは標準のキーマップで定義した数だけ。増やすには `status = "reserved"` の空のレイヤーを足す」と書いている。
- `add_layer` は、並び（`keymap_layer_orders`）の空きに未使用の id を入れるだけで、空きが無ければ `-ENOSPC`（NO_SPACE）【ソース: `app/src/keymap.c`】。
- いまのキーボード: `config/eyelash_sofle.keymap` のレイヤーは 5 つ（devicetree の名前は LAYER0・layer1〜layer4、Studio で M0〜M4 に改名済み）で、`reserved` は無い。実機で記録した `get_keymap` の応答（`Fixtures.getKeymap`）には `available_layers` の欄が無く（proto3 では 0 が省かれる）、`max_layer_name_length` は 20【実機の記録を解読】。→ **いまのファームウェアでは `add_layer` は NO_SPACE になる**【推測。ソースと応答から。送ってはいない】。
- 追加できるようにするには、`config/eyelash_sofle.keymap` に `status = "reserved"` の空のレイヤーを必要な数だけ足して、ファームウェアを作り直して左右に書き込む（左手だけで足りるかは【未確認】。キーマップは central が持つので左手だけで足りると推測）。
- 上限: レイヤー状態の型は `uint32_t`（`zmk_keymap_layers_state_t`）なので、レイヤーは 32 が上限と見る【ソース・推測】。Raw HID の [4..7] も 32 bit、Layer Viewer の `activeIndices` も `id < 32` だけを見る。予備のレイヤーはフラッシュと RAM（レイヤー数 × キー数 × 割り当ての大きさ）を使う。nRF52840 で何枚まで現実的かは【未確認】。

**実現に必要なこと**

1. コア: 5 つの要求の組み立てと応答の解釈（oneof の ok / err）。`Keymap` の `available_layers`・`max_layer_name_length` を読む（いまは捨てている）。実機で応答を記録してフィクスチャにする。
2. **index と id の区別**: `remove_layer` と `move_layer` は index（並び順）、`restore_layer`・`set_layer_props`・`set_layer_binding` は id。Raw HID のレイヤー状態は id 単位、[2] は index。削除・並べ替えの後は id と index がずれる。Layer Viewer は表示も編集も id で照合しているので、その規則を守る。
3. 削除の取り消し: 削除前の id と index を覚えておけば `restore_layer` で戻せる（未保存のうち）。保存後の取り消しを `edits.jsonl` のような記録で行うなら、レイヤーの操作の行（追加・削除・名前・並べ替え）を足す必要がある。
4. 他のキーからの参照: 削除したレイヤーを指す `&mo`・`&lt`・`&tog` 等が残る。削除前に参照しているキーを数えて知らせる。削除後にそのレイヤー id がどう扱われるか（押すと何が起きるか）は【未確認】。
5. 未保存の扱い: 追加・削除も RAM だけで、`save_changes` までフラッシュに書かれない（応答のたびに `unsaved_changes_status_changed` の通知が出る）【ソース】。いまの「保存・破棄」の流れに乗せる。
6. 表示: 小窓のレイヤーの欄（チップ）と編集のタブは、レイヤー数が変わっても崩れないようにする。

### 8.3 別の自作キーボードに備えた設計（拡張性）

**キーボード固有の前提が埋め込まれている場所**

| 前提 | 場所 | 内容 |
|---|---|---|
| VID/PID `0x1D50`/`0x615E` | `Sources/LayerViewer/Capture.swift` の `SofleKeyboardMonitor.vendorId`・`productId` | 記録の「Mac の HID」。**ZMK の既定値なので、ZMK のキーボードを 2 台つなぐと区別できない** |
| Raw HID の Usage Page `0xFF60`/Usage `0x61` | `App.swift` の `HIDLink.start`、`../layer-viewer/index.html` | VID/PID で絞っていない。QMK・VIA のキーボードも同じ値を使うのが一般的【推測】。先頭 `0x4C` で別物を捨てている |
| レポートの形（`0x4C`、版 2/3、32 バイト、128 キー、計測値の位置） | `LayerViewerCore/LayerReport.swift`、`../src/layer_report.c`（`LAYER_REPORT_MAX_KEYS 128`） | 129 キー以上のキーボードは押下キーを送れない |
| レイヤーは 32 まで | `Keymap.swift`（`id < 32`）、レポートの [4..7] | §8.2 |
| Studio のポートの選び方 | `Studio.swift` の `StudioClient.connect()` | `/dev/cu.usbmodem*` を名前順に試して最初に応答したもの。キーボードを特定していない |
| 保存場所が 1 台分 | `Studio.swift` の `KeymapData.cacheURL`、`EditSession.swift` の `EditJournal.url`・`KeymapBackup` | `keymap.json`・`edits.jsonl` が 1 つずつ。小窓の位置・大きさも 1 組（`UserDefaults` の `origin`・`unit`） |
| 動作の表示名 | `Labels.swift`（`"Key Press"`・`"Layer-Tap"`・`"mouse_move"`・`"z_so_off"` 等）、`Keymap.swift`（`"Transparent"`・`"Key Press"`・`"Layer-Tap"`・`"Mod-Tap"`） | ZMK v0.3 の表示名と、このキーボードの devicetree のノード名に依存 |
| 分割・左手 USB の前提 | `Studio.swift` の `StudioError.noPort` の文言、`App.swift` の「左手を USB 接続し…」、`RecordFormat.swift` の「左手のキー処理」、`Recorder.swift` の判定文 | 一体型・別の構成では文言と判定の意味が変わる |
| 名前・位置の決め打ち | `Tests/LayerViewerCoreTests/DeviceTests.swift`（レイヤー名 `"M4"`、位置 1・2）、`App.swift` の `runSnapshot`（`"M4"`、位置 1・30・7 等） | 試験・画面確認用 |
| 「Sofle」の文言 | `Editor.swift` の待ち受けの注意書き | |
| ホストの配列 US / JIS、macOS のキーコード | `Labels.swift`、`KeyCodes.swift` | キーボードではなく OS 側の前提。Windows・Linux では表を分ける |
| 一般化済みのもの | 物理配列（キーの数・位置・回転）、レイヤーの数と名前、動作の一覧と引数の種類 | すべて実行時にキーボードから読む。描画・当たり判定・編集欄はキー数・配列に依存しない |
| ファームウェアのモジュール | `../src/layer_report.c` | ZMK のイベント（`position_state_changed`・`layer_state_changed`）と zmk-raw-hid だけに依存し、ボード固有の記述は無い。別の ZMK キーボードにもモジュールとして入れられる見込み【推測】 |

**デバイスの抽象化の案（【推測】設計の提案）**

```rust
/// キーボード 1 台の定義。設定ファイル（TOML 等）か、つないだ機器の情報から作る
pub struct DeviceProfile {
    pub key: DeviceKey,                 // 保存場所・設定を分ける鍵（製品名＋シリアル番号のハッシュ等）
    pub display_name: String,
    pub usb: UsbMatch,                  // VID/PID＋製品名（＋必要ならシリアル番号）
    pub raw_hid: Option<RawHidSpec>,    // usage page・usage・識別子 0x4C・対応する版
    pub studio: Option<StudioSpec>,     // シリアルの探し方（USB の機器にひも付いたポートだけを試す）
    pub topology: Topology,             // 一体型 / 分割（どちらが central か、文言に使う）
}

pub trait LayerSource {                 // レイヤーと押下キーの通知（Raw HID v3、将来の別形式）
    fn subscribe(&mut self, on: Box<dyn FnMut(LayerReport, Timestamp)>);
}

pub trait KeymapBackend {               // キーマップの読み書き（ZMK Studio RPC。将来 VIA・Vial 等）
    fn read(&mut self) -> Result<Keymap>;
    fn set_binding(&mut self, layer_id: u32, pos: u32, b: Binding) -> Result<SetResult>;
    fn add_layer(&mut self) -> Result<AddLayer>;
    fn remove_layer(&mut self, index: u32) -> Result<()>;
    fn save(&mut self) -> Result<()>;
    fn discard(&mut self) -> Result<()>;
}
```

- ZMK のキーボードは VID/PID が同じなので、**機器の特定は製品名とシリアル番号**（USB のディスクリプタ、または Studio の `core.get_device_info` の `name`・`serial_number`）で行う。Studio のシリアルポートも、IOKit で USB の機器にひも付いた CDC ACM だけを試すと、別のキーボードのポートを誤って開かない。
- 保存場所はキーボードごとに分ける（例 `.../<DeviceKey>/keymap.json`、`edits.jsonl`、小窓の位置）。
- 動作の分岐は表示名の文字列ではなく、`get_behavior_details` の metadata（引数の種類）を優先し、表示名の表は ZMK の版ごとの差し替えにする。
- レポートは版で分岐できる形を保つ（[1] の版）。キー数を増やすなら v4 として [8..] の長さを変え、両方を読めるようにする。
- 記録（`Recorder`）は「観測点の組」を外から渡す形にすると、一体型・別のキーボード・terahid 内部の観測点（§7.2）を足せる。

### 8.4 その他の未解決・未確認

| 項目 | 状態 |
|---|---|
| Bluetooth 接続時（USB を外したとき）に Raw HID とキーボードの HID を受け取れるか | 【未確認】。Studio RPC は USB シリアルだけ（BLE の Studio 転送は使っていない） |
| 画面の操作の通し（クリックでの割り当て・保存・破棄・元に戻す、Shift＋クリック、実キーでのキーを押して割り当て、閉じる・終了時の確認） | 【未確認】。RPC は実機、画面は PNG で別々に確かめた |
| `save_changes` の実機の応答 | 【未確認】（保存を禁じたため。.proto から組んだ値で単体テスト） |
| metadata の無い動作（External Power・`mouse_move`・`mouse_scroll`）の割り当てをキーボードが受け付けるか | 【未確認】 |
| メモリのピーク 37 MB（v1.5.0、上限 35 MB） | 【未確認】。S6 の変更は編集の窓を開くまで動かないので、起動直後の揺れと推測 |
| §6.1 の矛盾（probe が動いているか） | 未解決 |
| 内蔵キーボードの入力が Karabiner の仮想キーボード経由で届くこと、Sofle のメディアキーが Usage Page 0x0C の値として届くこと | 【推測】 |
| combo に使うキーで押下の通知が遅れるか | 【未確認】 |
| 送信の途中で USB が外れたときの一括の割り当ての表示 | 【試験】（文言）＋コードを読んだだけ |
| インストール先（`~/Applications` のまま。dotfiles の規約は `/Applications`） | PLAN §9 Q7 で `~/Applications` のままと判断。移すと入力監視の許可の出し直しが要る見込み |
| 記録機能の扱い（原因が分かったら既定でオフにするか） | PLAN §9.2 Q5 で未決 |
| ZMK v0.4 以降へ上げる | ボード定義の HWMv2 への移行が要る見込み【推測】 |

---

## 9. 移行の注意

### 9.1 並存させる

- 利用者は Layer Viewer を常駐させてキーリピートの記録を取り続けている。**terahid が同等（表示・記録・編集）になるまで Layer Viewer を止めない・消さない。**
- 記録の判定・文言（`events.log` の 1 行の形）を terahid で変えるなら、過去の記録と比べられるよう対応を残す。
- terahid で同じ機能が動き始めたら、一定期間両方を動かして、同じ出来事が両方の記録に同じ判定で残るかを比べてから切り替えるのが安全【推測・提案】。

### 9.2 資源の取り合い

| 資源 | 起きること | 対策 |
|---|---|---|
| Studio のシリアルポート | Layer Viewer は「キャッシュが無い起動時」「メニューの再取得」「編集の窓を開いている間」だけ開く。open は排他にしていない（`O_EXLOCK` 等なし）ので、2 つのアプリが同時に開けてしまうと、応答のバイトを片方が読んで他方に届かない恐れがある【推測】。ZMK Studio アプリが開いていると開けない【実機】 | 同時に使わない。terahid も必要なときだけ開いてすぐ離す。開けない・応答が無いときは「他のアプリが使用中」と出す |
| Raw HID | IOHIDManager は横取りしないので両方が受信できる見込み【推測】。購読の要求（2 秒ごとの `0x4C`）が 2 倍になっても、ファームウェアは通知の期限を延ばすだけ【ソース】 | 問題は小さい。購読の送信はどちらも専用のキューで |
| Sofle のキーボード HID | terahid が専有（seize）すると、Layer Viewer の `SofleKeyboardMonitor` が開けず、**記録全体が止まり「入力監視の許可が必要です」と誤った案内を出して許可を待ち続ける**（`AppDelegate.startRecording` が `IOHIDManagerOpen` の失敗の理由を区別していない）【ソース】 | 並存中は terahid で Sofle を専有しない。専有するなら、先に Layer Viewer 側で `kIOReturnExclusiveAccess` を区別する修正が要る（Layer Viewer のコード変更になるので別の要望として扱う） |
| イベントタップ | 読むだけのタップは複数あってよい。能動的なタップは処理が遅いと入力全体が遅れ、macOS に止められる | 能動的なタップは必要なイベントだけに絞る（knowledge-base の [[CGEventTapによる追加マウスボタンの横取り]]） |

### 9.3 設定・記録の保存場所（Layer Viewer）

| 種類 | 場所 |
|---|---|
| アプリ | `~/Applications/Layer Viewer.app`（バンドル ID `com.ikotera.layerviewer`、`LSUIElement`、macOS 13 以降） |
| 設定 | `UserDefaults`（ドメイン `com.ikotera.layerviewer`）: `host`（us / jis）・`showShift`・`unit`（30 / 40 / 52）・`opacity`・`clickThrough`・`recording`・`origin`（小窓の位置） |
| キーマップ・編集 | `~/Library/Application Support/LayerViewer/`（`keymap.json`・`edits.jsonl`・`keymap-backup-*.json`） |
| 記録 | `~/Library/Logs/LayerViewer/`（`events.log`・`incident-*.log`） |
| ログイン時に起動 | `SMAppService.mainApp`（システム設定のログイン項目） |

- terahid が `edits.jsonl` を読めるようにすれば、Layer Viewer で保存した編集の「元に戻す」を terahid から続けられる（§5.6 の形を保つ）。同じファイルに 2 つのアプリが同時に追記しないこと。
- 記録ファイルには打鍵の並び（キーの番号と時刻）が入る。terahid のリポジトリ・試験のフィクスチャに実際の記録を入れない（試験には架空の列を使う）。

---

## 10. 参照

- PLAN.md: §1.3（技術選定）、§4（表示・記録の仕様）、§5（安全策）、§8.4〜§8.11（各ステップの実装・確かめたこと・確かめていないこと）、§9（判断 Q1〜Q20）、§11（計測）、§12（気づきの台帳）
- HANDOVER.md: 2026-12-09 時点の経緯（§4 キーリピート、§6 はまりどころ）
- knowledge-base（`~/Github/knowledge-base`、利用者のローカル）の MOC [[ZMK分割キーボード]] と、atomic note: [[ZMKのRaw HIDによる状態通知]]、[[ZMK Studio RPCのメッセージ構造]]、[[ZMK StudioのRPCシリアルポート]]、[[ZMKキーコードと入力文字の対応]]、[[止まらないキーリピートの切り分け]]、[[ZMK centralのperipheralイベント待ち行列]]、[[ZMKのRGB自動消灯と設定の保存]]、[[Zephyrでの停止時間と関数の所要時間の計測]]、[[IOKit HIDの観測時刻と同期送信]]、[[IOHIDManagerの全キーボード観測とKarabinerの専有]]、[[macOSの入力監視の許可とコード署名]]、[[キー捕捉画面での入力の飲み込み]]、[[実機XCTestの門とフレームのフィクスチャ]]、[[AppKitの常駐オーバーレイアプリ]]、[[macOS GUIアプリの自動操作テスト]]、[[UF2ブートローダー書き込み]]、[[ZMKのバージョン固定]]、[[CGEventTapによる追加マウスボタンの横取り]]、[[Rust製GUIアプリのアプリバンドル化]]。distill: [[Layer Viewerのキーマップ編集]] ほか
- 外部: [zmk-studio-messages](https://github.com/zmkfirmware/zmk-studio-messages)（.proto）、[ZMK](https://github.com/zmkfirmware/zmk)（v0.3 ブランチ。`app/src/studio/keymap_subsystem.c`・`app/src/keymap.c`・`app/include/zmk/keymap.h`・`docs/docs/features/studio.md`）、[zmk-raw-hid](https://github.com/zzeneg/zmk-raw-hid)（MIT）、[zmk-studio-ts-client](https://www.npmjs.com/package/@zmkfirmware/zmk-studio-ts-client)（MIT。メッセージ構造の参照のみ）
