# iOS アプリ（OrgTaskSync）

- `App/`：SwiftUI のアプリ本体（画面は `docs/design/screens.md` のとおり）
- `TaskSyncCore/`：画面に依存しない共通ロジックの Swift パッケージ（ログの読み書き、マージ、タイムスタンプと繰り返しの計算、アジェンダの組み立て、暗号化、GitHub への転送）
- `project.yml`：XcodeGen の定義。`xcodegen generate` で `OrgTaskSync.xcodeproj` を作ります

```bash
brew install xcodegen
cd ios && xcodegen generate && open OrgTaskSync.xcodeproj
```

- 対応 OS は iOS 17 以降です。iOS 26 の SDK でビルドすると、標準のバーやコントロールに Liquid Glass が自動で適用されます。
- `-demo` 引数で起動すると、サンプルデータが入った状態になります（保存はされません）。`-demoScreen detail|capture|sync|all` で、開く画面を指定できます。CI のスクリーンショットはこれで撮っています。
- 共通ロジックのテストは `swift test --package-path ios/TaskSyncCore`（macOS）で実行できます。
