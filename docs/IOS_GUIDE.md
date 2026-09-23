# iOS開発ガイド — このリポジトリで使っているコンポーネント

SanzuTermのコードに登場するiOS特有のコンポーネント・概念を、登場箇所とセットで解説する。
一般的なプログラミング知識(struct/enum/クロージャ等)は前提とし、
「iOSをやったことがないと分からないもの」に絞る。
実装全体の設計は [ARCHITECTURE.md](ARCHITECTURE.md) を参照。

対象コード: `Sources/SanzuTermApp.swift` / `Sources/ContentView.swift` /
`Sources/Rendering/TerminalGridView.swift` / `Sources/Input/`

---

## 1. アプリの起動構造

```swift
// SanzuTermApp.swift — これがアプリ全体の入口
@main
struct SanzuTermApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
```

- **`@main`** — プログラムのエントリポイント指定。`main()` 関数を書く代わりにこの属性を付ける
- **`App`** — アプリ全体を表すprotocol。「このアプリはどんなシーン(画面のまとまり)を持つか」を宣言する
- **`Scene` / `WindowGroup`** — シーンは「ウィンドウ1枚ぶんのUI」の単位。
  `WindowGroup` は「このUIのウィンドウを複数開けてよい」という宣言で、
  iPadではSplit View / Stage Managerで同じアプリを2窓開ける形になる。
  **将来「複数のSSH接続を別ウィンドウで」をやるときはここが効いてくる**
- ここには他に設定画面用の `Settings`、メニューバー用の `MenuBarExtra`(macOS)などが入りうる

昔のiOSアプリ(UIKit時代)は `AppDelegate` / `SceneDelegate` というクラスに
ライフサイクルコールバックを書いていた。SwiftUIの `App` はその宣言的な置き換え。
古い記事を読むときはこの対応を知っておくと迷わない。

## 2. SwiftUIの動作モデル — 「Viewは画面の記述であって画面そのものではない」

UIKitでは `UIView` はオブジェクトで、`label.text = "..."` のように**ミューテート**する。
SwiftUIの `View` structは**画面がどうあるべきかの記述(設計図)**で、毎回作り直される。

```
状態が変わる → body が再評価される → 前回の記述と差分を取る → 実画面に最小限の変更を適用
```

つまり `ContentView` の `body` は1回だけ呼ばれるのではなく、**依存する状態が変わるたびに
何度でも呼ばれる**。だからbodyは軽く、副作用なしでなければならない。
Reactの仮想DOMと同じ考え方。

### モディファイアチェーン

```swift
// ContentView.swift
TerminalGridView(snapshot: session.snapshot, onInput: { session.send($0) })
    .fixedSize()
    .padding()
```

`.fixedSize()` や `.padding()` は**モディファイア**。元のViewを変更するのではなく、
**元のViewを包んだ新しいViewを返す**。そのため**順番に意味がある**:

```swift
Text("hi").padding().background(Color.red)   // 余白ごと赤くなる
Text("hi").background(Color.red).padding()   // 文字部分だけ赤、その外に余白
```

### レイアウトの基本原理

SwiftUIのレイアウトは「親がサイズを提案 → 子が自分のサイズを決めて返答 → 親が配置する」
という交渉プロトコル。後述の `fixedSize` や `intrinsicContentSize` はこの交渉への介入。

## 3. レイアウトコンポーネント詳解

### ZStack — 重ね合わせ

```swift
// ContentView.swift (TerminalScreen)
ZStack {
    Color(...)              // 下のレイヤー: 背景色
        .ignoresSafeArea()
    ScrollView(...) { ... } // 上のレイヤー: ターミナル本体
}
```

Stackファミリーは3種類:

| コンポーネント | 並べる方向 |
|---|---|
| `HStack` | 横 |
| `VStack` | 縦 |
| `ZStack` | **奥行き**(最初の子が一番下) |

ここでZStackを使っている理由: ターミナルのグリッドは80×24セルぶんの固定サイズしかなく、
画面の余白部分にも端末の背景色を敷きたい。そこで「全画面の背景色レイヤー」の上に
「スクロールするグリッド」を重ねている。

### セーフエリアと ignoresSafeArea

iPhoneのノッチ、iPadの角丸、下端のホームインジケータなど、
**コンテンツを置くべきでない領域**を除いた部分を**セーフエリア**と呼ぶ。
SwiftUIは既定で全Viewをセーフエリア内に収めるが、背景色まで避けてしまうと
ノッチ周りだけ黒くならず不格好なので、背景の `Color` にだけ
`.ignoresSafeArea()` を付けて画面の物理端まで塗り広げている。

`Color` が単なる色値ではなく**Viewとしても振る舞う**(領域を塗りつぶす矩形になる)のも
SwiftUIの特徴で、ZStackの背景レイヤーとして常套手段。

### グリッドはスクロールせず画面を埋める(現行設計)

初期実装ではグリッドが80×24固定だったため `ScrollView([.horizontal, .vertical])` +
`.fixedSize()`(親の提案サイズを無視して理想サイズを主張するモディファイア)で
はみ出しをスクロールさせていた。画面サイズ可変対応後は逆転し、
**グリッドが与えられた領域いっぱいに広がり、そこに入るセル数を端末側が採用する**:

```swift
// ContentView.swift (TerminalScreen)
TerminalGridView(
    snapshot: ...,
    onGridSizeChange: { cols, rows, cellPx in
        session.setGridSize(cols: cols, rows: rows, cellSizePx: cellPx)
    })
```

サイズ変化の検出はUIKit側の `layoutSubviews`(ビューのサイズが変わるたびに
呼ばれるレイアウトフック)で行い、`列数 = 幅÷セル幅` を計算してコールバックする。
同じサイズでの再レイアウトは重複報告しないよう前回値でガードしている。

