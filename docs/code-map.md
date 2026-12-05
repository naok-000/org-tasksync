# プロトコルと実装の対応

プロトコルの規則は、Emacs と iPhone アプリの両方に実装してある。この表は、`docs/protocol.md` の各節を実装している場所を示す。どちらかを変えたら、表の同じ行のもう一方も変え、`testdata/` のベクターで一致を確かめる。

| protocol.md | Emacs `emacs/org-tasksync.el` | iPhone `ios/TaskSyncCore/Sources/TaskSyncCore/` | 共通のベクター |
| --- | --- | --- | --- |
| §1 ファイル配置、`writer` | `org-tasksync--log-file-re`、`org-tasksync--new-writer`、`org-tasksync--log-file` | `Writer.swift` | `format.json` の `file_names` |
| §2 行、暗号化の前後 | `org-tasksync--parse-line`、`org-tasksync--encode-line`、`org-tasksync--decode-line` | `LineCodec.swift` | `format.json` の `lines`、`crlf_log`、`crypto.json` |
| §3 操作の検証 | `org-tasksync--valid-op-p`、`org-tasksync--valid-value-p`、`org-tasksync-valid-file-p` | `Op.isValid`、`Op.isValidValue`、`Op.isValidFile` | `format.json` の `lines` |
| §3.1 親とファイル、循環 | `org-tasksync--tree`、`org-tasksync-effective-parent`、`org-tasksync-effective-file` | `TaskState.effectiveParents`、`TaskState.effectiveFile(of:)` | `reduce.json` |
| §3.2 フィールドの値、整え方 | `org-tasksync--normalize`、`org-tasksync-sanitize-title`、`org-tasksync-sanitize-body` | `TaskNode.json`、`TaskNode.set`、`TaskActions.sanitizeTitle`、`TaskActions.sanitizeBody` | `format.json` の `sanitize_title`、`sanitize_body` |
| §3.3 端末の設定 | `org-tasksync--keyword-ops`、`org-tasksync--config-refresh-ms` | `TaskState.keywords`、`TaskState.configLifetime` | なし。Emacs は `org-tasksync-test-keywords-config`、iPhone は `testKeywordsAreMergedAndExpire` |
| §4 タイムスタンプ | `org-tasksync-ts-normalize`、`org-tasksync-ts-to-org` | `OrgTimestamp.swift` | `format.json` の `timestamps` |
| §5 マージの順序 | `org-tasksync--op<`、`org-tasksync-reduce` | `Op.ordered`、`Reducer.reduce` | `reduce.json` |
| §5.1 時計 | `org-tasksync--number-ops`、`org-tasksync--note-ts` | `OpTime.next(after:now:)`、`TaskStore.record` | なし |
| §5.3 本文の競合 | `org-tasksync--set-field`、`org-tasksync--body-key` | `TaskNode.set`、`TaskNode.bodyKey` | `reduce.json` |
| §6 繰り返しタスク | Emacs は org の `org-todo` に任せる | `OrgTimestamp.repeated(now:)`、`TaskActions.complete` | `repeat.json` |
| §7 暗号化 | `org-tasksync-seal`、`org-tasksync-open` | `ChaChaPolyCipher` | `crypto.json` |

## フィールドを足すとき

フィールドの一覧は両方の実装に散らばっている。足すときは、次のすべてを変える。どこかを変え忘れても、テストもコンパイルも失敗しない。そのフィールドは知らないフィールドとして保たれ、表示されないだけである。

- `docs/protocol.md` の §3.2 の表。
- Emacs
  - `org-tasksync-fields`
  - 値の読み書き：`org-tasksync--normalize`、`org-tasksync--value-to-json`、`org-tasksync--valid-value-p`
  - org ファイルとの間：`org-tasksync--read-entry`、`org-tasksync--write-entry`
- iPhone
  - `TaskNode` のプロパティと、`TaskNode.json`、`TaskNode.set`
  - `Op.isValidValue`
  - 作るとき：`TaskActions.create`
  - 表示と編集：`OpDescriber.swift`、`ios/App/Views/TaskDetailView.swift`
- ベクター：`testdata/reduce.json` に、そのフィールドを含む例を足す。

## TLA+のモデルとの対応

`spec/OrgTaskSync.tla`は、Emacsの同期の手順を写したモデルである。何を確かめたかは`docs/decisions/exp-formal.md`にある。モデルは`emacs/org-tasksync.el`と手で合わせている。同期の手順を変えたら、この表の同じ行の演算子も変え、`spec/check.sh`でTLCを動かす。CIはモデルを調べるが、モデルとコードがずれたことは検出しない。直し忘れると、TLCは古い設計を確かめ続ける。

| `spec/OrgTaskSync.tla` | `emacs/org-tasksync.el` |
| --- | --- |
| `Merge`、`Node` | `org-tasksync-reduce`、`org-tasksync--set-field` |
| `Key`、`Less` | `org-tasksync--op<` |
| `EffParent`、`Walk` | `org-tasksync--tree`、`org-tasksync-effective-parent` |
| `Derive` | `org-tasksync-effective-file`、`org-tasksync-effectively-archived-p`、`org-tasksync--ancestors` |
| `Stamp`、`MaxTs` | `org-tasksync--number-ops` |
| `SyncF` | `org-tasksync-sync-local` |
| `SyncF`の`ent` | `org-tasksync--collect`、`org-tasksync--take-file` |
| `DiffOps` | `org-tasksync--diff-entry`、`org-tasksync--field-ops`、`org-tasksync--move-ops`、`org-tasksync--merged-place-p` |
| `VanishedOps`、`MovedAway` | `org-tasksync--vanished-ops`、`org-tasksync--vanished-p`、`org-tasksync--moved-away-with-ancestor-p` |
| `SortIds`、`Before` | `org-tasksync--ids-to-write` |
| `ApplyAll` | `org-tasksync--apply` |
| `ApplyNode` | `org-tasksync--apply-node`、`org-tasksync--cache-current-p`、`org-tasksync--shown-as-merged-p`、`org-tasksync--in-deferred-file-p`、`org-tasksync--outcome` |
| `UpdatePresent` | `org-tasksync--update-present`、`org-tasksync--move-into-place`、`org-tasksync--buffer-with-id`、`org-tasksync--update-in-place`、`org-tasksync--shown-outcome` |
| `InsertAbsent` | `org-tasksync--insert-absent`、`org-tasksync--move-into-place`、`org-tasksync--insert-new` |
| `WriteFields` | `org-tasksync--write-entry`、`org-tasksync--write-heading-line` |
| `Record`、`Cached`、`NoCached` | `org-tasksync--record-in-cache`、`org-tasksync--record-hidden`、`org-tasksync-cached` |
| `Sub`、`MoveSub`、`DelSub` | `org-tasksync--cut-subtree`、`org-tasksync--insert-subtree`、`org-tasksync--goto-insertion-point` |
| `ReadBack` | `org-tasksync--read-entry`での読み返し |
| `EditVal`、`ToggleArchive`、`Refile`、`Delete`、`Add`、`Save` | ユーザーの操作。`org-tasksync-fuzz--emacs-step`と同じ種類 |
| `PhoneAction` | iPhoneアプリの操作。`org-tasksync-fuzz--iphone-step`と同じ種類 |
| `Deliver` | ログの転送。`git pull`やSyncthing |
