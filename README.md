# SanzuTerm

iPad向けのネイティブSSHクライアント。

既存のiOS向けSSHクライアントは日本語入力(IME)周りのバグが多い。**日本語入力が完璧に動くターミナル**を差別化ポイントとして開発した。

> **ステータス: 開発休止中(2026-12)。** 日常使いできるところまで実装し、実機(iPad Air 11" M3)で使っていたが、現在はメンテナンスしていない。App Store等での配布はしていないので、使うには自分でビルドする必要がある。

## 主な機能

- **日本語入力**: `UITextInput` の自前実装。変換中の文字列はリモートに送らずカーソル位置にオーバーレイ表示し、確定した分だけを送る。候補ウィンドウはカーソル位置に出る。Ctrl+Spaceは入力ソース切り替えに譲る
- **SSH**: パスワード / ed25519鍵認証。鍵はアプリ内で生成(Keychainに保存、エクスポート不可)またはOpenSSH形式の貼り付けでインポート。ホスト鍵はTOFU(初回に指紋確認、不一致時は警告)
- **タブと分割ペイン**: タブごとに縦横の分割(最大4ペイン)、境界ドラッグで比率変更。分割ペインは同じSSH接続にシェルチャネルを多重化するので、再認証なしで一瞬で開く
- **キーバー**: ソフトウェアキーボード上にEsc / Tab / スティッキーCtrl / 矢印 / ペースト。よく打つコマンドを1タップで送るカスタムキーも登録できる
- **ハードウェアキーボード**: Ctrl修飾キー、矢印 / Esc / Tab、Cmd+T / W / D などのショートカット
- **貼り付け**: Cmd+Vとキーバーのペーストキー。ブラケットペースト(モード2004)に対応
- **スクロールとマウス**: スワイプでスクロールバックを閲覧(less / vimでは矢印キー、マウストラッキング有効時はホイールとして送信)。タップはTUIへのクリックになる
- **Agentパネル**: 接続先で動いているClaude Code等のAIエージェントを一覧表示し、タップでそのtmux / herdrのペインへ移動する。裏タブでベルが鳴るとタブに赤いドットが付く
- **ホーム画面**: 接続先・SSH鍵・known hosts・カスタムキー・設定(フォントサイズ等)の管理

## アーキテクチャ

| 層 | 担当 |
|---|---|
| VT(端末エミュレーション) | [libghostty-vt](https://libghostty.tip.ghostty.org/)(Ghosttyから抽出されたCライブラリ) |
| 描画 | CoreTextによる自前のセルグリッド描画。libghostty-vtのrender state APIで画面を値型のスナップショットに読み出し、変更行だけ再描画する |
| SSH | [SwiftNIO SSH](https://github.com/apple/swift-nio-ssh) 0.15.0 |
| 入力・IME | `UITextInput` の自前実装(GhosttyのmacOS版 `NSTextInputClient` 実装を参考にした) |
| UI | SwiftUI(ターミナル本体はUIKitのビュー) |

各層の設計と「なぜこう作ったか」は [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) にまとめてある。

## 動作環境

- iPadOS 18以降(iPad専用)

## 開発環境

- Nix(flake)で管理。devShellに **Zig 0.16.0**(Ghostty mainの要求バージョン)と XcodeGen が入る
- Xcode(iOS SDK / Metal Toolchain 込み)は Nix 管理外。`/Applications/Xcode.app` に必要
- Ghosttyのリポジトリを `~/dev/src/github.com/ghostty-org/ghostty` にcloneしておく(パスは `GHOSTTY_DIR` で変更可)

```sh
nix develop            # Zig + XcodeGen が入ったシェル
```

## ビルド手順

初回は libghostty-vt の XCFramework をビルドして `Vendor/` に置く:

```sh
nix develop -c ./scripts/build-ghostty-vt.sh
```

以降のビルド・インストールはMakefileにまとまっている:

```sh
make ipad IPAD=<id>  # 実機iPadへビルド→インストール→起動(要接続・ロック解除。idは `xcrun devicectl list devices` で確認)
make sim             # 起動中のシミュレータへビルド→インストール→起動
make help            # その他のターゲット
```

`project.yml` が原本で、`SanzuTerm.xcodeproj` はコミットしない(`make gen` で再生成)。生成後はXcodeで開いて Cmd+R でもよい。実機へのインストールには `project.yml` の `DEVELOPMENT_TEAM` を自分のTeam IDに変える必要がある。

シミュレータで起動するには、先にiPadのシミュレータを起動しておく:

```sh
xcrun simctl list devices available | grep iPad
xcrun simctl boot <UDID>
open -a Simulator
make sim
```

CLIからの自動接続・自動分割・自動入力など、シミュレータ検証用の環境変数(`SANZU_DEV_*`)は [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) の§6を参照。

## 既知の制限

- アプリがバックグラウンドに回るとSSH接続は維持されない(iOSの制約。Mosh対応は未着手)
- 鍵はed25519のみ。パスフレーズ付き鍵・RSA / ECDSA・keyboard-interactive認証は未対応
- テキスト選択とコピー、OSC 52は未対応
- 描画はCoreTextのみ(Metal化は未着手)

その他の未完了項目は [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) の§7を参照。

## 注意点・ハマりどころ

- **libghostty のAPIは未安定**(pre-1.0、破壊的変更が予告されている)。Ghosttyのcommitを固定する仕組みは入れていないので、最新のGhosttyでは `TerminalEngine` の修正が必要になる可能性がある
- flakeは `mkShellNoCC` を使う。通常の `mkShell` だとNix stdenvのxcrunシムがXcodeを隠し、Zigが `DarwinSdkNotFound` で失敗する
- ghostty-vt.xcframework のシミュレータスライスはarm64のみ。`EXCLUDED_ARCHS[sdk=iphonesimulator*] = x86_64` を設定済み(project.yml)

## ライセンス

[MIT](LICENSE)