キーボードの表示/非表示でも SwiftUI がセーフエリアを縮めてビューが小さくなる →
同じ経路で行数が減る、という動きになる(端末アプリとして自然な挙動)。
なおスクロールバック(過去の出力を遡る)は別機能として将来対応。

### Form / Section — 設定画面風UI

```swift
// ContentView.swift (ConnectForm)
Form {
    Section("接続先") {
        TextField("ホスト", text: $host)
        ...
    }
    Section { Button(...) }
    if case .failed(let message) = session.state {
        Section("エラー") { Text(message) }
    }
}
```

`Form` は「iOSの設定アプリ風の見た目」を丸ごとくれるコンテナ。
角丸のグループ、行間の罫線、ラベル配置などのスタイリングを全部OSに任せられる。
`Section` はその中の視覚的なまとまり(ヘッダ文字列付き)。

注目: **`if` がUIの中に直接書ける**。SwiftUIのbodyは「result builder」という
言語機能で解釈されるDSLで、`if` / `switch` / `ForEach` で条件付き・繰り返しUIを宣言できる。
エラーSectionは失敗時だけ「存在する」——表示/非表示の切り替えではなく、
UIツリーへの出現そのものが条件付きになる。

## 4. 入力コンポーネント

### TextField / SecureField と $(Binding)

```swift
@State private var host = ""
...
TextField("ホスト", text: $host)
SecureField("パスワード", text: $password)
```

`$host` の `$` は **Binding** を取り出す記法。Bindingとは「読み+書きの両方向参照」で、
TextFieldはユーザーの打鍵を `$host` 経由で `host` に**書き戻す**。
(`host` と書けば値のコピー=読み専用、`$host` と書けば双方向、という使い分け)

`SecureField` は入力が伏せ字になる版。パスワードマネージャ連携もOSが面倒を見る。

### 入力の振る舞いを変えるモディファイア

```swift
TextField("ホスト", text: $host)
    .textInputAutocapitalization(.never)  // 先頭を勝手に大文字化しない
    .autocorrectionDisabled()             // 自動修正(スペルチェック)を切る
    .keyboardType(.URL)                   // キーボード配列をURL向けに(./- が一等地に出る)
```

ホスト名・ユーザー名入力で必須の3点セット。付けないと「ubuntu」が「Ubuntu」に
勝手に直されるといった、SSH接続フォームとして致命的な親切が発動する。
`.keyboardType(.numberPad)`(ポート番号用)は数字だけのキーボードを出す。

### Button

```swift
Button(session.state == .connecting ? "接続中…" : "接続") {
    connectFromForm()   // trailing closureがタップ時のアクション
}
.disabled(session.state == .connecting || host.isEmpty || username.isEmpty)
```

`.disabled(条件)` で押せない状態にできる(見た目も自動でグレーアウト)。
「接続中は押せない」「必須項目が空なら押せない」をここで宣言している。

## 5. 状態管理 — 再描画は誰が起こすのか

SwiftUIの再描画トリガーは「状態の変化」だけ。その状態の持ち方が2系統ある。

### @State — View自身が持つ小さな状態

```swift
// ContentView.swift (ConnectForm)
@State private var host = ""
```

Viewはstructで毎回作り直されるため、普通のプロパティでは値が保持できない。
`@State` は「このViewの生存期間中、SwiftUI側のストレージに値を保持しろ」という指示。
フォームの入力値のような**そのView限りの状態**に使う。

`@State private var session = TerminalSessionModel()` のようにオブジェクトを
入れると「このViewが生きている間、モデルを1個だけ作って保持」になる。

### @Observable — モデルオブジェクトの監視

```swift
// TerminalSessionModel.swift
@Observable
final class TerminalSessionModel {
    private(set) var state: State = .disconnected
    private(set) var snapshot: TerminalSnapshot?
    @ObservationIgnored private var engine: TerminalEngine?
```

`@Observable` はマクロで、プロパティアクセスに監視コードを織り込む。
bodyの評価中に読まれたプロパティが記録され、**そのプロパティが変わったViewだけ**が
再評価される(粒度はプロパティ単位。モデル全体ではない)。

- `snapshot` に代入 → それを読んでいる `TerminalScreen` のbodyが再評価 → 画面更新。
  SSH出力が届くたびにこれが起きている
- `@ObservationIgnored` は監視対象から外す印。`engine` や `connection` は
  UIが直接読まないので追跡不要(かつ追跡させると意味のない再描画の種になる)

- **共有ストアの監視**(`CustomKeyStore.shared`、2026-09-23): `@Observable` は
  `@State` で持たなくても、**bodyの中で読めば追跡される**。`PaneView` は
  `CustomKeyStore.shared.keys` を読んで `TerminalGridView` に渡すだけで、
  エディタが `save` した瞬間にそのペインが再評価され、`updateUIView` 経由で
  UIKitのキーバーが組み直る。`static let shared` を `@MainActor` クラスに置くと
  Swift 6 の並行性検査でもアクセス側の隔離が自動的に揃う

補足: 2023年以前のコードでは `ObservableObject` + `@Published` + `@StateObject` という
旧世代の仕組みが使われている。古い記事を読むときは `@Observable` の前身と読み替える。

### alert と @Bindable — モーダルな確認ダイアログ

```swift
// ContentView.swift (ConnectForm) — ホスト鍵の指紋確認
@Bindable var session: TerminalSessionModel
...
form.alert(
    "初めて接続するサーバーです",
    isPresented: Binding(
        get: { session.hostKeyPrompt != nil },
        set: { if !$0 { session.respondToHostKeyPrompt(accept: false) } }
    ),
    presenting: session.hostKeyPrompt
) { prompt in
    Button("信頼して接続") { ... }
    Button("キャンセル", role: .cancel) { ... }
} message: { prompt in Text("指紋: \(prompt.candidate.fingerprint)") }
```

