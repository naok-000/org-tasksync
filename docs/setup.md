# セットアップ

全体の構成：

```
            ┌──────────── GitHub（プライベートリポジトリ。ログの置き場） ───────────┐
            │  log/mac.jsonl   log/linux.jsonl   log/iphone.jsonl                    │
            └───────▲───────────────────▲────────────────────────▲─────────────────┘
        git pull/push（自動）     git pull/push（自動）       GitHub API（自動）
                    │                   │                        │
             Mac の Emacs          Linux の Emacs           iPhone アプリ
           （org ファイル）       （org ファイル）        （キャッシュ）
```

- コミットや push は手動で行いません。Emacs は保存時と 5 分ごとに、iPhone は操作の 2 秒後・起動時・引っぱって更新したときに、自動で同期します。
- 各端末は自分のログファイルにしか書かないので、Git のコンフリクトは起きません。
- org ファイル自体はリポジトリに入れません。各端末の org ファイルは、ログから組み立てられます。
- org ファイルは、org-tasksync 以外の方法で端末間を同期しないでください。iCloud Drive や Git などでも同期すると、同じ変更が二つの経路から届き、その経路の側で競合します。今 iCloud Drive に置いている org ファイルは、各端末のローカルのディレクトリへ移してから始めます。

## 1. ログ用のリポジトリを作る

1. GitHub で **プライベート** リポジトリを作ります（例：`org-tasksync-data`）。「Add a README file」にチェックを入れて、ブランチ `main` を作っておきます。
2. org ファイルを管理している既存のリポジトリ（`life` など）とは分けてください。org ファイルを Git でも同期すると、上に書いた二重の同期になります。

## 2. Emacs（Mac / Linux）

### 2.1 ログのリポジトリを clone する

```bash
git clone git@github.com:<あなたのID>/org-tasksync-data.git ~/org-tasksync-data
```

パスワードを聞かれずに `git push` できる状態にしておいてください（SSH 鍵、または credential helper）。Emacs は裏で `git` を実行するので、対話的な入力はできません。

### 2.2 パッケージを読み込む

`emacs/org-tasksync.el` を load-path の通った場所に置くか、このリポジトリを clone して指定します。

```elisp
(add-to-list 'load-path "~/src/org-tasksync/emacs")
(require 'org-tasksync)

(setq org-tasksync-directory "~/org-tasksync-data"  ; 2.1 の clone
      org-tasksync-device "mac")                     ; Linux では "linux" など。英数字と - _ だけ

;; org-tasksync が同期するファイルを探す範囲。
;; 他の端末から届いたファイルも org-agenda に出るよう、ディレクトリを指定しておくと確実です。
(setq org-agenda-files (list org-directory))

(org-tasksync-mode 1)
```

同期するのは、最初の見出しより前に次の行を書いた org ファイルだけです。

```org
#+TASKSYNC: t
```

- この行のないファイルは、`org-agenda-files` に入っていても同期しません。`:ID:` も付けず、ログにも何も書きません。
- org-tasksync がこの行を探すのは、`org-agenda-files` のファイル、開いている org バッファ、他の端末がタスクを置いたファイルです。org ディレクトリの外のファイルは同期できません。
- iPhone から親なしで追加したタスクは `inbox.org` に入ります。`inbox.org` にもこの行を書いておいてください（§2.4）。

主な設定：

| 変数 | 既定値 | 説明 |
| --- | --- | --- |
| `org-tasksync-directory` | なし | ログのリポジトリ（`log/` を含むディレクトリ） |
| `org-tasksync-device` | ホスト名 | この端末の名前。英数字と `-` `_` だけ。ログのファイル名になる |
| `org-tasksync-org-directory` | `org-directory` | ログ中のファイル名の基準ディレクトリ |
| `org-tasksync-inbox-file` | `"inbox.org"` | ログの操作にファイルの指定がないときに使うファイル。iPhone は常に `inbox.org` を指定する |
| `org-tasksync-archive-method` | `tag` | アーカイブの表し方。`tag` は `:ARCHIVE:` タグ、`move` は `org-archive-subtree` でアーカイブファイルへ移す |
| `org-tasksync-transport` | `git` | `nil` にすると Git を使わない（Syncthing などでログを運ぶ場合） |
| `org-tasksync-encryption-key-file` | `nil` | 暗号化の鍵（Base64）を書いたファイル。init ファイルを公開の dotfiles で管理しているなら、こちらを使い、鍵のファイルはリポジトリの外に置く |
| `org-tasksync-encryption-key` | `nil` | 暗号化の鍵（Base64）を直接書く場合 |
| `org-tasksync-interval` | `300` | 自動同期の間隔（秒） |
| `org-tasksync-save-buffers` | `t` | 同期の前に、同期する org バッファの未保存の変更を保存する。org-agenda で状態を変えただけで保存していない変更も送られる。タイマーによる同期では、選択中のウィンドウのバッファは保存しない |
| `org-tasksync-bulk-limit` | `30` | 1 回の同期で、これより多くの見出しの変更があれば、記録せずに止めて確認する |

