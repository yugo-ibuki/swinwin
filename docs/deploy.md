# リリース手順

swinwin のメンテナー向け手順です。利用者向けのインストール方法は [README](../README.md) を参照してください。macOS と Xcode Command Line Tools、対象リポジトリに push・リリース公開できる GitHub CLI（`gh`）が必要です。

## 1. バージョンと動作を確認する

1. `main` にリリース対象の変更を揃え、[`Support/Info.plist`](../Support/Info.plist) の `CFBundleShortVersionString` を新しいバージョンに更新します。`CFBundleVersion`（ビルド番号）も前回より増やし、コミットします。
2. リポジトリのルートでテスト・ビルド・署名検証を実行します。

   ```sh
   swift test
   ./scripts/build-app.sh
   codesign --verify --strict dist/swinwin.app
   git status --short --branch
   ```

3. GUI の動作は別途確認します。`./scripts/build-app.sh --install` で `/Applications/swinwin.app` を置き換え、実際に動いているバージョンを確認します。変更に関係する操作を試し、確認済みと未確認を [CHECKLIST.md](../CHECKLIST.md) で区別します。

   同じアプリ内の切り替えは、対象アプリの通常ウィンドウを現在のデスクトップに2枚だけ開いてから、次のコマンドで確認できます。swinwin が再起動し、フォーカスが **A → B → A** と移ることを実際に照合します。実行中はマウスやキーボードを操作しないでください。

   ```sh
   ./scripts/smoke-test-same-app.sh                   # ChatGPT
   ./scripts/smoke-test-same-app.sh com.google.Chrome # Chrome
   ```

   `PASS` のみ成功です。`SKIP`（終了コード2）は、swinwin のアクセシビリティ許可や対象ウィンドウなどの前提が揃っていません。`FAIL` は切り替え・確認に失敗しています。このテストはインストール済みアプリの選択・フォーカス処理を通しますが、物理キーの `⌥ Tab` が届くかどうかは別途手動で確認してください。

   **フォーカス・候補順・Space 移動を変更したリリースでは、ビルド成功だけで公開しません。** ChatGPT と Chrome の両方で上記の `PASS` を確認し、実際の `⌥ Tab` で素早く往復して、選んだウィンドウでクリックせず入力できることを確認します。Space やディスプレイ構成に関わる変更では、外部ディスプレイを外した直後の最初の `⌘ Tab` で別のデスクトップに切り替わることも確認します。`SKIP` や未確認の項目は `PASS` の代わりにしません。結果はテストしたバージョンとともに [CHECKLIST.md](../CHECKLIST.md) に記録します。

## 2. タグを push して Latest として公開する

作業ツリーがクリーンで、`main` の先頭が確認済みのコミットであることを確認します。変更点と配布形態（ソースのみ、または DMG 付き）を記載したリリースノートを、例では `/tmp/swinwin-release-notes.md` に用意します。既存のリリースタグは付け替えません。

```sh
version=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' Support/Info.plist)
tag="v${version}"

git push origin main
git tag -a "$tag" -m "swinwin ${version}"
git push origin "refs/tags/$tag"

gh release create "$tag" --verify-tag --latest \
  --title "swinwin ${version}" \
  --notes-file /tmp/swinwin-release-notes.md
```

**今後の通常公開は `--latest` を明示し、`--prerelease` は付けません。** ソースのみでも通常リリースにできます。上のコマンドでは DMG は添付されず、GitHub がタグから **Source code** アーカイブを生成します。

## 3. 公開結果を確認する

```sh
gh release view "$tag" --json url,tagName,isDraft,isPrerelease,assets
gh release view --json tagName,url
```

最初の結果でタグ、`isDraft: false`、`isPrerelease: false`、添付ファイルを確認します。2つ目で、Latest として取得されるタグが今回のものと一致することを確認します。

## DMG も配布する場合（任意）

リリース対象と同じコミットで `./scripts/package-dmg.sh` を実行します。`dist/release/` にバージョンとアーキテクチャを含む DMG が生成されます。Apple Silicon の例では `swinwin-v<version>-macos-arm64.dmg` です。対象アーキテクチャ、DMG 内のアプリと `/Applications` へのリンク、初回起動を確認し、配布する場合にだけ `gh release create` の引数に DMG のパスを追加します。リリースノートにも対象の Mac と [初回起動手順](../README.md#dmg-でインストールする) を記載します。

パッケージ作成は Apple の公証を行いません。署名の整合性検証に通っても Gatekeeper での起動承認とは別です。公証していない DMG はその旨を明記し、環境や組織のポリシーによって起動できない場合があることを案内します。