- **`.alert(...)`もモディファイア**。「この条件のときアラートが存在する」と宣言する
  (UIKitのように「表示しろ」と命令するのではない)。`isPresented` の Binding が
  false になると閉じる
- **カスタムBinding** — `Binding(get:set:)` で「モデルのプロンプト状態 ⇄ アラート表示」を
  変換している。ユーザーがアラート外で閉じた場合も `set(false)` が呼ばれるので、
  そこで「拒否」として扱い、SSHハンドシェイクの待機を必ず解決させる
- **`@Bindable`** — `@Observable` なモデルから `$session.xxx` の形でBindingを
  取り出せるようにするための属性
- **`role:`** — `.cancel` はキャンセルの定位置(左/下)に配置され、`.destructive` は
  赤字になる(鍵不一致時の「新しい鍵を信頼して接続」に使用)。役割をOSに伝えると
  見た目と配置はOSが決める、というiOSの流儀

### onAppear — ライフサイクルフック

```swift
.onAppear(perform: autoConnectFromDevConfig)
```

Viewが画面に現れたときに1回呼ばれる。dev用自動接続の発火点。
対になる `.onDisappear` や、非同期処理用の `.task`(消えるとき自動キャンセル)もある。

## 5.5 ローカライズ — String Catalog

UI文字列は**英語をベースに書き、日本語はString Catalogで供給**する
(`Sources/Localizable.xcstrings`)。

```swift
TextField("Host", text: $host)      // "Host" は文字列であり翻訳キーでもある
```

- SwiftUIの `Text` / `TextField` / `Button` 等が受け取る文字列リテラルは
  `LocalizedStringKey` 型で、**自動的にカタログを引く**。コード側に翻訳の
  仕組みは一切現れない
- `Localizable.xcstrings` はJSONで、キー(=英語原文)ごとに各言語の訳を持つ。
  英語はキー自身がそのまま表示されるので英語エントリは不要
- **補間はフォーマット指定子になる**: `Text("Key fingerprint for \(server):...")` の
  キーは `"Key fingerprint for %@:..."`。訳側では `%1$@` のような位置指定が使え、
  語順の違う言語でも安全に並べ替えられる
- ビルド時にカタログが `ja.lproj/Localizable.strings` にコンパイルされ、
  端末の言語設定に応じてOSが選ぶ
- 動作確認は起動引数で言語を強制できる:
  `xcrun simctl launch <UDID> com.hidapple.sanzuterm -AppleLanguages "(ja)"`
- UIKit側(`UITextField.placeholder` など)は `LocalizedStringKey` を受け取らないので、
  `String(localized: "Command")` で明示的にカタログを引く(カスタムキー編集シートの
  `CommandField`)

## 5.6 Keychainとシート群 — 鍵管理UIで使っているもの

- **Keychain**(`Security`フレームワーク、`Sources/SSH/Keychain.swift`):
  秘密情報のOS管理ストア。`SecItemAdd`/`SecItemCopyMatching`等のC由来APIを
  辞書で操作する古風な作り。SSH秘密鍵もパスワードも
  `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`
  (ロック解除中のみ読める・iCloud同期しない・バックアップ移行されない)で保存。
  known_hosts(公開情報→ただのJSONファイル)との対比がポイント。
  この辞書組み立てのボイラープレートは `Keychain`(read/readAll/write/delete)に
  集約してあり、`KeyStore`(鍵)と`ConnectionStore`(パスワード)が共用する
  ——アクセシビリティ属性を1つの書き込みパスで書き忘れる事故を防ぐため
- **caseless enum を名前空間に使うパターン**(`Keychain` / `AppSupport` /
  `ConnectionLauncher`):`case` を持たない `enum` はインスタンス化できない
  (`init`が無い)ので、「状態を持たず `static` 関数だけをまとめる箱」として
  Swiftで慣用的に使われる。`struct` でも書けるが、うっかり
  `Keychain()` と実体化されないぶん意図が明確。関連する非秘密ファイルの保存先と
  原子的書き込みは `AppSupport`(`Sources/SSH/AppSupport.swift`)に同じ発想で集約
- **`.sheet(isPresented:)` / `.sheet(item:)`** — モーダルシート。`item:`版は
  「この値が非nilの間シートが存在する」宣言で、値がシートの内容にもなる
  (鍵詳細で使用)。`Identifiable`が必要
- **`NavigationStack` + `.toolbar`** — シート内のタイトルバーとボタン配置。
  `placement: .cancellationAction` / `.confirmationAction` は「役割を伝えると
  位置はOSが決める」流儀(アラートの`role:`と同じ思想)
- **`TabView` + `.tabViewStyle(.sidebarAdaptable)`(ホーム画面のカテゴリナビ、iOS18)**
  — 1つの`TabView`が**上部の横タブバー**にも**左の縦サイドバー**にもなり、
  タブバー左端のトグルでユーザーが切り替えられる(iPadで「横タブ/縦タブどっちがいい?」を
  実機で選べる)。iOS18の新しい`Tab("タイトル", systemImage:, value:) { 中身 }`構文で
  各タブを宣言し、`TabView(selection: $選択)`の選択値(SanzuTermは`HomeCategory`列挙)と
  `value:`を対応させる。各タブの中身は自前の`NavigationStack`を持てる。
  **幅が狭いと横タブバーに寄る**など環境に応じて出し分く。選択タブがアクセント色で
  ハイライトされるのは「選択状態の正しい表示」で、§5.5の非選択NavigationLink tint化バグ
  (選択でないのに色が残る不具合)とは別物。
  参考: 2カラム固定なら`NavigationSplitView { サイドバー } detail: { 詳細 }`もあるが、
  横⇄縦を切り替えたい今回はsidebarAdaptable TabViewを採用した
