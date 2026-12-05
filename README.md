# org-tasksync

Emacs の org-mode で管理している TODO を、Mac・Linux の Emacs と iPhone のどこから操作しても同じ状態にそろえるための仕組みです。

- **状態ではなく操作を記録する。** 各端末は自分専用のログ（`log/<端末名>@<install>.<年月>.jsonl`）にだけ追記し、全員のログを読んでフィールドごとに新しい方を採用します。同じファイルを複数の端末が書き換えないので、ファイル同期でのコンフリクトが起きません。
- **常時起動のサーバーは不要。** ログの置き場は GitHub のプライベートリポジトリです。Emacs は `git`、iPhone は GitHub API を使い、どちらも自動で同期します。これは個人で使う範囲での選択で、ログは汎用のファイルなので WebDAV などにも移せます（[0002](docs/decisions/0002-transport-ethics.md)）。
- **Emacs 側の体験はそのまま。** org-capture・org-agenda・普通の編集が使えます。
- **iPhone はオフラインでも使える。** つながったときに送ります。
- **暗号化もできる（任意）。** ChaCha20-Poly1305 で 1 行ずつ暗号化します。

## 構成

| パス | 内容 |
| --- | --- |
| [`docs/VISION.md`](docs/VISION.md) | 目指す姿と受け入れシナリオ |
| [`docs/design/screens.md`](docs/design/screens.md) | iPhone アプリの画面と表示内容 |
| [`docs/design/screenshots/`](docs/design/screenshots/) | シミュレーターで撮った画面（Actions の「Screenshots」を手動実行すると更新） |
| [`docs/protocol.md`](docs/protocol.md) | ログの形式とマージの規則（Emacs と iOS で共通） |
| [`docs/code-map.md`](docs/code-map.md) | プロトコルの各節を実装している場所。両方の実装を変えるときの手引き |
| [`docs/setup.md`](docs/setup.md) | セットアップ手順 |
| [`docs/decisions/`](docs/decisions/) | 設計上の判断の記録 |
| [`emacs/`](emacs/) | Emacs パッケージ `org-tasksync.el` とテスト |
| [`ios/`](ios/) | iPhone アプリ（SwiftUI）と共通ロジックの Swift パッケージ `TaskSyncCore` |
| [`testdata/`](testdata/) | Emacs と iOS の両方のテストで使うテストベクター |
| [`spec/`](spec/) | Emacs の同期の手順の TLA+ モデル。TLC で小さな構成を全通り調べる |

## テスト

GitHub Actions（`.github/workflows/ci.yml`）で次を毎回確認しています。

- Emacs 29 / 30 で `org-tasksync.el` をバイトコンパイルし、ERT を実行する
  - 複数端末のシナリオ：キャプチャの伝播、DONE と DEADLINE の往復、本文と状態の同時変更、本文の競合の退避、未保存バッファの保護、refile、アーカイブ、暗号化、書き込み途中のクラッシュ、古いコピーからの開始、キャッシュの削除、移動の循環、重複した ID、ファイルの削除
  - 繰り返しタスクのテストベクターが、実際の `org-todo` の結果と一致すること
- macOS で `TaskSyncCore` の `swift test` を実行する（同じテストベクター、暗号の相互運用、2 台の同期、再インストール）
- 2 台の Emacs と iPhone 役がランダムに編集・同期した後、全端末が同じ状態にそろうこと、誰も編集していない見出しへの操作が記録されないことを確かめるランダムテスト（`emacs/test/org-tasksync-fuzz.el`）を実行する
- macOS で、Emacs と `TaskSyncCore` が同じログを交互に読み書きする相互運用テスト（`scripts/interop.sh`、暗号化あり）を実行する
- XcodeGen でプロジェクトを作り、iOS シミュレーター向けにアプリをビルドする
- TLC で `spec/` のモデルを調べ、余計な操作を書かないこと、最終的にそろうこと、編集を失わないことを確かめる

`testdata/` のテストベクターは、マージの規則（`reduce.json`）、文字列の整形と行の読み方（`format.json`）、繰り返し（`repeat.json`）、暗号（`crypto.json`）、両方が持つ定数（`constants.json`）を、両方の実装に同じ答えで確かめさせるものです。

Linux でも、`flake.nix` の開発環境で全部のテストを流せます（暗号の相互運用だけは CryptoKit のある macOS が必要）。

```bash
nix develop -c emacs --batch -Q -L emacs -L emacs/test -l emacs/test/org-tasksync-test.el -f ert-run-tests-batch-and-exit
nix develop -c swift test --package-path ios/TaskSyncCore
nix develop -c scripts/interop.sh
```