コマンド：

- `M-x org-tasksync-sync`：今すぐ同期
- `M-x org-tasksync-status`：端末ごとの最終操作・seq・エラーを表示
- `M-x org-tasksync-generate-key`：暗号化の鍵を作ってキルリングにコピー
- `M-x org-tasksync-accept-bulk-changes`：多数の変更で止まった同期を、そのまま記録して続ける
- `M-x org-tasksync-discard-local-changes`：多数の変更で止まった同期で、手元の変更を捨て、ログの内容で org ファイルを書き直す。本文が違っていた見出しには、手元の本文が `:CONFLICT:` ドロワーとして残る

### 2.3 最初の同期で起きること

- `#+TASKSYNC: t` を書いたファイルのすべての見出しに `:ID:` が付きます（保存時にも自動で付きます）。
- それらの全見出しぶんの `create` がログに書かれます。
- 2 台目の Emacs（Linux など）では、ログから org ファイルが作られます。作られたファイルの先頭には `#+TASKSYNC: t` が入るので、2 台目で同期の対象を設定し直す必要はありません。
- 2 台目に同じ名前で `#+TASKSYNC: t` のないファイルが既にあれば、そのファイルには書き込まず、警告を出します。届いたタスクはログに残っていて、そのファイルに `#+TASKSYNC: t` を書くと書き込まれます。そのファイルにもともとあった見出しも、そのとき同期の対象になります。
- 2 台目を古い org ファイルのコピーから始めても構いません。ID が同じ見出しは重複せず、ログにある新しい状態で上書きされます。コピー側の本文が違っていた見出しには、その本文が `:CONFLICT:` ドロワーとして残ります。

### 2.4 Emacs 側の挙動

- 普段どおり編集・保存するだけです。保存すると、前回同期したときとの差分がログに追記されます。
- 他の端末の変更は、該当する見出しだけを書き換えて保存し、開いている org-agenda を描き直します。未保存の変更があるバッファには触りません（`org-tasksync-save-buffers` が `t` なら同期の前に保存されます）。
- 1 回の同期で多数の見出しが変わる場合は、何も記録せずに止まって警告を出します。org ファイルを git で古い版に戻した、バックアップから戻した、といった場合に、他の端末の新しい変更を巻き戻さないためです。意図した一括編集なら `M-x org-tasksync-accept-bulk-changes` で送ります。
- すべての Emacs で同じ `org-todo-keywords` を使ってください。他の Emacs が付けたキーワードを知らない Emacs では、そのキーワードがタイトルの一部として表示されます（警告が出ます）。
- 繰り返しタスクを Emacs で DONE にしたときは、org-mode が次回の日付を計算し、その結果が送られます。iPhone で DONE にしたときは iPhone が計算した結果が届き、Emacs はそれを書き込むだけです（二重には進みません）。
- 本文を同時に編集して負けた方は、見出しの下の `:CONFLICT:` ドロワーに残ります。確認したらドロワーごと消してください。消したことは他の端末にも伝わり、そちらのドロワーや iPhone の表示も消えます。iPhone では、詳細画面の退避された本文を左にスワイプして片付けます。
- 見出しを削除したり `org-archive-subtree` で移したりすると、アーカイブとして記録されます（物理削除はしません）。org ファイルを丸ごと消した場合も、中の見出しがアーカイブされます。ただし、一度に半分以上のファイルが見つからないときは、設定の誤りとみなしてアーカイブせず、ログから作り直します。
- 同期するファイルから同期しないファイルへ見出しを refile すると、他の端末からはアーカイブしたように見えます。見出しは移した先のファイルに `:ID:` ごと残り、ログにも残るので、iPhone の「アーカイブ済み」から戻せます。ただし、戻すと移した先のファイルとは別に、元の場所にもう 1 つできます。同期しないファイルの中で加えた変更は送られません。
- 同期しないファイルから同期するファイルへ refile すると、新しいタスクとして送られます。前に同期するファイルから出した見出しなら、アーカイブが解かれ、出ていた間の変更と新しい場所が送られます。
- あとからファイルを同期の対象にするには、`#+TASKSYNC: t` を書いて保存します。最初の同期と同じく、`:ID:` が付き、`create` が送られます。
- 同期の対象から外すには、`#+TASKSYNC: t` の行を消して保存します。そのファイルの見出しは、他の端末からはアーカイブしたように見えます。ファイル自体はそのまま残り、付いていた `:ID:` も残ります。行を書き戻すと、アーカイブが解かれます。最上位の見出しが `org-tasksync-bulk-limit` より多いファイルでは、外すときと書き戻すときに、多数の変更として止まります。
- `inbox.org` に `#+TASKSYNC: t` がなければ、iPhone から追加したタスクは書き込まれず、警告が出ます。タスクはログに残っていて、行を書くと書き込まれます。`inbox.org` がなければ、行の入ったファイルが作られます。
- 見出しをコピーして貼ると `:ID:` も複製されます。同期のときに、元の見出しを残して、コピーの側に新しい ID を振ります。
- iPhone で、この Emacs が知らない TODO キーワードを付けることはありません。iPhone は、すべての Emacs が知っているキーワードだけを選択肢に出します。