- **`ViewModifier`(セッション系アラートの束ね)** — 複数のモディファイアを
  1つの部品にまとめて再利用/整理する仕組み。`struct X: ViewModifier` の
  `body(content:)` に「`content` へ何を付けるか」を書き、`.modifier(X(...))`で適用する。
  SanzuTermでは`ContentView`の`SessionAlerts`が例: ホスト鍵確認と接続失敗の
  2つの`.alert`を束ねてルートに常設している(アラートはページ(HomeView/TerminalScreen)
  ではなくセッションの関心事なので、ページ遷移をまたいで表示できる場所=ルートに置く)
- **`.task`(エージェントパネルのポーリング)** — Viewが画面に出ている間だけ走る
  非同期タスクを宣言するモディファイア。**Viewが消えると自動でキャンセル**されるのが
  肝で、パネルは `.task { while !Task.isCancelled { 各セッションをポーリング; 5秒sleep } }`
  と書くだけで「表示中だけ5秒おきにps実行、閉じたら止まる」が成立する。
  Timerの手動管理(開始/停止の対応漏れ)が要らない
- 参考: 時間経過そのもので再描画したい場合は `TimelineView` という専用Viewもある
  (旧パネルの「実行中」判定で使っていたが、Agent一覧化で不要になった)
- **`Menu`** — タップでドロップダウンを出すボタン(+ボタン→生成/インポートの選択)
- **`swipeActions` / `contextMenu`** — リスト行のスワイプ操作と長押しメニュー
- **`TextEditor`** — 複数行テキスト入力(鍵ペースト欄)。`TextField`の複数行版
- **`.textSelection(.enabled)`** — `Text`を選択・コピー可能にする(公開鍵表示)
- **`@Environment(\.dismiss)`** — 「自分を閉じる」操作の取得。シートやフルスクリーン
  カバーの中から呼ぶと自分が閉じる
- **`ContentUnavailableView`** — 「まだ何もない」状態の定型UI(アイコン+タイトル+
  説明)。ホーム画面の空状態で使用。自前でVStackを組むよりOS標準の見た目になる
- **`.overlay`** — Viewの上に別レイヤーを重ねるモディファイア(接続中の
  ProgressViewをリストに重ねる等)。ZStackのモディファイア版
- **ツールバーの`secondaryAction`** — 優先度の低いボタンはiPadでは「…」メニューに
  自動収納される(鍵管理ボタンがこれ)。画面幅に応じてOSが出し分ける
- **`confirmationDialog`** — 破壊的操作の前の確認。iPhoneでは下からのアクション
  シート、iPadでは**呼び出し元ビューからのポップオーバー**として出る(だから
  ボタン自身にモディファイアを付けてアンカーを教える)。タブを閉じる確認で使用。
  **罠: アンカー=モディファイアを付けたビュー**。共有stateで1個のダイアログを
  コンテナ(タブストリップ全体)に付けていたら、アンカーが曖昧になり吹き出しが
  **画面中央**から出た(2026-08-16に修正)。正解は各チップの×ボタン自体に付け、
  「自分のタブが閉じ待ちのときだけ出す」per-tabなBinding
  (`pendingClose?.id == tab.id`)で提示すること——タップした場所から出るようになる
- **`@AppStorage`** — UserDefaults(アプリの軽量な設定ストア)に直結した
  プロパティラッパー。**同じキーを読む全Viewが自動同期**するので、設定画面の
  Stepperとターミナル画面が同じ`terminalFontSize`を見るだけでライブ反映になる
- **`.tint()`** — アクセントカラーの一括適用。ルートViewに付けると配下の
  ボタン・リンク・トグル等が全部その色になる(SanzuTermは深紅)
- **`List`+`NavigationLink`の`Label`アイコン色の落とし穴**:`Label(_:systemImage:)`の
  アイコンは行のtintを継承する。プッシュ→ポップで戻ると行が一瞬選択状態を保持し、
  アイコンがシステム既定アクセント(青)で塗り直される(継承tintより選択強調が優先)。
  対策はアイコンを`Label { Text(...) } icon: { Image(...).foregroundStyle(...) }`で
  明示配色して遷移状態に依存させないこと(ホーム画面のSSHセクションで対応)
- **`Stepper` / `LabeledContent`** — 設定画面の定番部品。`LabeledContent`は
  「ラベル+値」の右寄せ行(バージョン表示など)を1行で書ける

## 6. UIKitに降りる — UIViewRepresentable

SwiftUIには「セルグリッドを自前のCoreTextコードで描く」ための低レベルAPIが無い
(`Canvas` はあるがテキスト描画の細かい制御に向かない)。そこで旧来のUIKitの
`UIView` を作り、SwiftUIに埋め込む。その橋が `UIViewRepresentable`:

```swift
// TerminalGridView.swift
struct TerminalGridView: UIViewRepresentable {
    var snapshot: TerminalSnapshot?
    var onInput: ((String) -> Void)?

    func makeUIView(context: Context) -> TerminalGridUIView {
        TerminalGridUIView()          // ① 最初に1回だけ: インスタンス生成
    }
    func updateUIView(_ view: TerminalGridUIView, context: Context) {
        view.snapshot = snapshot      // ② body再評価のたび: 状態をUIViewに流し込む
        view.onInput = onInput
    }
}
```

ライフサイクルが重要: **`makeUIView` は1回、`updateUIView` は毎回**。
SwiftUI側(毎回作り直る宣言の世界)とUIKit側(1個のオブジェクトをミューテートする世界)の
変換点がここ。UIView側は `snapshot` の `didSet` で `setNeedsDisplay()` を呼び、再描画につなげる。

