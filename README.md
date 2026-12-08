# SanzuTerm

iPad向けのネイティブSSHクライアント(開発初期)。

既存のiOS向けSSHクライアントは日本語入力(IME)周りのバグが多い。**日本語入力が完璧に動くターミナル**を差別化ポイントとして開発する。

## アーキテクチャ

| 層 | 担当 | 状態 |
|---|---|---|
| VT(端末エミュレーション) | [libghostty-vt](https://libghostty.tip.ghostty.org/)(Ghosttyから抽出されたCライブラリ) | ✅ 組み込み済み |
| 描画 | 自作(まずCoreText、将来Metal化)。libghostty-vtのrender state APIを使う | ✅ CoreText版 |
| SSH | SwiftNIO SSH 0.15.0。パスワード / ed25519鍵認証、PTY+シェル。分割ペインは同一接続にシェルチャネルを多重化 | ✅ v1 |
| 入力・IME | `UITextInput` 自作実装。未確定文字列はローカルでオーバーレイ表示し、確定時にまとめて送信する方式。GhosttyのmacOS版 `NSTextInputClient` 実装を参考にする。貼り付けはCmd+V/キーバーのペーストキー(ブラケットペースト対応) | 暫定(UIKeyInput) |

現状はSSH経由で実際にシェルが使えるところまで:接続フォーム(パスワード認証)または `SANZU_DEV_SSH` 環境変数のdev設定(ed25519鍵認証、`Sources/ContentView.swift` 参照)で接続し、リモートのシェルがそのまま描画される。`TerminalEngine` はlibghostty-vtの `write_pty` コールバック(DA1等のクエリ応答)をSSH送信に配線済みで、fishのような問い合わせの多いシェルもハングしない。キーボードは `UIKeyInput` の暫定実装(ASCIIと矢印キーのみ。IMEは未対応、本命の `UITextInput` 実装で置き換える)。ホスト鍵検証は未実装(accept-all、`SSHConnection.swift` にTODO)。

描画の仕組み:`TerminalEngine`(`Sources/Terminal/`)がlibghostty-vtのrender state APIで画面を`TerminalSnapshot`(値型)に読み出し、`TerminalGridView`(`Sources/Rendering/`)がCoreTextでセルグリッドを描画する。色(16/256/TrueColor)・スタイル(bold/italic/underline/strike/inverse/faint)・全角ワイドセル・絵文字・カーソルをiPadシミュレータで確認済み。`ContentView`はデモ用VTシーケンスを流し、右上の時計を毎秒更新してスナップショット再生成を確認している。描画バックエンドは`TerminalSnapshot`境界で分離してあり、Metal化はエンジンに手を入れずに差し替え可能。

## 開発環境

- Nix(flake)で管理。devShellに **Zig 0.16.0**(Ghostty mainの要求バージョン)と XcodeGen が入る
- Xcode(iOS SDK / Metal Toolchain 込み)は Nix 管理外。`/Applications/Xcode.app` に必要
- Ghosttyのリポジトリを `~/dev/src/github.com/ghostty-org/ghostty` にcloneしておく(パスは `GHOSTTY_DIR` で変更可)

```sh
nix develop            # Zig + XcodeGen が入ったシェル
```

## ビルド手順

日常のビルド・インストールはMakefileにまとまっている:

```sh
make ipad IPAD=<id>  # 実機iPadへビルド→インストール→起動(要接続・ロック解除。idは `xcrun devicectl list devices` で確認)
make sim             # 起動中のシミュレータへビルド→インストール→起動
make help            # その他のターゲット
```

以下は初回セットアップと、Makefileが内部で行っていることの説明。

```sh
# 1. libghostty-vt の XCFramework をビルドして Vendor/ に配置
nix develop -c ./scripts/build-ghostty-vt.sh

# 2. Xcodeプロジェクト生成(project.yml が原本。xcodeproj はコミットしない)
nix develop -c xcodegen generate

# 3. ビルド
xcodebuild -project SanzuTerm.xcodeproj -scheme SanzuTerm \
  -destination 'generic/platform=iOS Simulator' build
```

普段の開発は `SanzuTerm.xcodeproj` をXcodeで開いて Cmd+R でよい。

## シミュレータでの起動(CLI)

```sh
# デバイス一覧から iPad の UDID を確認
xcrun simctl list devices available | grep iPad

UDID=<上で確認したUDID>
xcrun simctl boot $UDID   # ヘッドレス起動。画面を見るには Simulator.app が必要
open -a Simulator         # 起動済みデバイスにGUIウィンドウを付ける
APP=$(find ~/Library/Developer/Xcode/DerivedData/SanzuTerm-* \
  -name "SanzuTerm.app" -path "*iphonesimulator*" | head -1)
xcrun simctl install $UDID "$APP"
xcrun simctl launch $UDID com.hidapple.sanzuterm
```

## 注意点・ハマりどころ

- **libghostty のAPIは未安定**(pre-1.0、破壊的変更が予告されている)。Ghosttyのcommitを固定して意識的に追従する
- flakeは `mkShellNoCC` を使う。通常の `mkShell` だとNix stdenvのxcrunシムがXcodeを隠し、Zigが `DarwinSdkNotFound` で失敗する
- ghostty-vt.xcframework のシミュレータスライスはarm64のみ。`EXCLUDED_ARCHS[sdk=iphonesimulator*] = x86_64` を設定済み(project.yml)

## ライセンス

[MIT](LICENSE)
