# swinwin

## DMG でインストールする

1. [Releases](https://github.com/yugo-ibuki/swinwin/releases) に **DMG** が添付されていれば、ダウンロードして開きます。`macos-arm64.dmg` は Apple Silicon 搭載の Mac 用です。
2. `swinwin.app` を **Applications** にドラッグします。
3. 「アプリケーション」フォルダから swinwin を開きます。開発元を確認できないという警告で開けない場合は、公式 Release からダウンロードしたことを確認し、**システム設定 → プライバシーとセキュリティ → このまま開く**を選びます。[Apple の案内](https://support.apple.com/ja-jp/102445)

## 権限を許可する

1. メニューバーから **swinwin の設定… → 権限** を開きます。
2. **アクセシビリティ** の「許可をリクエスト」を押し、macOS の設定で **swinwin** をオンにします。
3. カードにサムネイルを表示する場合は、**画面収録** でも同じように **swinwin** をオンにします。「終了して再度開く」と表示されたら選びます。

## ウィンドウを切り替える

1. `⌘ Tab` でウィンドウ一覧を開きます。いま使っているアプリ内だけなら `⌥ Tab` です。
2. 最初の `Tab` で前面ウィンドウの次が選ばれます。`⌘` または `⌥` を押したまま、`Tab` や `←` / `→` で選びます。
3. `⌘` または `⌥` を離すと確定します。取り消すには `Esc` を押します。

## 別のデスクトップやディスプレイから選ぶ

1. **swinwin の設定… → 一般** で「他の Space のウィンドウを含める」をオンにします。外部ディスプレイの候補も表示する場合は「他のディスプレイのウィンドウを含める」もオンにします。
2. 一覧を開き、`⌘` または `⌥` を押したまま `A` / `D`（または `↑` / `↓`）でページを移ります。
3. `W` を押すとすべての候補を表示します。もう一度 `W` を押すと、選択中の候補があるページに戻ります。

**デスクトップごとの表示例**

![1台のディスプレイ内で、候補がデスクトップごとのブロックに分かれた全体表示](docs/images/swinwin-desktops.png)

**ディスプレイごとの表示例**

![内蔵ディスプレイと外部ディスプレイの候補が分かれ、それぞれの中がデスクトップごとのブロックになった全体表示](docs/images/swinwin-displays.png)

<details>
<summary>ソースからビルドする（任意）</summary>

1. macOS 14 以降で、Xcode または Command Line Tools を用意します。未インストールなら `xcode-select --install` を実行します。
2. [Releases](https://github.com/yugo-ibuki/swinwin/releases) の **Source code (zip)** を展開します。
3. 展開したフォルダで次を実行します。

   ```sh
   bash scripts/build-app.sh --install
   ```

</details>

メンテナー向け：[リリース手順](docs/deploy.md)