(逆方向のイベント通知が複雑になる場合は `Coordinator` という仕組みを使うが、
現状はクロージャ `onInput` を渡すだけで足りている)

同じ橋を小物にも使っている(2026-09-23): 設定のカスタムキー編集シートの
`CommandField`(`Sources/CustomKeysView.swift`)は `UITextField` を包んだ
`UIViewRepresentable`。SwiftUIの `TextField` には smart quotes を切るモディファイアが
無く、シェルコマンドの `"` が `“` に化けるのを防ぐにはUIKitの `smartQuotesType = .no`
が要るため。往路は `updateUIView` で `field.text` に流し、復路は `.editingChanged` の
`UIAction` から `@Binding` に書き戻す(Coordinator不要の最小形)。
また `TerminalGridView` の `customKeys` はこの橋をデータが通る例:
`PaneView` が読んだストアの配列が `updateUIView` で UIView に流れ、UIView側の `didSet` が
差分のあるときだけキーバーを組み直す。逆向き(バー→SwiftUI)は
`onCustomKeyAction`(§7 inputAccessoryView の項)。

### UIView側の部品

```swift
// TerminalGridView.swift (TerminalGridUIView)
final class TerminalGridUIView: UIView {
    override func draw(_ rect: CGRect) { ... }
```

- **`draw(_:)`** — このViewのピクセルを自分で描くためのオーバーライドポイント。
  OSが「再描画が必要」と判断したときに呼ばれる。**直接呼んではいけない**。
  再描画してほしいときは `setNeedsDisplay()` で「汚れた」印を付けると、
  次の画面更新サイクルでOSが `draw` を呼ぶ(汚れマークの集約により、
  snapshot更新が連続しても描画は画面リフレッシュあたり1回に済む)
- **`isOpaque = true`** — 「このViewは不透明」とOSに約束して合成を高速化
- **`contentMode = .redraw`** — サイズ変更時に伸縮キャッシュではなく `draw` を呼び直させる
- **`intrinsicContentSize`** — 「このViewの理想サイズ」を返すcomputed property。
  セル寸法×80列×24行を返しており、SwiftUI側の `fixedSize()` がこの値を採用する。
  グリッド寸法が変わったら `invalidateIntrinsicContentSize()` で再交渉を要求する

## 7. キーボードとレスポンダチェーン

### first responder — 「キー入力は誰に届くのか」

iOSでは、キーボードイベントは**first responder**という役を持つ1個のオブジェクトに届く。
テキスト欄をタップするとキーボードが出るのは、そのテキスト欄がfirst responderに
なった結果である。自作Viewでキー入力を受けるには自分がその役を取りに行く:

```swift
// TerminalGridView.swift
override var canBecomeFirstResponder: Bool { onInput != nil }  // 役を引き受けられるか

@objc private func didTap(_ recognizer: UITapGestureRecognizer) {
    becomeFirstResponder()   // タップされたら役を取りに行く → キーボードが出る
}
```

「responder」の名の通り、イベントは first responder から親へ、届く先が
見つかるまで**チェーン**を遡る(レスポンダチェーン)。メニューのコピー&ペーストの
有効/無効判定などもこのチェーンで決まる。

罠: iPadキーボード右下の「閉じる」キーは**キーボードを隠すだけで
first responderは解除しない**。そのため次のタップで `becomeFirstResponder()` を
呼んでも「既にfirst responder」で何も起きず、キーボードが二度と出なくなる。
かといって毎タップでresign→becomeを回すと、キーボード表示中のタップのたびに
キーボードが一瞬沈んで戻る(実際に踏んだ)。

正解は「responder状態」と「キーボードの実際の表示状態」を区別すること。
表示状態は `UIResponder.keyboardDidShow/DidHideNotification` で追跡し、`didTap` は
まずタップをリモートに**マウスクリック**として提供してから(ARCHITECTURE.md §3.6。
リモートがマウストラッキング有効ならシーケンス送信して「消費」される):

- first responderでない → `becomeFirstResponder()`(キーボードが出る)
- first responderだがキーボード非表示(閉じるキーで隠された)→ resign→become で再表示
  (becomeは次のランループへ。同一タイミングだと進行中のresignと競合して失敗する)。
  ただしリモートがタップを消費した場合はスキップ——TUIのタブを叩いたのは
  キーボードを出せという意味ではない
- first responderでキーボード表示中 → 何もしない

タブ分割(ARCHITECTURE.md §6)では**グリッドが複数**あるが、first responderは
常に1つなのでキーボードの行き先は自然に「最後にタップしたペイン」になる。
モデル側の`focusedSessionID`はこのfirst responderの鏡で、`didTap`冒頭の
`onFocus`コールバックが同期する(分割ターゲットとフォーカス枠がキーボードと
ずれない)。

### キーボードのジオメトリ — SwiftUI自動回避の罠と手動管理

SwiftUIは既定で「キーボード回避」を行う: キーボード領域がセーフエリアの一種
(`SafeAreaRegions.keyboard`)としてレイアウトに差し込まれる。TextField中心の
フォームには便利だが、SanzuTermでは**レイアウトを縮める代わりに全体を上へ
平行移動**させる挙動になり、タブストリップとターミナル上部行が画面外へ消えた
(フレームをNSLogで実測して確認。ビュー原点が y=74 → y=-137)。

対処は2点セット:

- **`.ignoresSafeArea(.keyboard)`** をルートViewに付けて自動回避を丸ごと無効化。
  `ignoresSafeArea` は「edges(上下左右)」と「regions(通常のセーフエリア/
  キーボード)」の2軸で指定でき、`.keyboard` は領域だけを無視する。
  シート(`.sheet`)は独立した表示コンテキストなので、シート内のフォームでは
  自動回避が生き続ける——だからルートで切っても接続編集フォームは壊れない
