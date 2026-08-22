# SanzuTerm アーキテクチャ解説

このドキュメントは、現時点(SSH層まで)の実装を「なぜこう作ったか」も含めて解説する。
コードを読むときの地図として使うこと。
iOS特有のコンポーネント(SwiftUI/UIKit)の解説は [IOS_GUIDE.md](IOS_GUIDE.md) にある。

## 0. 前提知識:ターミナルアプリは何をするものか

ターミナルアプリは**コマンドを理解しない**。`ls` を解釈して実行するのはリモートのシェルである。
ローカル側の仕事は次の3つだけ。

1. キー入力をバイト列に変換してリモートに送る(矢印キー↑は `ESC [ A` の3バイト、など)
2. リモートから届くバイト列(文字と、色・カーソル移動などを指示する**エスケープシーケンス**の混合)を解釈して「画面状態」を維持する
3. 画面状態を実際のピクセルとして描画する

このうち 2 が **VTエミュレーション** と呼ばれる部分で、50年分の歴史的互換性が詰まった泥沼。
ここを自作せず [libghostty-vt](https://libghostty.tip.ghostty.org/)(Ghosttyから抽出されたCライブラリ)に任せるのが本プロジェクトの基本方針。
1 と 3、そして通信と IME を私たちが作る。

打鍵した文字が画面に出るのは、ローカルが気を利かせているのではなく
**リモートのシェルがエコーバックしてきたから**という点も重要(回線が遅いと打った文字の表示も遅れる)。

## 1. 全体データフロー

```
        ┌─────────────────────── iPad (SanzuTerm) ───────────────────────┐
        │                                                                │
キー入力 ─→ TerminalGridUIView ──→ TerminalSessionModel.send()            │
        │   (UITextInput/IME)              │                             │
        │    ※未確定文字列はここで止まり、確定分だけが右へ流れる            │
        │                                  ▼                            │
        │                          SSHConnection.send() ────────────────┼──→ SSH → リモートのシェル
        │                                                                │         │
        │                          SSHConnection(onOutput) ←────────────┼──← SSH ←─┘
        │                                  │                             │   (エコーバック含む出力)
        │                                  ▼ (メインスレッドへhop)         │
        │                       TerminalEngine.feed() ─→ [libghostty-vt] │
        │                                  │              terminal本体    │
        │       クエリ応答(DA1等) ←─ write_pty callback                    │
        │            │                     │                             │
        │            └→ SSHConnection.send()                             │
        │                                  ▼                            │
        │                       TerminalEngine.snapshot()                │
        │                          (render state API)                    │
        │                                  │                             │
        │                                  ▼                            │
        │                        TerminalSnapshot (値型) ── ここが境界線   │
        │                                  │                             │
        │                                  ▼                            │
        │                        TerminalGridView (CoreText描画)          │
        └────────────────────────────────────────────────────────────────┘
```

ポイントは中央の **TerminalSnapshot 境界**。
「C APIから画面を読む側(エンジン)」と「ピクセルに描く側(レンダラ)」を
純粋なSwift値型で完全に分離してある。将来CoreText描画をMetalに置き換えるときも、
この境界より上流(エンジン・SSH)は無傷で済む。

## 2. ファイルマップ

| ファイル | 役割 |
|---|---|
| `Sources/Terminal/TerminalEngine.swift` | libghostty-vt のラッパー。バイト列を食わせ、画面状態をスナップショットとして読み出す。タップ→マウスシーケンス変換(mouse encoder)も担う |
| `Sources/Terminal/TerminalSnapshot.swift` | 画面1枚分の不変な値型(セルグリッド+カーソル+デフォルト色) |
| `Sources/Terminal/TerminalSessionModel.swift` | SSH ↔ エンジンのグルー。接続状態管理。`@MainActor` |
| `Sources/Rendering/TerminalGridView.swift` | CoreTextによるセルグリッド描画+入力の保存状態(preedit等) |
| `Sources/Input/TerminalGridUIView+TextInput.swift` | `UITextInput` 適合(IME統合の本体) |
| `Sources/Input/TerminalTextModel.swift` | UITextPosition/Range等のテキストモデル小物 |
| `Sources/Input/TerminalKeyBar.swift` | ソフトウェアキーボード上のキーバー(Esc/Tab/Ctrl/矢印) |
| `Sources/SSH/SSHConnection.swift` | SwiftNIO SSH のラッパー(接続・認証・PTY・双方向ストリーム+execチャネル=単発コマンド実行) |
| `Sources/SSH/OpenSSHPrivateKey.swift` | OpenSSH形式 ed25519 秘密鍵のパーサ |
| `Sources/SSH/KnownHostsStore.swift` | TOFUの信頼ストア+指紋計算(`HostKeyCandidate`) |
| `Sources/SSH/KeyStore.swift` | SSH鍵のKeychainストア(生成・インポート・一覧・削除、公開鍵導出) |
| `Sources/SSH/Keychain.swift` | Keychain(generic-password)の薄いラッパー。`KeyStore`/`ConnectionStore` の秘密保存プリミティブ。アクセシビリティ属性(端末内限定・ロック解除時のみ)を1箇所に集約 |
| `Sources/SSH/AppSupport.swift` | 非秘密JSONストア(接続先・known_hosts)の保存先パスと原子的書き込みヘルパー |
| `Sources/KeysView.swift` | 鍵管理UI(一覧/選択/生成/ペーストインポート/詳細/削除) |
| `Sources/SSH/ConnectionStore.swift` | 保存済み接続先(メタデータはJSON、パスワードのみKeychain) |
| `Sources/HomeView.swift` | ホーム画面(iOS18 sidebarAdaptable `TabView`=横タブ⇄縦サイドバー切替: Connections/SSH Keys/Known Hosts/Settings)+TOFU/エラーアラート・接続編集シート・dev自動接続 |
| `Sources/SettingsView.swift` | 設定ペイン(フォントサイズ / About / Licenses)。ホームの1カテゴリ+ストリップ⚙からのシート(`isSheet`)の二形態 |
| `Sources/Theme.swift` | アプリのアクセントカラー(深紅、2026-08-11のデザイン検討で決定) |
| `Sources/SessionManager.swift` | ウィンドウ内のタブ管理(`[TerminalSessionModel]`+アクティブタブ) |
| `Sources/TabStripView.swift` | タブストリップ(パネルトグル・チップ・+・⚙=設定シート・閉じる確認・Cmd+T/W) |
| `Sources/AgentPanelView.swift` | 左側のAgentパネル(1行=1 Agentプロセス。execチャネルでpsをポーリング検出、セッション見出し+ベル行、タップでタブ切替) |
| `Sources/ContentView.swift` | ルート: タブストリップ+ページルーティング(接続開始〜接続中〜接続済=ターミナルページ / それ以外=ホーム)+セッション系アラート常設 |
| `Sources/TerminalScreen.swift` | ターミナルページ(接続中=スピナー+接続先名+Cancel / 接続済=セルグリッド) |
| `Sources/Localizable.xcstrings` | UI文字列のString Catalog(英語ベース+日本語訳。IOS_GUIDE §5.5) |
| `Vendor/ghostty-vt.xcframework` | libghostty-vt 本体(`scripts/build-ghostty-vt.sh` でビルド) |

## 3. 端末エミュレーション層(libghostty-vt と TerminalEngine)

### 3.1 terminal オブジェクト

`ghostty_terminal_new(80, 24)` で作る不透明ハンドル。
`ghostty_terminal_vt_write()`(= `TerminalEngine.feed`)でバイト列を流し込むと、
内部の画面状態(セルグリッド、カーソル、スクロールバック、各種モード)が更新される。

### 3.2 render state API — 画面の読み出し

libghostty-vt には描画専用の読み出しAPI「render state」がある。使い方は3段階:

1. `ghostty_render_state_update(state, terminal)` — terminalから最新状態を取り込む
2. 行イテレータ → セルイテレータで1マスずつ読む
3. dirty(変更あり)フラグをリセットする

`TerminalEngine.snapshot()` がこの手順をそのまま実装している。セルごとに読むのは:

- **文字**: UTF-8のグラフェムクラスタ(`GRAPHEMES_UTF8`)。絵文字の合字も1セル分として返る
- **色**: `FG_COLOR` / `BG_COLOR` は「解決済み」のRGB値。ターミナルの色指定には
  「256色パレットの33番」のような間接指定があるが、パレット参照を済ませた値をくれるので
  描画側はパレットの存在を知らなくてよい。色指定なしのセルは `nil` にして
  「デフォルト色を使え」を表現する
- **スタイル**: bold / italic / underline / strikethrough / inverse / faint
- **ワイド判定**: 後述(3.4)

### 3.3 write_pty コールバック — 端末からの「応答」

シェルは端末に問い合わせをすることがある(例: DA1 = Primary Device Attributes、
「お前は何者だ?」)。応答は**端末側が**リモートに送り返さなければならない。
libghostty-vt は応答バイト列を生成して `write_pty` コールバックに渡してくるので、
`TerminalEngine.onResponse` → `SSHConnection.send()` へ配線してある
(`TerminalSessionModel.connect` 内)。

この配線が無いとどうなるかは実証済みで、fish が起動時に DA1 応答を10秒待ってから
「ターミナルの機能不足」と警告を出した。**接続直後にシェルが固まる系のバグは、
まずクエリ応答の欠落を疑うこと。**

注意: コールバックは `feed()` の実行中に同期的に呼ばれる。
コールバック内から同じ terminal に `feed()` してはいけない(再入禁止)。

同じ仕組みでさらに2つのイベントを配線している(2026-08-16、エージェント運用UI用):

- **ベル** (`GHOSTTY_TERMINAL_OPT_BELL`) → `TerminalEngine.onBell`。
  libghosttyが正しくパースしたBEL(0x07)だけが来る——OSCシーケンスの終端に
  使われるBELは発火しない(自前で0x07をスキャンするとここで誤検知する)。
  Claude Code等のエージェントは完了/入力待ちでベルを鳴らすので注意信号になる
- **タイトル変更** (`GHOSTTY_TERMINAL_OPT_TITLE_CHANGED`) → `onTitleChanged`。
  OSC 0/2のタイトル。コールバック内で `GHOSTTY_TERMINAL_DATA_TITLE` を読む
  (**借用文字列**——次の `vt_write` まで有効なのでその場でSwift Stringにコピー)。
  シェルは user@host/cwd を、エージェントは作業内容を流し込むので
  ライブなステータス行として使える
- **デスクトップ通知** (`GHOSTTY_TERMINAL_OPT_DESKTOP_NOTIFICATION`) →
  `onDesktopNotification`。OSC 9/777。title/bodyの借用文字列を結合して1メッセージに。
  エージェントを通知送出設定にすると「permissionが必要」等の**理由つき**の
  注意信号になる(素のベルより情報が多い)

### 3.4 ワイドセル — 日本語対応の土台

ターミナルの約束事として、全角文字(「あ」等)は**2マス**を占有する。
libghostty-vt はセルごとに wide 属性を返す:

| 値 | 意味 | snapshot上の `width` |
|---|---|---|
| NARROW | 半角 | 1 |
| WIDE | 全角の本体 | 2 |
| SPACER_TAIL | 全角の右半分(場所取り) | 0 |
| SPACER_HEAD | 行末の詰め物 | 0 |

`width == 0` のセルは文字を描かないが、背景色は持つ(選択範囲の反転などで意味を持つ)。

### 3.5 dirty tracking(スナップショット増分化に活用中)

render state は「前回から変わった行」を教えてくれる(全体フラグ+行別フラグの2層)。
**`snapshot()` は行別dirtyフラグ(`ROW_DATA_DIRTY`)を読み、クリーンな行は前回の
スナップショット行(`cachedRows`)を再利用する(2026-08-18)**。
これを入れる前は1バイトのエコーでも全セルをC APIから読み直しており、
シミュレータ実測で**1キーストローク≒7ms**(実機ではさらに大)。増分化後は
**≒0.3ms**で、英語入力(エコー往復が見えるパス)の体感ラグ源を潰した。
再利用は行=値型(`[[Cell]]`)なので安全。グリッド寸法が変わったら全再構築
(リフローで行の対応関係が壊れるため)。正しさは全画面クリア(ESC[2J)と
120行スクロールで検証済み。
**描画側**(CoreText)は依然毎回全面描画——コストは「文字のあるセル数」に比例するので
通常画面では軽い。さらに詰めるならMetal+グリフアトラス+矩形差分(§7)。

### 3.6 マウスエンコーダ — タップをTUIのクリックにする(2026-08-22)

htop・herdrのタブ・`mouse on` のtmuxなど、フルスクリーンTUIは
**マウストラッキング**(DECSET 1000/1002/1006等のエスケープシーケンス)を有効化して
「クリックをシーケンスで送ってくれ」と端末に要求する。これに応えないと
画面上のタブやボタンは飾りになる——iPadではタップがその「クリック」である。

libghostty-vt のマウスエンコーダ(`ghostty_mouse_encoder_*`)をエンジンに持たせて解決:

```
タップ → TerminalGridUIView(didTap、pt→px変換)
       → TerminalSessionModel.sendMouseTap()
       → TerminalEngine.encodeMouseClick()   … press+release をエンコード
       → SSHConnection.send()
```

設計のポイント:

- **モード追従は libghostty に任せる**: エンコード直前に毎回
  `ghostty_mouse_encoder_setopt_from_terminal()` で terminal の現在の
  トラッキングモード・出力形式(SGR等)を同期する。リモートアプリが
  モードをいつ切り替えても、アプリ側でDECSETを追いかける必要がない
- **「トラッキング無効」= 0バイト**が仕様なので、`encodeMouseClick` は
  その場合 nil を返し、呼び出し側(didTap)はローカルのタップ動作
  (キーボード再表示)にフォールバックする。素のシェルプロンプトでの
  タップ挙動は従来と変わらない
- **座標系はデバイスピクセル**: エンコーダには `resize()` のたびに
  グリッドのピクセルジオメトリ(セル寸法×列行)を渡してあり
  (`GHOSTTY_MOUSE_ENCODER_OPT_SIZE`)、ビューはタップ座標(pt)に
  画面スケールを掛けて渡す。`onGridSizeChange` が報告するセル寸法と
  同じスケールなので、セル境界の解釈が描画と一致する
- press→release の2イベントを1タップで送る。release エンコード時は
  `ANY_BUTTON_PRESSED` を立てて「押していた指が離れた」を正しく表現
  (X10モードはreleaseを報告しない仕様で、その場合releaseは0バイトになるだけ)

未対応(方針だけ): スクロール(ホイール=ボタン4/5をパンジェスチャから)、
ドラッグ(motionイベント)、モード無効時のタップでのカーソル移動。

## 4. 描画層(TerminalGridView)

### 4.1 なぜ UILabel ではなく CoreText 直描きか

80×24 = 1920個のマス目に、1マスずつ独立した色・スタイルで、ピクセル単位で整列させて
描く必要がある。UILabel を1920個並べるのは遅すぎ、1個に全部入れると
「5行目12桁目だけ背景を赤に」ができない。よってマス目の座標計算は自前で行い、
**文字の描画だけ** CoreText(Appleの低レベル文字描画API)に頼む。

### 4.2 3パス描画

`draw(_:)` は全体を3回なめる:

1. **背景パス** — 背景色を持つセルに矩形を塗る
2. **カーソルパス** — ブロック/バー/下線/中抜きを描く。文字より下のレイヤーにして
   ブロックカーソル上の文字が読めるようにする(そのセルの文字は背景色で描いて反転を表現)。
   カーソルが全角文字(またはそのスペーサー)上にあるときは**2セル幅に正規化**して描く
   (1セル幅だと全角文字が半分欠けて見える。vim内の日本語で実機発見・修正済み 2026-08-09)
3. **文字パス** — セルごとに `CTLine` を作って描く

### 4.3 フォントフォールバックとベースライン固定

フォントは Menlo だが、日本語のグリフ(字形)は Menlo に無い。
CoreText が自動でヒラギノ等に**フォールバック**してくれる(絵文字は Apple Color Emoji)。
ただし代替フォントは高さが違うため、素朴に描くと日本語セルだけ上下にズレる。
そこで全セルを Menlo の**ベースライン**(文字の底辺ライン)に強制的に揃えて描く。

他の細部:

- CoreText はY軸が上向き(数学式)、UIKit は下向き。文字パスの間だけ座標系を反転している
- `CTLineDraw` は下線・取り消し線の属性を無視するので、細い矩形として手描きしている
- faint は透明度60%、inverse は前景色と背景色の入れ替えで表現
- セル寸法は「Menloの `0` の送り幅 × 行高」から計算(`FontMetrics`)。全角はこの2マス分

### 4.4 入力・IME層(UITextInput)— このアプリの本丸

`Sources/Input/TerminalGridUIView+TextInput.swift` が `UITextInput` を実装している。
設計の核心は「**ドキュメント=現在の未確定文字列(preedit)だけ**」というモデル:

- 確定済みのテキストはSSHに送った瞬間にドキュメントから消える。つまり
  変換中でないときのドキュメントは常に空
- 位置(`UITextPosition`)はpreeditバッファへのUTF-16オフセットの整数
  (UIKitのIME APIは `NSRange` ベース= UTF-16単位で話してくる)

日本語入力の流れ:

```
1. "nihongo" と打つ → IMEが setMarkedText("にほんご", ...) を連打
     → リモートには何も送らない。カーソル位置にオーバーレイ描画するだけ
2. スペースで変換 → setMarkedText("日本語", ...) で差し替わる
     → 変換中は keyCommands が空を返し、矢印キーをIMEに譲る(候補選択と競合するため)
3. 確定 → insertText("日本語") → ここで初めてSSH送信、オーバーレイ消去
     → リモートがエコーバックし、グリッドに「本物」が現れる
```

- **オーバーレイ描画**(`drawPreeditOverlay`): 描画パスの最後(第4パス)で、
  カーソルセル起点に反転色の帯+preedit下線+変換内カーソルを描く。
  セルに割り付けず自由幅で描く(v1簡略化。右端でのはみ出しはクリップ)
- **候補ウィンドウの位置**: IMEは `caretRect(for:)` の返す矩形の近くに
  候補ウィンドウを出す。カーソルセル座標+preedit接頭辞の実測幅から計算している
- **UITextInputTraits**: 自動大文字化・スペル訂正・スマート引用符等を全部無効化。
  ターミナルは打った通りのバイトを受け取らなければならない
- フォーカス喪失(`resignFirstResponder`)時は変換を**キャンセル**する
  (確定送信すると、ユーザーが確定していない文字列が送られてしまうため)
- ハードウェアキーボードの矢印/Esc/Tabは非変換中のみ `UIKeyCommand` で
  エスケープシーケンスに変換。`insertText` の `\n`→`\r` 変換も継続(PTYの改行はCR)

**Ctrl修飾キー**(2系統):

- ハードウェア: `pressesBegan` でCtrl押下の生キーイベントを捕まえ、
  制御バイト(`文字 & 0x1f`。Ctrl+C=0x03)に変換して送信。Cmd併用時と
  IME変換中は素通しする。**Ctrl+Spaceだけは例外的にシステムへ譲る**
  (iPadOSの入力ソース切り替え=日本語/英語トグルと衝突するため。
  実機で発見・修正済み 2026-08-09。NULが必要なら等価なCtrl+@で入力できる)
- ソフトウェア: iOSキーボードにはCtrl/Esc/Tabが無いので、キーボード上部の
  アクセサリバー(`TerminalKeyBar`、`inputAccessoryView`)で提供する。
  Ctrlは**スティッキー**(タップで武装→次の1文字を制御バイト化して解除)。
  Ctrl+Space=NUL、Ctrl+?=DELなど記号系もマッピング済み。
  **IME変換中はバー全体を非活性化**する: 矢印/EscはIMEの仕事だが
  iOSにはバーからIMEへキーイベントを送る手段が無く、リモートへ直接
  送っても意味を成さないため(実機フィードバックで発見 2026-08-09)

**キーボードのジオメトリ管理(2026-08-11、旧§7課題②を解消)**:

- **SwiftUIの自動キーボード回避は使わない**。自動回避はレイアウトを縮めるのではなく
  **全体を上に平行移動**させるため、タブストリップと上部のターミナル行が画面外へ
  消えていた(シミュレータで再現・フレームログで実測: キーボード通知時点で
  ビュー原点が y=74 → y=-137 に移動していた)。`ContentView` のルートに
  `.ignoresSafeArea(.keyboard)` を付けて全面的にオプトアウトしている
  (ホーム画面自体にテキスト入力は無く、シートは独立した表示コンテキストなので
  シート内のフォームは通常の回避が効き続ける)
- 代わりに `TerminalGridUIView` 自身が `keyboardWillChangeFrame` 通知で
  キーボード矩形(アクセサリバー込み)とビューの**交差の高さ**を計算し
  (`keyboardOverlap`)、`bounds.height - overlap` から行数を割り出して報告する。
  端末+リモートPTYが縮んでシェルがリフローするだけで、**ビューは1pxも動かない**。
  フローティング/分割キーボード(ビュー幅の9割未満)は無視して重なりを許す
  (隅だけ覆うキーボードのためにグリッドを縮める方が害が大きい)。
  重なり量の適用は**即時**。
  英語入力の散発ラグ調査(2026-08-18)の記録: (1) 候補バー高さ変化犯人説で
  デバウンス+タイピング中保留を実装したが、**候補バーが最も動く日本語入力が
  速かった事実と矛盾**し、実機でも効果なしだったため撤去(複雑さだけ残るので)。
  (2) TCP_NODELAYは**NIOの`ClientBootstrap`がデフォルトで有効**(チェックアウトで
  確認済み)のため対処不要。(3) スナップショット増分化(§3.5)はクライアント側
  コストを7ms→0.3msに削減済み。**残る散発的な「まとめて表示」はネットワーク経路
  由来の見立て**(サーバーがTailscale経由: DERPリレー→直結昇格のタイミングで
  レイテンシが段階変化する)。アプリ側で打てる手は打った状態
- `intrinsicContentSize` は**意図的に実装しない**: グリッドサイズを固有サイズとして
  公開すると「行数報告→スナップショットのリサイズ→固有サイズ変化→SwiftUI再レイアウト
  →再報告…」のフィードバックループになり、キーボード出現時にレイアウトが振動した
  (実測: rows 64→58→61→59→60と減衰振動)。ビューは常に提案サイズに従う
- 副次効果: ハードウェアキーボード使用時に下部に出るキーバー(アクセサリバー)も
  同じ通知に載るため、その高さぶんグリッドが縮み、キーバーがvim等のUIに
  重なる問題(旧⑤)も解消される見込み(実機で要確認)

## 5. SSH層(SSHConnection)

### 5.1 SwiftNIO SSH の構造

SwiftNIO はイベントループ型のネットワークフレームワークで、SSH実装はその上の
ハンドラとして提供される。接続の階層は:

```
TCP接続 (ClientBootstrap)
 └─ NIOSSHHandler          … SSHプロトコル本体(鍵交換・暗号化・認証)
     └─ 子チャネル (session) … シェル1個ぶんの論理ストリーム
         └─ ShellSessionHandler … 自作。PTY要求とデータ変換
```

SSHは1本のTCP接続の上に複数の「チャネル」を多重化できる設計
(将来ポートフォワードやSFTPを足すときはチャネルを追加する)。
シェルには session チャネルを1本使う。

この多重化を実際に使っているのが **`exec(_:timeout:)`**(2026-08-18、Agent検出用):
認証済みの同じ接続上に使い捨ての子チャネルをもう1本開き、シェル要求の代わりに
**exec要求**(単発コマンド実行)を送って stdout を回収する
(`ExecCollectorHandler` が channelInactive で一度だけ promise を解決。
タイムアウトはチャネルを閉じて「そこまでの出力」で解決)。
対話シェルには一切触れないので、ユーザーの画面を汚さずにサーバーへ問い合わせできる。

### 5.2 接続シーケンス(`SSHConnection.connect`)

1. TCP接続 + `NIOSSHHandler` 装着(このとき認証デリゲートを渡す)
2. 認証完了後、session チャネルを作成
3. チャネル活性化時に `ShellSessionHandler.channelActive` が
   **PTY要求**(TERM=xterm-256color, 80×24)→ **シェル要求** を送る
4. 以後、`channelRead` で届くバイト列を `onOutput` に流す

PTY(擬似端末)要求は「こちらは人間が使う端末です」という宣言。
これがあるとリモート側でエコーバックや行編集が有効になり、シェルは対話モードで起動する。

**リサイズの伝搬**: グリッドビューが `layoutSubviews` でセル数を計算し
(同一サイズの再レイアウトは前回値ガードで報告しない)、
`TerminalSessionModel.setGridSize` が①`ghostty_terminal_resize`(ローカルの
画面状態をリフロー)と②`SSHConnection.resize`(`WindowChangeRequest` 送信)を行う。
サーバーはPTYのサイズを変えてシェルにSIGWINCHを届け、vim等が再レイアウトする。
接続時のPTYは80×24で始まり、最初のレイアウト報告で実サイズに合う。

### 5.3 認証まわり

- `SingleShotAuthDelegate`: 設定された認証情報(パスワード or ed25519鍵)を**1回だけ**
  提示し、拒否されたら即諦める。SSHの認証は「サーバが受け入れ可能な方式リストを提示 →
  クライアントが順に試す」というループで、素朴に書くと同じパスワードを無限に試し続けるため。
  **重要な罠(実際に踏んだ)**: 提示できる方式が無いときはpromiseを**failさせる**こと。
  ドキュメントに従わず `succeed(nil)` すると、NIOSSH 0.15.0はそれを処理する
  コード(`noFurtherMethods`)がどこからも呼ばれていないため**何も起こらず**、
  接続はサーバーの `LoginGraceTime`(既定120秒)が切れるまで無言でハングして
  最後に "End of file" になる
- `TransportErrorHandler`: NIOSSHは認証失敗等のエラーを `fireErrorCaught` で
  パイプラインに流すだけなので、**後段にエラーハンドラが無いとエラーは消えて
  接続が開いたまま残る**(NIOの未処理エラーは自動クローズしない)。
  最初のエラーを記録して即クローズし、記録したエラーを接続失敗の報告に使う
  (「チャネルが閉じた」ではなく「認証が拒否された」と表示するため)
- `OpenSSHPrivateKey`: `-----BEGIN OPENSSH PRIVATE KEY-----` 形式のパーサ。
  中身は base64 の独自バイナリ(RFC 4251のワイヤ形式)で、ed25519 の場合は
  64バイト中の先頭32バイト(シード)を CryptoKit に渡せばよい。
  暗号化鍵・RSA等は未対応(鍵管理UIを作るときに拡張)
- **ホスト鍵検証(TOFU)**: OpenSSHのknown_hostsと同じ
  trust-on-first-use モデル。`KnownHostsStore` が
  Application Support/SanzuTerm/known_hosts.json に「host:port → 鍵」を記録する
  (ホスト鍵は公開情報なので平文ファイルでよい。OpenSSHも同様)。判定は3分岐:
  - 未知のホスト → 指紋(`SHA256:...`、`ssh-keygen -lf` と同形式)を
    アラートで表示し、ユーザーが承認したら保存して続行
  - 既知で一致 → 何も聞かず続行
  - 既知で**不一致** → 中間者攻撃の可能性として両方の指紋を出して強く警告。
    dev用の自動信頼フラグ(`autoTrustHostKey`)でもこの警告はバイパスできない
  - 実装の流れ: NIOの `validateHostKey`(NIOスレッド)が promise を持ったまま
    `HostKeyValidator` コールバック経由でメインactorへ → `TerminalSessionModel.validate`
    がストア照合、必要ならプロンプト状態をセットしてUIの応答待ち → 決定で promise を解決。
    ハンドシェイクはその間パークされる

### 5.4 スレッドモデル

NIOのコールバック(`onOutput` / `onClose`)は**NIOのイベントループスレッド**で発火する。
一方、`TerminalEngine` はスレッド安全ではなく、UI更新もメインスレッド必須。そのため:

- `TerminalSessionModel` は `@MainActor`。コールバック内で `Task { @MainActor in ... }` でhopしてから
  `engine.feed` → `snapshot` 更新を行う
- 逆方向の `SSHConnection.send` はどのスレッドから呼ばれても
  `channel.eventLoop.execute` でイベントループに乗せてから書き込む

将来SSHのスループットを上げるときは、render state の2フェーズ更新API
(`begin_update` / `end_update`)に移行して、ロック保持時間を最小化する設計余地がある
(render.h のコメント参照)。

## 6. UI層(HomeView / ContentView / TerminalSessionModel)

- `TerminalSessionModel` が状態機械: `disconnected → connecting → connected`、
  失敗・切断で `failed(String)` / `disconnected` へ
- `@Observable` なので `snapshot` プロパティの更新だけでSwiftUIが再描画する
- `ContentView` は **タブストリップ+アクティブタブのページ**という構造(2026-08-11〜)。
  タブ=`TerminalSessionModel` 1本で、Safariモデル(新規タブ=ホーム画面、
  接続するとそのタブがターミナルになる)。
  **ページルーティング(2026-08-11、ターミナルを独立ページ化)**:
  `connecting`/`connected` → `TerminalScreen`(独立ファイル)、それ以外 → `HomeView`。
  接続を開始した瞬間からターミナルページに遷移し、接続中はスピナー+接続先名+
  **Cancelボタン**(§7旧課題③を解消)、失敗するとホームに戻ってエラーアラート。
  キャンセルは `TerminalSessionModel.cancelConnect()`: 世代カウンター
  `connectGeneration` を進めて進行中試行の全コールバック(遅延成功・失敗・出力)を
  無効化し、保留中のホスト鍵プロンプトにはNoを返して握手を静かに失敗させる。
  接続中タブの×もキャンセル扱い(`disconnect()`が接続中なら`cancelConnect()`に委譲)。
  **接続タイムアウト(2026-08-16、旧課題④を解消)**: 試行全体(TCP+握手+認証)に
  番犬タスクで20秒のデッドライン。1秒刻みで予算を消費し、**ホスト鍵プロンプト
  表示中は消費を止める**(指紋を読んでいるユーザーをタイマーで急かさない)。
  満了時はキャンセルと同じ `abortConnect()` で試行を破棄し
  `.failed("The connection attempt timed out.")` としてアラート表示。
  TCP接続自体にも `ClientBootstrap.connectTimeout(.seconds(10))` を明示
  (NIOのデフォルトと同値だが方針をコードに残す)。
  検証: TCPを受けるがSSHを喋らない黒穴サーバー(python)相手に、20秒で
  タイムアウトアラート→ホーム復帰をシミュレータで確認。正常接続の退行なし。
  **セッション系アラート(ホスト鍵確認・接続エラー)はルート常設**(`SessionAlerts`
  ViewModifier): ページ遷移をまたいで表示できる(握手中=ターミナルページでホスト鍵
  プロンプト、失敗後=ホームでエラー)。
  `SessionManager` がウィンドウごとに
  タブ列を管理し、接続済みタブの×は確認ダイアログ→切断して閉じる。
  最後のタブを閉じると新しいホームタブが自動生成される。
  裏のタブのセッションも生き続ける(出力は受信し続け、切替時に最新が見える)。
  Cmd+T/Cmd+Wのハードウェアショートカット付き。
  以前のターミナル右上バツボタンはタブの×に統合して廃止。
  **ストリップ右端に⚙(2026-08-16)**: ターミナルを開いたまま設定シートを出せる
  (フォントサイズは背後のセッションにライブ反映。「設定はターミナル使用中にこそ
  触りたい」というフィードバックから。スクロール領域の外なので常に見える)。
- **エージェント運用UI(2026-08-16、herdr/cmuxに触発)**: AIエージェント
  (Claude Code等)を複数セッションで走らせるときの「どれが自分を待っているか」を
  可視化する。信号は§3.3の2コールバック:
  (1) **裏タブでベル**→`needsAttention`(`SessionManager`のフックが判定、
  アクティブタブのベルは無視、タブを開くと解除)→**チップのドットが赤に**変わる。
  (2) **左のAgentパネル `AgentPanelView`**(ストリップ左端のトグルで表示/非表示、
  さらに設定の「Agent Panel」トグルで機能ごとオプトアウト可。どちらも`@AppStorage`)。
  **1行=1 Agentプロセス**(2026-08-18に「セッション一覧」から設計変更——セッション行は
  タブと役割が被るため。ユーザー要望)。
  検出は**プロセスポーリング+マルチプレクサ相乗り**——SSH画面ストリームからは
  セッション内の個々のプロセスは見えない(herdr/cmuxはAgentを自分で起動する親だから
  見える)ので、同じSSH接続上の**execチャネル**で発見コマンドを5秒おきに実行する
  (パネル表示中のみ、SwiftUIの`.task`でライフサイクル管理)。発見コマンドは
  3セクション構成(マーカー行区切り):
  (a) `ps -A -o pid=,ppid=,etime=,args=`——既知のAgentコマンド名
  (claude/codex/aider/goose/amp/gemini/opencode/cursor-agent。argsの先頭2トークンの
  basename照合=`node …/claude`形式も拾う)を列挙。サーバー設定ゼロで
  「起動ごとに行が増え、終了で消える」。
  (b) `tmux list-panes -a`——pane_pid→pane_id 対応表。psで見つけたAgentの**祖先を
  辿って所属ペインを特定**し、フォーカスターゲットにする。
  (c) `herdr agent list`——**JSONの正規レジストリ**(2026-08-22発見: agent_status=
  working/idle、cwd、pane_id付き)。herdr管理下のAgentはこちらを正とし
  (ステータスバッジ+cwd表示)、ps側は祖先にherdrがいる行を捨てて重複排除。
  **行タップ=3段ジャンプ**: ①アプリ側でそのセッションのタブへ ②サーバー側で
  マルチプレクサをそのペインへ切替(tmux: select-pane/select-window+
  先頭クライアントをswitch-client / herdr: `herdr agent focus <pane>`)
  ③タブが**未アタッチ**(=プライマリ画面で素のプロンプト)なら、シェルに
  アタッチコマンドを代行入力(Ctrl-U+`herdr`/`tmux attach -t <pane>`+CR)。
  未アタッチ判定は `GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN`(オルタネート画面か)で行う:
  アタッチ済み(tmux/herdrはオルタネート画面)なら②だけで画面が切り替わるし、
  vim等の全画面アプリ実行中なら**注入するとAgentのプロンプトに文字が流れる事故**に
  なるため絶対に打たない(プライマリ画面のときだけ注入)。
  オルタネート画面判定はシミュレータでエスケープシーケンス(ESC[?1049h/l)を
  流して追従を実証済み(2026-08-22)。
  ベル/OSC 9通知は**Agent個別に帰属できない**ため、セッション見出し配下の
  赤ベル行(通知メッセージ付き)として表示。
  検証済み(2026-08-22、開発Mac相手): herdr管理下の実Claude Code 3本
  (Idle/Idle/Running+cwd)とtmuxペイン内プロセスの同時検出、
  tmuxフォーカス(ssh exec経由でウィンドウ切替を確認)、herdrフォーカス(exit 0)。
  **実装の罠2つ**(踏んだ): ①発見コマンド自身のプロセス行がpsに写り込み、args内の
  マーカー文字列に`contains`が反応して以降のps行を捨てていた→マーカー判定は
  **行全体の完全一致**にする ②execチャネルのコマンドは**ユーザーのログインシェル**
  (fish等)で実行されるため、`c=$(…)`等のPOSIX構文がfishでは構文エラーになり
  行全体が死ぬ→**`sh -c '…'`で明示的にPOSIXシェルを挟む**。
  `remoteTitle` は値が変わったときだけ書く(シェルがプロンプト再描画のたびに
  同一タイトルを再送してもObservation発火させない)。
  将来拡張: 方式B(Claude Code hooksから専用OSCを吐かせてAgent個別の
  入力待ち/完了を精密に取る。サーバー側設定が必要)はA土台に上乗せ可能。
  **iOS制約**: アプリがバックグラウンドに回るとSSHは維持できないため、これは
  「アプリを開いている間(Split View併用含む)に見逃さない」ための機能。
  完全な放置監視はサーバー側tmux併用が前提。
  ベル配線はシミュレータで実証済み(サーバー側からセッションのttyへ `printf '\a'` →
  アプリのコールバック発火をログで確認)。
  **ストリップ帯そのものを出すかは `SessionManager.showsTabStrip`(=`chipTabs`が非空)で判定(2026-08-11)**:
  タブが1本だけの未接続ホームのときは素の＋しか出せず、サイドバー+ホームの＋と重複するため
  帯ごと非表示にする。接続を始めるとチップが出て自動で復帰する
  (この状態ではストリップ内のCmd+T/Wは効かないが、ホーム側の接続導線で代替できる)
- **ホーム画面(2026-08-11〜)**: iOS18の **sidebarAdaptable `TabView`** で
  Connections / SSH Keys / Known Hosts / Settings を切替える。既定は上部の横タブバー、
  タブバー左端のトグルで**縦サイドバーに変形**できる(横⇄縦をユーザーが選べる)。
  接続先が増えても鍵・ホスト・設定が下に埋もれない狙い(当初は1本のListに全部 →
  縦サイドバー固定 → 横⇄縦切替、とユーザーと反復)。タイトル/ブランドヘッダーは
  当面なし(サイドバーの "SanzuTerm" タイトルも詳細ペインタイトルも冗長として撤去)。
  Connectionsカテゴリは行タップで即接続、スワイプ削除、長押しで編集、右上＋で新規追加。
  接続編集シート・dev自動接続はTabViewの外側コンテナに付けてどのカテゴリでも効く。
  セッション系アラート(TOFU/エラー)はホームではなく**ルート(ContentView)常設**
  (接続開始でタブがターミナルページへ移り、ホームが画面に無いことがあるため)。
  接続先メタデータは `ConnectionStore`(JSON)、**パスワードだけKeychain**
  (接続先UUIDをアカウント名に個別保存。編集画面のパスワード欄は常に空で始まり、
  空のまま保存すると既存値を維持=秘密をUIに読み戻さない方針)。
  **新規接続のデフォルトは鍵認証**(SSHの作法。鍵が1本ならそれを自動選択、
  0本なら鍵ピッカー経由で生成に誘導される)。パスワードは明示的な選択
- **dev用ショートカット**: 環境変数 `SANZU_DEV_SSH` にJSONパスを渡すと起動時に自動接続する。
  シミュレータをCLIから動かして検証するためのもの:

```sh
# {"host":"127.0.0.1","port":2222,"user":"...","keyPath":"..."} を用意して
SIMCTL_CHILD_SANZU_DEV_SSH=/path/to/dev_ssh.json \
  xcrun simctl launch <UDID> com.hidapple.sanzuterm
```

  併せて `SANZU_DEV_AUTOFOCUS=1` を渡すと接続後にグリッドが自動で
  ファーストレスポンダーになる(simctlはタップを注入できないため、
  ソフトウェアキーボード関連のCLI検証にはこれが必要。2026-08-11追加)。
  シミュレータ側でハードウェアキーボード接続を切る(`ConnectHardwareKeyboard=false`)
  とソフトウェアキーボードが実際に表示される

## 7. 既知の制限・次にやること

| 項目 | 現状 | 方針 |
|---|---|---|
| IME(本命) | `UITextInput` v1実装済み。シミュレータで日本語入力(変換・候補・確定)の動作確認済み(2026-08-09) | 実機・多様なIME(ローマ字/かな/中国語等)での検証、音声入力、preeditの右端折り返し |
| Ctrl修飾キー | 実装済み: ハードウェア(pressesBegan)+ソフトウェア(キーバーのスティッキーCtrl)。Esc/Tab/矢印もキーバーに搭載 | 対話的な動作確認、Option-as-Meta(Alt+キー→ESCプレフィックス) |
| ホスト鍵検証 | TOFU+指紋確認UI実装済み。初回確認/一致スルー/不一致警告の3経路をシミュレータで検証済み(2026-08-09) | known_hosts管理UI(記録の閲覧・削除)、鍵ローテーション時のUX |
| 画面サイズ | 可変対応済み。ビューサイズ→列・行数を計算し、libghostty resize+`WindowChangeRequest` でリモートに伝搬(サーバー側PTYの追従をstty sizeで実証済み)。80×24は接続直後の初期値のみ | 回転・Split View・キーボード出現時の実機確認 |
| スクロールバック | 未対応(viewportのみ描画) | render state はviewport専用なので、スクロール時は別APIで履歴を読む |
| マウス対応 | タップ→クリック(press+release)実装済み(2026-08-22、§3.6)。リモートがマウストラッキング有効時のみ送信、無効時は従来のタップ動作 | スクロール(ボタン4/5をパンから)、ドラッグ(motion)、右クリック相当(長押し?)、モード無効時のタップでカーソル移動 |
| 描画性能 | スナップショット構築は行dirtyで増分化済み(2026-08-18、キーストローク7ms→0.3ms)。CoreText描画は全面(内容量に比例するので通常軽い) | さらに必要ならMetal+グリフアトラス+矩形差分描画へ。TerminalSnapshot境界の下だけ差し替え |
| UI磨き込み | 実機で発見済みの課題あり | ①(ステータスバー被り)は**接続中はタブストリップが上部を占めるため実質解消**(2026-08-11。ストリップ帯は複数タブまたは接続/接続中セッションがあるときのみ表示し、唯一の未接続ホームタブのときは`showsTabStrip`で帯ごと隠す——サイドバー+ホームの＋で足りるため) ②(キーボード表示で画面全体が上へずれてタブ・上部行・カーソルが見えなくなる)は**キーボードジオメトリの手動管理で解消**(2026-08-11。SwiftUI自動回避をオプトアウトし、グリッドが`keyboardWillChangeFrame`から重なり高さを引いて行数を報告——§4参照。シミュレータで再現→修正→スクリーンショット検証済み) ③(接続中にキャンセルできない)は**ターミナルページ化で解消**(2026-08-11。接続中ページにCancelボタン、`cancelConnect()`+世代カウンターで遅延コールバックを無効化) ④(接続タイムアウトが長い/無い)は**番犬タスクで解消**(2026-08-16。試行全体20秒・ホスト鍵プロンプト中は停止・TCPは明示10秒。黒穴サーバーで検証済み) ⑤(ハードウェアキーボード時にキーバーがvim等と重なる)は②の仕組みで**解消見込み**——キーバーの高さも同じ通知に載りグリッドが縮む。実機確認待ち。⑥(セッションを閉じるUI)はタブの×に統合済み。残りは②⑤の実機確認のみ |
| ホーム画面 | 接続先の保存・一覧・タップ接続・編集(2026-08-11)。コンパクトな行(深紅のアイコンタイル+認証バッジ)。**カテゴリナビ化(2026-08-11)**: Connections / SSH Keys / Known Hosts / Settings を iOS18 sidebarAdaptable `TabView`(横タブ⇄縦サイドバーをトグルで切替)で切替え。接続先が増えても鍵・ホスト・設定が埋もれない(横タブ/縦タブ/ハイブリッドを比較 → 縦固定を経て横⇄縦切替に落ち着いた)。タイトル類は当面なし。設定は1カテゴリに格上げ(旧⚙シートは廃止) | **アプリ内タブ実装済み(2026-08-11)**。OSマルチウィンドウ経由の複数セッションも検証済み(同日、追加実装ゼロ)——タブ×ウィンドウの組み合わせで自由に多重化できる。残り: 接続先の並べ替え・検索、タブの並べ替え(ドラッグ)、ライセンス全文の同梱(App Store提出前に必須) |
| ライブラリ追従 | libghostty-vt はpre-1.0でAPI不安定 | Ghosttyのcommit固定の仕組みを入れる(未着手)。swift-nio-ssh は 0.15.0 に固定済み |
| 認証方式 | パスワード / ed25519鍵(**鍵管理UI実装済み・実機検証済み 2026-08-10**: アプリ内で生成した鍵で鍵認証専用サーバーへのログイン成功。アプリ内生成が主経路・ペーストインポート併設・秘密鍵はKeychain保存でエクスポート不可・複数鍵の名前付き管理)。認証失敗はフェーズ付きエラーで即時報告 | パスフレーズ付き鍵のインポート、RSA/ECDSA、keyboard-interactive(NIOSSH未対応)、Secure Enclave(P-256のみのため要検討)、「この鍵をサーバーに登録」ヘルパー(ssh-copy-id相当) |

## 7.5 設定化候補リスト(将来の設定画面に昇格させる判断)

OSの慣習とターミナルの慣習が衝突する場面では唯一の正解がないため、
「意見のあるデフォルトを決め打ちし、ここに記録し、実ユーザーの要望が出たら
設定に昇格する」方針を取る。現在の決め打ち:

| 挙動 | 現在のデフォルトと理由 |
|---|---|
| ハードウェアCtrl+Space | システムの入力ソース切り替えに譲る(日本語入力優先のアプリだから)。NULはCtrl+@で代用可 |
| Option as Meta | 未実装(=OS標準の記号入力のまま)。emacs/zshユーザー向けに設定化候補 |
| キーバー構成 | esc/tab/ctrl/矢印固定。カスタマイズは設定化候補 |
| タップでのキーボード再表示 | 表示中のタップは何もしない(将来カーソル移動・選択に割当予定) |

## 8. 検証の作法(このリポジトリでの開発の進め方メモ)

- **C APIの規約が曖昧なときは、xcframework の macOS スライスに小さなCプログラムを
  リンクして先に検証する**(シミュレータより桁違いに速く回る)。render state の
  イテレータの渡し方はこの方法で確定させた
- エンドツーエンド検証は、ユーザーのSSH設定に触れない隔離sshd
  (scratchpad に host key / authorized_keys / sshd_config を生成、port 2222、鍵認証のみ)
  を立てて、`SANZU_DEV_SSH` 自動接続で行う
- ビルドは `make ipad` / `make sim`(Makefile)。生成物は固定パス `.build/` に出る。
  `project.yml` が原本で xcodeproj はコミットしない(`make gen` で再生成)
