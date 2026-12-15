# Stellise レンタルサーバー版

このパッケージは、さくらのレンタルサーバおよびXServerのPHP 8系環境向けです。

## 必要なもの

- PHP 8.1以降
- PHP cURL拡張
- Apacheの `.htaccess` と `mod_rewrite`
- Gemini APIキー

## 配置方法

1. `public_html` フォルダの「中身」を、契約サーバーの公開フォルダへアップロードします。
   - さくら：通常は `/home/アカウント名/www/`
   - XServer：対象ドメインの `public_html/`
2. `private/stellise-secrets.php` を、公開フォルダの1つ上へ置きます。
   - さくらの例：`/home/アカウント名/stellise-secrets.php`
   - XServer：対象ドメインの `public_html` と同じ階層へ置きます。
3. `stellise-secrets.php` を編集し、再発行したGemini APIキーを設定します。
4. 秘密設定ファイルのパーミッションは、可能なら `600` にします。
5. サイトの `/api/health.php` を開き、次のJSONが返ることを確認します。

```json
{"ok":true,"chatbotConfigured":true}
```

## 動作確認

- トップページが表示される
- `/api/health.php` が `chatbotConfigured: true` を返す
- ChatBotで「環境音は無料版でも使えますか？」と質問すると、Pro版限定と回答する
- マニュアルにない質問ではLINEサポートボタンが表示される

## APIキーについて

`stellise-secrets.php` は絶対に公開フォルダへ置かないでください。Gitにも追加しないでください。キーを変更した場合、PHPファイルやHTMLを再アップロードする必要はなく、この秘密設定ファイルだけを更新します。

## URL書き換えが動かない場合

通常は同梱の `.htaccess` により `/api/chat` が `api/chat.php` へ接続されます。サーバーでURL書き換えが無効な場合は、コントロールパネルまたはサポートへ `mod_rewrite` の利用可否を確認してください。

## アプリ用API（/api/v1）

2026-12 に PythonAnywhere から移したアプリのバックエンドです（理由は `docs/decisions/README.md` の A-1）。
アプリ 1.4 以降が `https://stellise-app.com/api/v1/...` を呼びます。

### 追加で置くもの（どちらも公開フォルダの外）

1. `stellise-secrets.php` に、`openweather_api_key`・`google_maps_api_key`・`firebase_project_id` を書き足す（`stellise-secrets.example.php` 参照）
2. Firebaseコンソール > プロジェクトの設定 > サービスアカウント >「新しい秘密鍵を生成」で落としたJSONを、`stellise-service-account.json` という名前で `stellise-secrets.php` と同じ場所に置く（パーミッション `600`）
3. `stellise-data/` は初回アクセス時に自動で作られる（利用回数のSQLiteと公開鍵キャッシュ）

### 動作確認

`https://stellise-app.com/api/v1/` を開き、`{"ok":true}` と出ることを確認する。
`false` なら、どの設定が抜けているかを合言葉付きで見る（`stellise-secrets.php` の `admin_token`。誰でも見られる形では詳細を返さない）:

```bash
curl -s -H "X-Admin-Token: $(cat ~/.config/stellise/admin_token)" https://stellise-app.com/api/v1/
```

`checks` に `false` の項目があれば、その設定が抜けている（キーの値そのものは表示されない）。

### サンドボックス購入（`allow_sandbox`）は本番でも `true` のままにする

審査通過後に切り替えたくなるが、**切らない**。理由:
- App Review は、公開中のアプリの**アップデートのたびに**サンドボックス環境で購入を試す。`false` にすると次の審査で「購入しても Pro にならない」として差し戻される（Apple も「本番で検証し、だめならサンドボックス」を推奨している）
- サンドボックスの購入を作れるのは、App Store Connect のチームが作ったテスト用アカウント・TestFlight のテスター・審査担当だけ。一般の人が作れる抜け道ではない
- 署名の検証（A-6）で、別アプリ（bundle_id 違い）のものは本番・サンドボックスとも拒否している

切り替えるのは、サンドボックスの購入が不正に使われている形跡（ログ）が出たときだけにする。

### テスト

```bash
php tests/php/run.php
# PHPがない場合（このMacなど）: docker run --rm -v "$PWD":/app -w /app php:8.1-cli php tests/php/run.php
```

外部APIはすべて偽物に差し替えるので、キーもネットワークも不要です。
