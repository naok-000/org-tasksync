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
| §5.1 時計 | `org-tasksync--number-ops`、`org-tasksync--last-ts` | `OpTime.next(after:now:)`、`TaskStore.record` | なし |
| §5.3 本文の競合 | `org-tasksync--set-field`、`org-tasksync--body-key` | `Reducer.apply`、`TaskNode.bodyKey` | `reduce.json` |
| §6 繰り返しタスク | Emacs は org の `org-todo` に任せる | `OrgTimestamp.repeated(now:)`、`TaskActions.complete` | `repeat.json` |
| §7 暗号化 | `org-tasksync-seal`、`org-tasksync-open` | `ChaChaPolyCipher` | `crypto.json` |

## フィールドを足すとき

フィールドの一覧は両方の実装に散らばっている。足すときは、次のすべてを変える。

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