- **`UIResponder.keyboardWillChangeFrameNotification`** をUIKit側(グリッド)で
  購読し、キーボード矩形(userInfoの `keyboardFrameEndUserInfoKey`、スクリーン座標)
  をウィンドウ座標に変換してビューとの交差高さを計算。その分を引いた高さで
  行数を計算し直す。show/hide/高さ変化(絵文字キーボード等)を1つの通知で拾える

もう1つの罠: **`intrinsicContentSize` のフィードバックループ**。UIViewの
「固有サイズ」をグリッドの現在サイズ(列×行)から返していると、
行数報告→端末リサイズ→スナップショット変化→固有サイズ変化→SwiftUI再レイアウト
→ビューサイズ変化→行数報告…という循環ができてレイアウトが振動する
(実測: rows 64→58→61→59→60と減衰振動)。「サイズは常に親(SwiftUI)が決め、
ビューは従うだけ」に一本化して解決した(`intrinsicContentSize` は実装しない)。

### UITextInput — IME対応のテキスト入力protocol

テキスト入力protocolは2段階ある:

| protocol | できること |
|---|---|
| `UIKeyInput` | 文字の挿入と削除だけ。IMEの変換中文字列は流れてこない |
| `UITextInput` | 上記+カーソル位置・範囲選択・**未確定文字列(マークドテキスト)** |

first responderが `UIKeyInput`(またはそれを継承する `UITextInput`)に適合していると、
OSは「テキストを受け取れる」と判断してソフトウェアキーボードを表示する。
本プロジェクトは `UITextInput` を実装済み
(`Sources/Input/TerminalGridUIView+TextInput.swift`)。

`UITextInput` は本来「エディタの文書全体」を晒す前提の大きなprotocolで、
実装には次の登場人物がいる:

- **`UITextPosition` / `UITextRange`** — 文書内の位置と範囲。抽象クラスで、
  自分の文書モデルに合わせてサブクラスを作る(`Sources/Input/TerminalTextModel.swift`)。
  ターミナルには「文書」が無いので、**未確定文字列だけを文書とみなす**モデルにし、
  位置は単なるUTF-16オフセット整数で表現している
- **`setMarkedText(_:selectedRange:)`** — IMEが変換中文字列を差し替えるたびに呼ぶ。
  ここで受けた文字列は**リモートに送らず**、カーソル位置のオーバーレイとして描画する
- **`insertText(_:)`** — 確定。ここで初めてSSHに送る。英数直接入力のときは
  変換なしでいきなりこれが呼ばれる
- **`caretRect(for:)` / `firstRect(for:)`** — キャレットの画面上の矩形。
  **IMEはこの矩形の近くに変換候補ウィンドウを出す**ので、ターミナルの
  カーソルセル座標から正しく計算することがUX上重要
- **`inputDelegate`** — 逆方向の通知チャネル。アプリ側が文書や選択を
  勝手に変えたときにUIKitへ知らせる(このアプリでは文書=preeditが
  IME経由でしか変わらないため、ほぼ出番がない)
- **`tokenizer`** — 単語・行単位の移動の定義。標準の
  `UITextInputStringTokenizer` をそのまま使う

### UITextInputTraits — キーボードの「親切」を切る

```swift
var autocorrectionType: UITextAutocorrectionType = .no
var autocapitalizationType: UITextAutocapitalizationType = .none
var smartQuotesType: UITextSmartQuotesType = .no        // " が " に化けるのを防ぐ
var smartDashesType: UITextSmartDashesType = .no        // -- が — に化けるのを防ぐ
...
```

`UITextInput` は `UITextInputTraits` も継承しており、これらのプロパティで
OSの自動変換を制御する。ターミナルは「打った通りのバイト」が届かないと
壊れるので全部切る。`keyboardType` だけは `.default` のまま
(`.asciiCapable` にすると日本語キーボードが選べなくなる)。

### 変換中のキーイベントの奪い合い

ハードウェアキーボードの矢印キーは、非変換中はシェルに送るべき
(`ESC[A` 等)だが、**変換中はIMEの候補選択に使われるべき**。
`keyCommands` が `isComposing` を見て空配列を返すことで、変換中の
キーイベントをIMEに素通しさせている。この切り替えを忘れると
「変換候補を矢印で選べない」というIMEバグの典型例になる
(既存ターミナルアプリの日本語入力バグはこの系統が多い)。

### UIKeyCommand — ハードウェアキーボードのキー割り当て

```swift
override var keyCommands: [UIKeyCommand]? {
    // 矢印キー・Escを宣言し、押されたらエスケープシーケンスに変換して送信
}
```

`insertText` に届くのは文字だけで、**矢印キーやEscは文字ではない**ので別枠。
first responderが `keyCommands` で「このキーを処理したい」と宣言する。
`wantsPriorityOverSystemBehavior = true` は「OSの既定動作(矢印でのフォーカス移動など)より
自分を優先しろ」という指定で、ターミナルには必須。

(修飾キー(Ctrl+C等)もこの仕組みで取れるが未実装。IME層と一緒に整備する)

### inputAccessoryView — キーボードに付属するバー

```swift
// TerminalGridView.swift
override var inputAccessoryView: UIView? { keyBar }
```

first responderがこのプロパティでViewを返すと、**ソフトウェアキーボードの
上端にくっついて一緒にスライドするバー**になる(高さは自分で決める)。
iOSキーボードに存在しないターミナル必須キー(Esc / Tab / Ctrl / 矢印)を
ここで提供している(`Sources/Input/TerminalKeyBar.swift`)。

- `UIInputView(inputViewStyle: .keyboard)` を親クラスにすると、
  キーボードと同じ背景ブラーが自動で付き、見た目が馴染む