## 3. iPhone アプリ

### 3.1 ビルドとインストール

アプリのビルド確認は GitHub Actions（macOS ランナー）で毎回行っています。実機へのインストールだけは Mac で行います。

1. Mac に Xcode（26 以降を推奨）と XcodeGen を入れます：`brew install xcodegen`
2. Xcode のプロジェクトを作ります：

   ```bash
   cd ios && xcodegen generate
   ```

   プロジェクトは共通ロジックのパッケージ（`ios/TaskSyncCore`）を相対パスで参照しています。`OrgTaskSync.xcodeproj` は必ず clone した `ios/` の中で生成・使用してください。別の場所に移したりコピーしたりすると `Unable to resolve module dependency: 'TaskSyncCore'` になります。
3. `ios/OrgTaskSync.xcodeproj` を開き、ターゲット OrgTaskSync の「Signing & Capabilities」で Team を自分の Apple ID にします。Bundle Identifier が他と重なる場合は変えてください。
4. iPhone をつないで Run します。無料の Apple ID の場合、7 日ごとに再インストールが必要です。

`Unable to resolve module dependency: 'TaskSyncCore'` と出る場合：

- 開いているのが clone した `ios/OrgTaskSync.xcodeproj` か確認する（同じ `ios/` に `TaskSyncCore/` フォルダがあること）
- Xcode のメニュー File → Packages → Reset Package Caches を実行し、続けて Product → Clean Build Folder（⇧⌘K）を実行してからビルドし直す
- それでも直らなければ、Xcode を閉じて `ios/OrgTaskSync.xcodeproj` を削除し、`xcodegen generate` で作り直す

### 3.2 アクセストークン

GitHub の Settings → Developer settings → Fine-grained personal access tokens で作ります。

- Repository access：ログ用のリポジトリだけ
- Permissions：Contents を **Read and write**

### 3.3 アプリの設定

ツールバー左の同期アイコン → 同期のシートで設定します。

- 転送方法：GitHub
- オーナー / リポジトリ名 / ブランチ（`main`）/ ログのフォルダ（`log`）
- アクセストークン
- この端末の名前：既定は `iphone`。英数字と `-` `_` で付けます。最初の操作を記録するまでのみ変更できます。アプリを入れ直すと、同じ名前でも別の書き手として記録されるので、名前が重なっても問題はありません。
- 暗号化：使う場合はオンにして鍵を入れます（「新しい鍵を作る」で作った鍵をコピーし、Emacs の `org-tasksync-encryption-key` にも設定します）。

閉じると同期が始まります。オフラインでも閲覧・操作でき、つながったときに送られます。

アーカイブしたタスクは、右上のメニューの「アーカイブ済み」から一覧でき、スワイプで元に戻せます。

## 4. Syncthing で運ぶ場合（任意）

Mac と Linux の間を Syncthing で運ぶ場合は、`org-tasksync-directory` を Syncthing の共有フォルダにし、`org-tasksync-transport` を `nil` にします。iPhone も使う場合は、どれか 1 台の Emacs だけが `git` で GitHub と同期し、残りの端末はその共有フォルダを Syncthing で受け取る、という構成にできます。ただし、すべての端末を Git に統一する方が単純です。

## 5. 困ったとき

- `M-x org-tasksync-status` で、各端末の最後の操作、最後の同期の結果、最後のエラーを確認できます。Git のエラーは `*org-tasksync-git*` バッファにも残ります。
- 「復号できない行」と出る場合は、暗号化の鍵が端末間で一致していません。「対応していない形式の行」と出る場合は、新しい版の端末があります。古い方の端末を更新してください。
- Emacs の状態キャッシュは `~/.emacs.d/org-tasksync-state.eld` です。消して同期し直すと、ログにある状態で org ファイルを書き直します。ログは消えません。キャッシュがない間の手元の変更のうち、本文は `:CONFLICT:` ドロワーに残り、それ以外は失われます。
