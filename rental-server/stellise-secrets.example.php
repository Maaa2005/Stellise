<?php
// Rename this file to stellise-secrets.php and place it one level above
// the public document root. Never upload it inside public_html or www.
// サポートチャット（api/chat.php）とアプリ用API（api/v1/）で共用する。
return [
    // --- Gemini ---
    'gemini_api_key' => '',                         // 新しく発行したキー
    'gemini_model' => 'gemini-3.5-flash-lite',      // サポートチャット用
    'tasks_model_free' => 'gemini-flash-lite-latest',  // 無料版のタスク生成
    'tasks_model_premium' => 'gemini-flash-latest',    // Pro（執事モード）

    // --- アプリ用API（api/v1） ---
    'openweather_api_key' => '',
    'google_maps_api_key' => '',
    'firebase_project_id' => '',                    // GoogleService-Info.plist の PROJECT_ID
    // サービスアカウントJSON（Firebaseコンソール > プロジェクトの設定 > サービスアカウント）。
    // これも公開フォルダの外に置く。未指定なら秘密設定ファイルと同じ場所の stellise-service-account.json
    // 'firebase_service_account_path' => '/home/アカウント名/stellise-service-account.json',
    // 利用回数DBとキャッシュの置き場所。未指定なら同じ場所の stellise-data/
    // 'data_dir' => '/home/アカウント名/stellise-data',
    // 継続率の集計（/api/v1/stats）を見るための合言葉。長いランダムな文字列にする（openssl rand -hex 32）。
    // 空のままなら /stats は常に 404
    'admin_token' => '',
];