- Ctrlキーは物理キーボードのように押しっぱなしにできないので、
  **スティッキー方式**(タップで武装→次の1文字に適用して自動解除)。
  ボタンの点灯状態は `isSelected` + `configurationUpdateHandler` で表現
- ボタンのアクションは古い`#selector`ではなく `UIAction { }` クロージャで登録
  (UIKitの近代的スタイル)
- **カスタムキー帯(2026-09-23)**: 組み込みキーの `UIStackView`(`fillEqually`)の右に
  `UIScrollView` + 横 `UIStackView` を置き、ユーザー定義キーを並べる。
  スクロール内容のサイズは `contentLayoutGuide`(中身)と `frameLayoutGuide`(枠)に
  制約を張って決める——中身の幅はスタックの内在サイズ任せ、高さだけ枠に揃える、
  というのが横スクロール帯の定石。`delaysContentTouches = false` でボタンが
  タッチ即座にハイライトする(既定ではスクロール判定のため遅延する)
- **優先度で縮む固定幅**: 組み込みグループの幅制約は `priority = .defaultHigh`(750)に
  しておき、狭いウィンドウでは必須制約(帯の幅≥0)に負けて縮む。必須(1000)にすると
  Auto Layout が「同時に満たせない」警告を吐いて片方を勝手に捨てる
- **`UIButton.menu` = 長押しメニュー**: `menu` を設定し `showsMenuAsPrimaryAction` を
  既定の false のままにすると、タップは通常のアクション、**長押しでメニュー**になる
  (カスタムキーの Edit/Delete)。`UIContextMenuInteraction` を自分で付ける必要はない。
  `UIAction(attributes: .destructive)` で赤い項目
- **UIKit→SwiftUI の逆方向通知**: バーは `CustomKeyAction`(add/edit/delete)を
  クロージャで報告するだけ。`TerminalGridView`(representable)の `onCustomKeyAction` を
  経由して `PaneView` の `@State editingCustomKey` に届き、`.sheet(item:)` が
  `CustomKeyEditor` を出す。UIKit側からSwiftUIのシートは出せないので、
  「意図を上に投げ、SwiftUIが状態を書き換えて表示する」形にする
- **`UIButton.Configuration` のキャプション**: `titleLineBreakMode = .byTruncatingTail`
  を指定しないと、幅が足りないときタイトルが**2行に折り返す**(ctrlが「ctr/l」になった。
  シミュレータのスクリーンショットで発見)。`contentInsets` を既定の12ptから8ptに
  詰めて56ptに "ctrl" を収めている

### paste(_:) と UIPasteControl — クリップボードからの貼り付け(2026-09-13)

iOSの「ペースト」には2つの顔がある(`TerminalGridView.swift` の Paste ブロック):

```swift
override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
    if action == #selector(paste(_:)) { return UIPasteboard.general.hasStrings }
    return super.canPerformAction(action, withSender: sender)
}
override func paste(_ sender: Any?) { /* UIPasteboard.general.string を送る */ }
```

- **`UIResponderStandardEditActions`**: `copy(_:)` / `paste(_:)` / `cut(_:)` … は
  `UIResponder` に生えている標準アクション。ハードウェアのCmd+Vは、iPadの
  メインメニュー(Edit > Paste)経由で first responder の `paste(_:)` を呼ぶ——
  ただし `canPerformAction` が true を返すときだけ。実装しなければ何も起きない
  (`UITextInput` に適合しても自動では付かない。UITextViewは自前で実装している)
- **許可バナー**: iOS 16 以降、アプリが `UIPasteboard.general.string` を
  プログラムから読むと「〜からペーストを許可しますか?」が出る。
  例外は①システム起点のペースト(Cmd+V/編集メニューの処理の中で読む)と
  ②`UIPasteControl`。`hasStrings` はバナー無しで問い合わせられる
- **`UIPasteControl`**(iOS 16+): システム提供の「ペースト」ボタン。
  `target`(`UIPasteConfigurationSupporting`。UIResponderなら何でもなれる)の
  `pasteConfiguration` に合う内容があるときだけ活性になり、タップで
  `target.paste(itemProviders:)` を呼ぶ。中身は `NSItemProvider` なので
  `loadObject(ofClass: NSString.self)` で**非同期に**取り出し、メインアクターへ
  戻してから使う。見た目は `UIPasteControl.Configuration`(displayMode /
  cornerStyle / 色)で寄せられるがフォントは変えられない——キーバーでは
  アイコンのみ表示にして他のキーと揃えた
- `isEnabled` はシステムが管理する(ペーストボードの中身で決まる)ので、
  IME変換中の無効化は `isUserInteractionEnabled` + `alpha` で表現している

### pressesBegan — ハードウェアキーの生イベント

```swift
// TerminalGridView.swift
override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
    // press.key?.modifierFlags に .control が入っていたら制御バイトに変換
}
```

`insertText` に届くのは「文字」だけで、**Ctrl+C のような修飾キー組み合わせは
文字にならない**(iOSはCtrlをテキスト入力の一部として扱わない)。
`pressesBegan` はテキスト化される前の物理キーイベント(`UIPress` / `UIKey`)を
受け取れるオーバーライドポイントで、ここでCtrl組み合わせを検出して
制御バイト(`文字 & 0x1f`)に変換する。処理したイベントは `super` に渡さない
ことで、後段のテキスト処理との二重発火を防ぐ。Cmd併用(システムショートカット)と
IME変換中は `super` に流して邪魔しない。

### UITapGestureRecognizer — タッチの解釈

```swift
addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(didTap(_:))))
```

生のタッチ座標から「タップ」「スワイプ」「ピンチ」等を判定するのが
ジェスチャレコグナイザ。`target:` / `action:` / `#selector` はUIKitの古い
コールバック様式(Objective-C由来のターゲット・アクションパターン)で、
`#selector` で指すメソッドには `@objc` 属性が要る。
`recognizer.location(in: self)` でタップ座標(pt)が取れる——didTapはこれを
画面スケール(`window?.screen.scale`)でデバイスピクセルに変換してから
リモートへのマウスクリック判定に渡す(ARCHITECTURE.md §3.6)。

スクロール(ARCHITECTURE.md §3.7)は**非表示のUIScrollViewを
「物理エンジン」として使う**(WWDC 2014 #235で示された定石):

```swift
scrollDriver.isHidden = true
scrollDriver.delegate = self
addSubview(scrollDriver)
addGestureRecognizer(scrollDriver.panGestureRecognizer)  // ← ここが肝
```

- スクロールビューの`panGestureRecognizer`を**自分のビューに移植**すると、
  タッチはこのビューで受けつつ、追従・慣性・減速の計算は
  UIScrollViewがcontentOffsetとしてやってくれる。デリゲートの
  `scrollViewDidScroll`でオフセットを端末の行位置にマッピングするだけ
- 自前の`UIPanGestureRecognizer`+行量子化を最初に実装したが、
  **慣性ゼロ+1セル分のデッドゾーン**で「反応が鈍い」と実機で不評、
  この方式に差し替えた(2026-08-30)
- スクロールビューのpanはトラックパッドの2本指スクロール/ホイールも
  ネイティブに扱う(自前panで必要だった`allowedScrollTypesMask`は不要)
- プログラムからオフセットを書くときは抑制フラグを立てて
  `scrollViewDidScroll`の反応を止める。**ジェスチャ中(isDragging/
  isDecelerating)はオフセットを書かない**——指がオーナー
- タップとの同居は従来どおり(パンは移動が始まるまで発火しない)

将来、テキスト選択(ドラッグ)、フォントサイズ変更(ピンチ)
を足すときは、それぞれのレコグナイザをここに追加していく。

### DragGesture — SwiftUI側のドラッグ(分割の境界、2026-09-13)

グリッド内のタッチは上のUIKitレコグナイザだが、ペイン間の境界はSwiftUIのビュー
なのでSwiftUIのジェスチャで扱う(`Sources/TerminalScreen.swift` の `SplitPaneView`):

```swift
Color.clear
    .frame(width: 16)                 // 1ptの線に重ねる透明なグラブ領域
    .contentShape(Rectangle())        // 透明でもヒット判定を持たせる
    .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .global)
        .onChanged { value in /* 開始時の比率 + 移動量 → tab.setSplitRatio */ }
        .onEnded { _ in /* 開始時の比率を捨てる */ })
    .onTapGesture(count: 2) { /* 50/50に戻す */ }
```

- **`coordinateSpace: .global`**: 既定の `.local` はビュー自身の座標系。ドラッグで
  境界自体が動くと原点も動き、移動量が自分を追いかけてジッタになる。
  画面座標で測れば、境界がどこへ動いても移動量=指の移動量
- **開始時の値に足す**: `onChanged` の `translation` は「開始点からの累積」なので、
  ドラッグ開始時の比率を `@State` に保存してそこに足す。最新の比率に足すと
  二重加算で暴走する
- **透明ビューのヒット判定**: `Color.clear` は `contentShape` を付けて初めてタッチを
  受ける。グラブ領域は親(1ptの線)より広いが、SwiftUIは親の枠外でもヒット判定する
  (`clipped()` しない限り)ので、線の両側8ptで掴める
- **`zIndex(1)`**: HStack/VStackでは後の子が上に描かれ、ヒット判定も上が勝つ。
  境界は1番目と2番目の間にあるので、そのままでは2番目のペインが境界の右/下半分の
  タッチを奪う。`zIndex` で境界を兄弟の上に置く
- **UIViewRepresentableの上のSwiftUIビュー**: グリッドはUIKitビューだが、その上に
  置いたSwiftUIビュー(ペインの×ボタンも同じ)がタッチを先取りする。裏返すと
  グラブ領域が広すぎると×ボタンのタップを飲み込む——16ptに抑えた理由
  (×は境界から6pt内側に始まる)
- simctlはドラッグを注入できない。比率の適用は `SANZU_DEV_AUTOSPLIT=<ratio>`
  (分割後にその比率を直接書くdevフック)で確認し、ドラッグ自体は手動確認

## 8. その他、コードに出てくるiOS文脈の小物

- **`UIFont` と `CTFont`** — 同じフォントオブジェクトの高レベル/低レベルの顔。
  `regular as CTFont` のようにキャスト1つで行き来できる(toll-free bridging)。
  CoreText描画の詳細は ARCHITECTURE.md §4
- **`UIGraphicsGetCurrentContext()`** — `draw(_:)` の中でだけ有効な描画先
  (`CGContext`)を取得する。CoreGraphicsの世界への入口
- **`ProcessInfo.processInfo.environment`** — 環境変数の読み取り。
  dev自動接続(`SANZU_DEV_SSH`)で使用。シミュレータには
  `SIMCTL_CHILD_` プレフィックスを付けた変数が透過する
- **バンドルとInfo.plist** — アプリの実体は `SanzuTerm.app` というディレクトリ
  (バンドル)で、メタデータが `Info.plist`。本プロジェクトでは
  `GENERATE_INFOPLIST_FILE: YES`(project.yml)でビルド時自動生成している
- **メインスレッド原則** — UIKit / SwiftUIの状態はメインスレッドからしか触れない。
  `TerminalSessionModel` が `@MainActor` なのはこの原則をコンパイラに強制させるため。
  NIOスレッドから `Task { @MainActor in ... }` でhopしてくる(ARCHITECTURE.md §5.4)
