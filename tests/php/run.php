<?php
declare(strict_types=1);

/**
 * API v1 のテスト。ネットワークは使わない（外部APIはすべて偽物に差し替える）。
 *   php tests/php/run.php
 */

$root = dirname(__DIR__, 2) . '/website/api/v1/lib';
require $root . '/core.php';
require $root . '/firebase.php';
require $root . '/quota.php';
require $root . '/premium.php';
require $root . '/events.php';
require $root . '/handlers.php';

const PROJECT = 'stellise-test';
const NOW = 1_800_000_000;

$dataDir = sys_get_temp_dir() . '/stellise-test-' . bin2hex(random_bytes(4));
mkdir($dataDir);

// --- テスト用の鍵と証明書（Firebase の署名鍵の代わり） ---
$key = openssl_pkey_new(['private_key_bits' => 2048, 'private_key_type' => OPENSSL_KEYTYPE_RSA]);
$csr = openssl_csr_new(['commonName' => 'test'], $key);
$cert = openssl_csr_sign($csr, null, $key, 1);
openssl_x509_export($cert, $certPem);
openssl_pkey_export($key, $privatePem);
file_put_contents($dataDir . '/sa.json', json_encode([
    'client_email' => 'sa@test.iam.gserviceaccount.com',
    'private_key' => $privatePem,
    'token_uri' => 'https://oauth2.googleapis.com/token',
]));

function make_token(array $overrides = [], string $kid = 'kid1'): string
{
    global $privatePem;
    $header = base64url_encode(json_encode(['alg' => 'RS256', 'kid' => $kid]));
    $payload = base64url_encode(json_encode($overrides + [
        'aud' => PROJECT,
        'iss' => 'https://securetoken.google.com/' . PROJECT,
        'sub' => 'user-1',
        'iat' => NOW - 60,
        'auth_time' => NOW - 60,
        'exp' => NOW + 3600,
    ]));
    openssl_sign("{$header}.{$payload}", $sig, $privatePem, OPENSSL_ALGO_SHA256);
    return "{$header}.{$payload}." . base64url_encode($sig);
}

/** 1テストごとに環境を作り直す。$fake は [URLの一部 => 応答] */
function setup(array $fake = [], ?string $dir = null): void
{
    global $dataDir, $certPem, $calls;
    $dir ??= $dataDir . '/' . bin2hex(random_bytes(4));
    @mkdir($dir);
    $GLOBALS['stellise_now'] = NOW;
    unset($GLOBALS['stellise_apple_root']);
    $GLOBALS['stellise_config_override'] = [
        'gemini_api_key' => 'g', 'gemini_model_free' => 'lite', 'gemini_model_premium' => 'flash', 'gemini_model_fallback' => 'backup',
        'openweather_api_key' => 'w', 'google_maps_api_key' => 'm',
        'firebase_project_id' => PROJECT, 'service_account_path' => $dataDir . '/sa.json',
        'data_dir' => $dir, 'bundle_id' => 'com.yuutokiwai.Stellise.dev', 'allow_sandbox' => true, 'admin_token' => 'secret-admin',
    ];
    $GLOBALS['stellise_quota_pdo'] = new PDO('sqlite::memory:');
    $GLOBALS['stellise_quota_pdo']->setAttribute(PDO::ATTR_ERRMODE, PDO::ERRMODE_EXCEPTION);
    quota_migrate($GLOBALS['stellise_quota_pdo']);
    $calls = [];
    $fake += [
        'securetoken@system' => ['status' => 200, 'body' => json_encode(['kid1' => $certPem]), 'headers' => ['cache-control' => 'max-age=600']],
        'oauth2.googleapis.com/token' => ['status' => 200, 'body' => json_encode(['access_token' => 'at', 'expires_in' => 3600])],
    ];
    $GLOBALS['stellise_http'] = static function (string $method, string $url, array $headers, ?string $body) use ($fake): array {
        global $calls;
        $calls[] = [$method, $url, $body];
        foreach ($fake as $needle => $response) {
            if (str_contains($url, $needle)) {
                return $response + ['headers' => []];
            }
        }
        return ['status' => 0, 'body' => '', 'headers' => []];
    };
}

function call(string $method, string $path, array $query = [], ?string $token = null, string $body = ''): ApiResponse
{
    $headers = $token === null ? [] : ['Authorization' => 'Bearer ' . $token];
    return handle_api(new ApiRequest($method, $path, $query, $headers, $body));
}

/** user-1 の状態を作る。free=3朝無料も終わった人、trial=体験中、paid=購入済み */
function as_user(string $state, string $uid = 'user-1'): void
{
    $now = NOW;
    [$firstSeen, $trialEnds, $purchase] = match ($state) {
        'free' => [$now - 5 * 86400, $now - 86400, 0],
        'trial' => [$now - 3600, $now + 2 * 86400, 0],
        'paid' => [$now - 30 * 86400, $now - 20 * 86400, $now + 20 * 86400],
    };
    premium_db()->prepare('INSERT OR REPLACE INTO entitlements (uid, first_seen, trial_ends, purchase_expires, updated) VALUES (?, ?, ?, ?, ?)')
        ->execute([$uid, $firstSeen, $trialEnds, $purchase, $now]);
}

function called(string $needle): int
{
    global $calls;
    return count(array_filter($calls, static fn ($c) => str_contains($c[1], $needle)));
}

$tests = [];
$tests['health は設定の有無だけを返す'] = function () {
    setup();
    $r = call('GET', '/');
    assert($r->status === 200);
    assert($r->body['checks']['gemini'] === true);
    assert(!str_contains(json_encode($r->body), '"g"'));
};
$tests['未知のパスは404、メソッド違いは405'] = function () {
    setup();
    assert(call('GET', '/nope')->status === 404);
    $r = call('GET', '/suggest_tasks');
    assert($r->status === 405 && $r->headers['Allow'] === 'POST');
};
$tests['正しいIDトークンは通る'] = function () {
    setup();
    assert(firebase_verify_id_token(make_token()) === 'user-1');
};
$tests['期限切れ・別プロジェクト・改ざん・未知の鍵は拒否'] = function () {
    setup();
    assert(firebase_verify_id_token(make_token(['exp' => NOW - 1000])) === null);
    assert(firebase_verify_id_token(make_token(['aud' => 'other'])) === null);
    assert(firebase_verify_id_token(make_token(['iss' => 'https://evil'])) === null);
    assert(firebase_verify_id_token(make_token(['sub' => ''])) === null);
    assert(firebase_verify_id_token(make_token([], 'unknown')) === null);
    [$h, $p, $s] = explode('.', make_token());
    $forged = base64url_encode(json_encode(['aud' => PROJECT, 'iss' => 'https://securetoken.google.com/' . PROJECT,
        'sub' => 'admin', 'iat' => NOW, 'auth_time' => NOW, 'exp' => NOW + 99]));
    assert(firebase_verify_id_token("{$h}.{$forged}.{$s}") === null);
    $none = base64url_encode(json_encode(['alg' => 'none', 'kid' => 'kid1']));
    assert(firebase_verify_id_token("{$none}.{$p}.") === null);
};
$tests['公開鍵はキャッシュされ、毎回取りに行かない'] = function () {
    setup();
    firebase_verify_id_token(make_token());
    firebase_verify_id_token(make_token());
    assert(called('securetoken@system') === 1);
};
$tests['認証なしは401'] = function () {
    setup();
    assert(call('GET', '/get_weather', ['lat' => '35', 'lon' => '139'])->status === 401);
    assert(call('GET', '/get_weather', ['lat' => '35', 'lon' => '139'], 'garbage')->status === 401);
};
$tests['天気：不正な座標はクォータを消費せず400'] = function () {
    setup();
    foreach ([[], ['lat' => 'nan', 'lon' => '1'], ['lat' => '91', 'lon' => '0'], ['lat' => '1e400', 'lon' => '0']] as $q) {
        assert(call('GET', '/get_weather', $q, make_token())->status === 400);
    }
    assert(called('openweathermap') === 0);
};
$tests['天気：上限200回で429'] = function () {
    setup(['openweathermap' => ['status' => 200, 'body' => '{"main":{"temp":10}}']]);
    $token = make_token();
    for ($i = 0; $i < 200; $i++) {
        assert(call('GET', '/get_weather', ['lat' => '35', 'lon' => '139'], $token)->status === 200);
    }
    assert(call('GET', '/get_weather', ['lat' => '35', 'lon' => '139'], $token)->status === 429);
};
$tests['経路：無料ユーザーは403でGoogle Mapsを呼ばない'] = function () {
    setup(['maps.googleapis' => ['status' => 200, 'body' => '{}']]);
    as_user('free');
    $r = call('GET', '/get_travel_time', ['origin' => 'A', 'destination' => 'B', 'mode' => 'transit'], make_token());
    assert($r->status === 403 && $r->body['duration_seconds'] === 1800 && $r->body['has_delay'] === false);
    assert(called('maps.googleapis') === 0);
};
$tests['経路：Firestore に isPremium=true があっても、サーバーの記録が無料なら403'] = function () {
    setup(['/users/user-1' => ['status' => 200, 'body' => json_encode(['fields' => ['isPremium' => ['booleanValue' => true]]])]]);
    as_user('free');
    assert(call('GET', '/get_travel_time', ['origin' => 'A', 'destination' => 'B'], make_token())->status === 403);
    assert(called('firestore') === 0);
};
$tests['経路：購入済みは渋滞込みの時間を返す'] = function () {
    setup([
        'maps.googleapis' => ['status' => 200, 'body' => json_encode(['status' => 'OK', 'rows' => [['elements' => [[
            'status' => 'OK', 'duration' => ['value' => 1200], 'duration_in_traffic' => ['value' => 1800],
        ]]]]])],
    ]);
    as_user('paid');
    $r = call('GET', '/get_travel_time', ['origin' => '東京駅', 'destination' => '新宿駅', 'mode' => 'driving'], make_token());
    assert($r->status === 200 && $r->body['duration_seconds'] === 1800 && $r->body['has_delay'] === true);
    assert($r->body['summary'] === '渋滞 (+10分)');
};
$tests['経路：体験中でも使え、Mapsが落ちていたら推定値と degraded を返す'] = function () {
    setup();
    as_user('trial');
    $r = call('GET', '/get_travel_time', ['origin' => 'A', 'destination' => 'B'], make_token());
    assert($r->status === 200 && $r->body['degraded'] === true && $r->body['duration_seconds'] === 1800);
};
$tests['経路：不正なモードは400'] = function () {
    setup();
    assert(call('GET', '/get_travel_time', ['origin' => 'A', 'destination' => 'B', 'mode' => 'rocket'], make_token())->status === 400);
};

function gemini_reply(array $tasks): array
{
    return ['status' => 200, 'body' => json_encode(['candidates' => [['content' => ['parts' => [['text' => json_encode($tasks, JSON_UNESCAPED_UNICODE)]]]]]])];
}

$validBody = json_encode([
    'user_master_tasks' => [['title' => '歯磨き'], ['title' => '朝食']],
    'calendar_events' => [['title' => '授業', 'start' => '09:00', 'end' => '10:30']],
    'feedback_history' => [['title' => '白湯', 'is_good' => true], ['title' => '瞑想', 'is_good' => false]],
    'weather_info' => ['main' => ['temp' => 8.5], 'weather' => [['description' => '小雨']]],
    'departure_time' => '08:10',
    'sleep_score' => 64,
], JSON_UNESCAPED_UNICODE);

$tests['タスク：無料は lite モデル、結果を整える'] = function () use ($validBody) {
    setup(['generativelanguage' => gemini_reply([
        ['title' => '水を飲む', 'time' => '06:30', 'duration' => '2 min'],
        ['title' => '起きる', 'time' => '06:00', 'duration' => '1 min'],
        ['title' => '夜の散歩', 'time' => '21:00', 'duration' => '5 min'],
        ['title' => '深夜の作業', 'time' => '03:30', 'duration' => '5 min'],
        ['title' => '朝食', 'time' => '07:00', 'duration' => '90 min'],
    ])]);
    as_user('free');
    $r = call('POST', '/suggest_tasks', [], make_token(), $validBody);
    assert($r->status === 200);
    assert(array_column($r->body, 'title') === ['水を飲む', '朝食']);
    assert($r->body[1]['duration'] === '30 min' && $r->body[0]['source'] === 'ai');
};
$tests['タスク：午後の予定に向けた準備（13時台）は残す'] = function () use ($validBody) {
    setup(['generativelanguage' => gemini_reply([['title' => '昼食', 'time' => '12:30', 'duration' => '15 min'], ['title' => '出発準備', 'time' => '13:40', 'duration' => '5 min']])]);
    as_user('free');
    $r = call('POST', '/suggest_tasks', [], make_token(), $validBody);
    assert(array_column($r->body, 'title') === ['昼食', '出発準備']);
    global $calls;
    $gemini = array_values(array_filter($calls, static fn ($c) => str_contains($c[1], 'generativelanguage')))[0];
    assert(str_contains($gemini[1], '/models/lite:'));
    assert(str_contains($gemini[2], '歯磨き') && !str_contains($gemini[2], '執事'));
};
$tests['タスク：購入済みは執事モードで好みを渡す'] = function () use ($validBody) {
    setup(['generativelanguage' => gemini_reply([])]);
    as_user('paid');
    call('POST', '/suggest_tasks', [], make_token(), $validBody);
    global $calls;
    $gemini = array_values(array_filter($calls, static fn ($c) => str_contains($c[1], 'generativelanguage')))[0];
    assert(str_contains($gemini[1], '/models/flash:'));
    $prompt = json_decode($gemini[2], true)['contents'][0]['parts'][0]['text'];
    assert(str_contains($prompt, '執事') && str_contains($prompt, '瞑想') && str_contains($prompt, '小雨'));
};
$tests['タスク：1つ目のモデルが失敗したら予備のモデルで作り直す'] = function () use ($validBody) {
    setup([
        '/models/flash:' => ['status' => 0, 'body' => ''],   // 時間切れ
        '/models/backup:' => gemini_reply([['title' => '水を飲む', 'time' => '06:30', 'duration' => '2 min']]),
    ]);
    as_user('paid');
    $r = call('POST', '/suggest_tasks', [], make_token(), $validBody);
    assert($r->status === 200 && $r->body[0]['title'] === '水を飲む');
    assert(called('/models/flash:') === 1 && called('/models/backup:') === 1);
};
$tests['タスク：予備も含めて全部失敗したら502（アプリはフォールバックへ）'] = function () use ($validBody) {
    setup(['generativelanguage' => ['status' => 500, 'body' => 'oops']]);
    assert(call('POST', '/suggest_tasks', [], make_token(), $validBody)->status === 502);
    assert(called('generativelanguage') === 2);
};
$tests['タスク：不正な入力は400でGeminiを呼ばない'] = function () {
    setup();
    $token = make_token();
    foreach (['not json', '[]', '{"sleep_score": 101}', '{"sleep_score": "80"}', '{"user_master_tasks": "x"}',
        '{"weather_info": {"main": {"temp": "hot"}}}', '{"calendar_events": [{"title": {"x": 1}}]}',
        json_encode(['user_master_tasks' => [['title' => str_repeat('a', 501)]]])] as $body) {
        assert(call('POST', '/suggest_tasks', [], $token, $body)->status === 400, $body);
    }
    assert(called('generativelanguage') === 0);
};
$tests['タスク：無料は1日5回まで'] = function () use ($validBody) {
    setup(['generativelanguage' => gemini_reply([['title' => '水', 'time' => '06:00', 'duration' => '1']])]);
    as_user('free');
    $token = make_token();
    for ($i = 0; $i < 5; $i++) {
        assert(call('POST', '/suggest_tasks', [], $token, $validBody)->status === 200);
    }
    assert(call('POST', '/suggest_tasks', [], $token, $validBody)->status === 429);
};
$tests['クォータは日付が変わるとリセット'] = function () {
    setup();
    for ($i = 0; $i < 5; $i++) {
        assert(quota_consume('u', 'suggest_free'));
    }
    assert(!quota_consume('u', 'suggest_free'));
    assert(quota_consume('other', 'suggest_free'));
    $GLOBALS['stellise_now'] = NOW + 86400;
    assert(quota_consume('u', 'suggest_free'));
};
$tests['アカウント削除：睡眠ログ→ユーザー→Authの順に消す'] = function () {
    setup([
        '/sleep_logs' => ['status' => 200, 'body' => json_encode(['documents' => [
            ['name' => 'projects/' . PROJECT . '/databases/(default)/documents/users/user-1/sleep_logs/2026-12-01'],
        ]])],
        ':commit' => ['status' => 200, 'body' => '{}'],
        'accounts:delete' => ['status' => 400, 'body' => json_encode(['error' => ['message' => 'USER_NOT_FOUND']])],
    ]);
    quota_consume('user-1', 'weather');
    $r = call('DELETE', '/delete_account', [], make_token());
    assert($r->status === 200 && $r->body['status'] === 'deleted');
    global $calls;
    $commit = array_values(array_filter($calls, static fn ($c) => str_contains($c[1], ':commit')))[0];
    $names = array_column(json_decode($commit[2], true)['writes'], 'delete');
    assert(count($names) === 3 && str_ends_with($names[0], 'sleep_logs/2026-12-01') && str_ends_with($names[1], '/users/user-1'));
    $left = $GLOBALS['stellise_quota_pdo']->query("SELECT COUNT(*) FROM usage WHERE uid = 'user-1'")->fetchColumn();
    assert((int) $left === 0);
};
$tests['アカウント削除：Firestoreが失敗したら500'] = function () {
    setup(['/sleep_logs' => ['status' => 503, 'body' => '{}']]);
    assert(call('DELETE', '/delete_account', [], make_token())->status === 500);
};

// ---------- 3朝無料 ----------
$tests['3朝無料：初めて来た人は体験中、3日後の正午（日本時間）に終わる'] = function () {
    setup();
    // NOW = 2027-01-15 08:00 UTC = 17:00 JST
    $r = call('POST', '/sync_entitlement', [], make_token(), '');
    assert($r->status === 200 && $r->body['premium'] === true && $r->body['source'] === 'trial');
    assert($r->body['trial_ends_at'] === gmdate('Y-m-d\TH:i:s\Z', trial_end_for(NOW)));
    assert(date_create($r->body['trial_ends_at'])->setTimezone(new DateTimeZone('Asia/Tokyo'))->format('m-d H:i') === '01-18 12:00');
    $GLOBALS['stellise_now'] = trial_end_for(NOW) - 1;
    assert(is_premium('user-1'));
    $GLOBALS['stellise_now'] = trial_end_for(NOW) + 1;
    assert(!is_premium('user-1'));
    $r = call('POST', '/sync_entitlement', [], make_token(['exp' => NOW + 99 * 86400]), '');
    assert($r->body['premium'] === false && $r->body['trial_active'] === false);
};
$tests['3朝無料：夜に入れても朝に入れても3朝以上ある'] = function () {
    $tokyo = new DateTimeZone('Asia/Tokyo');
    foreach (['2027-01-10 23:30', '2027-01-10 06:00'] as $local) {
        $start = (new DateTimeImmutable($local, $tokyo))->getTimestamp();
        $end = (new DateTimeImmutable('@' . trial_end_for($start)))->setTimezone($tokyo)->format('Y-m-d H:i');
        assert($end === '2027-01-13 12:00', $end);
    }
};
$tests['3朝無料：体験中のタスク生成は執事モード'] = function () use ($validBody) {
    setup(['generativelanguage' => gemini_reply([])]);
    call('POST', '/suggest_tasks', [], make_token(), $validBody);
    assert(called('/models/flash:') === 1);
};

// ---------- Apple の署名付きトランザクション ----------
$pki = (function () use ($dataDir) {
    $conf = $dataDir . '/openssl.cnf';
    file_put_contents($conf, "[ req ]\ndistinguished_name = dn\n[ dn ]\n"
        . "[ root_ext ]\nbasicConstraints = critical,CA:true\n"
        . "[ inter_ext ]\nbasicConstraints = critical,CA:true\n1.2.840.113635.100.6.2.1 = ASN1:NULL\n"
        . "[ leaf_ext ]\n1.2.840.113635.100.6.11.1 = ASN1:NULL\n"
        . "[ plain_ext ]\nbasicConstraints = CA:false\n");
    $ec = ['private_key_type' => OPENSSL_KEYTYPE_EC, 'curve_name' => 'prime256v1', 'config' => $conf, 'digest_alg' => 'sha256'];
    $make = function (string $cn, $issuerCert, $issuerKey, string $ext) use ($ec) {
        $key = openssl_pkey_new(['private_key_type' => OPENSSL_KEYTYPE_EC, 'curve_name' => 'prime256v1']);
        $csr = openssl_csr_new(['commonName' => $cn], $key, $ec);
        $cert = openssl_csr_sign($csr, $issuerCert, $issuerKey ?? $key, 30, $ec + ['x509_extensions' => $ext]);
        openssl_x509_export($cert, $pem);
        return ['key' => $key, 'pem' => $pem, 'cert' => $cert];
    };
    $root = $make('Test Root', null, null, 'root_ext');
    $inter = $make('Test WWDR', $root['cert'], $root['key'], 'inter_ext');
    $leaf = $make('Test StoreKit', $inter['cert'], $inter['key'], 'leaf_ext');
    $plainLeaf = $make('Not Apple', $inter['cert'], $inter['key'], 'plain_ext');
    $otherRoot = $make('Evil Root', null, null, 'root_ext');
    return compact('root', 'inter', 'leaf', 'plainLeaf', 'otherRoot');
})();

function pem_der(string $pem): string
{
    return base64_decode(preg_replace('/-----[^-]+-----|\s/', '', $pem));
}

/** ECDSA の DER 署名を JWS の r||s に直す（テスト用の署名側） */
function der_to_raw(string $der): string
{
    $offset = 2;
    $parts = [];
    for ($i = 0; $i < 2; $i++) {
        $len = ord($der[$offset + 1]);
        $parts[] = str_pad(ltrim(substr($der, $offset + 2, $len), "\x00"), 32, "\x00", STR_PAD_LEFT);
        $offset += 2 + $len;
    }
    return $parts[0] . $parts[1];
}

function make_jws(array $tx, array $chain = null, $signKey = null): string
{
    global $pki;
    $chain ??= [$pki['leaf']['pem'], $pki['inter']['pem'], $pki['root']['pem']];
    $header = base64url_encode(json_encode(['alg' => 'ES256', 'x5c' => array_map(fn ($p) => base64_encode(pem_der($p)), $chain)]));
    $payload = base64url_encode(json_encode($tx + [
        'bundleId' => 'com.yuutokiwai.Stellise.dev',
        'productId' => 'com.yuutokiwai.Stellise.pro.monthly.v1',
        'environment' => 'Production',
        'originalTransactionId' => '2000000111',
        'expiresDate' => (NOW + 30 * 86400) * 1000,
        // テスト用証明書は「現実の今日」から有効なので、署名日時も現実の時刻にする
        'signedDate' => time() * 1000,
    ]));
    openssl_sign("{$header}.{$payload}", $der, $signKey ?? $pki['leaf']['key'], OPENSSL_ALGO_SHA256);
    return "{$header}.{$payload}." . base64url_encode(der_to_raw($der));
}

function sync(array $jwsList, string $uid = 'user-1'): ApiResponse
{
    return call('POST', '/sync_entitlement', [], make_token(['sub' => $uid]), json_encode(['signed_transactions' => $jwsList]));
}

$tests['購入：Apple の署名が正しければ Pro（source=purchase）'] = function () use ($pki) {
    setup();
    $GLOBALS['stellise_apple_root'] = $pki['root']['pem'];
    as_user('free');
    $r = sync([make_jws([])]);
    assert($r->status === 200 && $r->body['premium'] === true && $r->body['source'] === 'purchase', json_encode($r->body));
    assert(is_premium('user-1'));
};
$tests['購入：偽物はすべて拒否（別ルート・署名改ざん・OIDなし・期限切れ・別アプリ・返金済み）'] = function () use ($pki) {
    setup();
    $GLOBALS['stellise_apple_root'] = $pki['root']['pem'];
    as_user('free');
    $cases = [
        '別のルート' => make_jws([], [$pki['leaf']['pem'], $pki['inter']['pem'], $pki['otherRoot']['pem']]),
        '中間証明書を自分で署名' => make_jws([], [$pki['leaf']['pem'], $pki['otherRoot']['pem'], $pki['root']['pem']]),
        'Apple のOIDがない末端' => make_jws([], [$pki['plainLeaf']['pem'], $pki['inter']['pem'], $pki['root']['pem']], $pki['plainLeaf']['key']),
        '別の鍵で署名' => make_jws([], null, $pki['otherRoot']['key']),
        '期限切れ' => make_jws(['expiresDate' => (NOW - 60) * 1000]),
        '別アプリ' => make_jws(['bundleId' => 'com.example.other']),
        '別商品' => make_jws(['productId' => 'com.yuutokiwai.Stellise.coins']),
        '返金済み' => make_jws(['revocationDate' => NOW * 1000]),
        '証明書の期間外に署名' => make_jws(['signedDate' => (time() + 3650 * 86400) * 1000]),
    ];
    [$h, $p, $sig] = explode('.', make_jws([]));
    $cases['ペイロード改ざん'] = $h . '.' . base64url_encode(json_encode(['expiresDate' => (NOW + 9e6) * 1000])) . '.' . $sig;
    foreach ($cases as $name => $jws) {
        $r = sync([$jws]);
        assert($r->status === 200 && $r->body['premium'] === false, $name);
    }
};
$tests['購入：本番では Apple 以外のルートを指紋で拒否する'] = function () use ($pki) {
    setup();
    unset($GLOBALS['stellise_apple_root']);
    assert(apple_verify_jws(make_jws([])) === null);
    assert(is_file(dirname(__DIR__, 2) . '/website/api/v1/lib/AppleRootCA-G3.pem'));
    $pem = file_get_contents(dirname(__DIR__, 2) . '/website/api/v1/lib/AppleRootCA-G3.pem');
    assert(hash('sha256', pem_der($pem)) === APPLE_ROOT_G3_SHA256);
};
$tests['購入：サンドボックスは設定で拒否できる'] = function () use ($pki) {
    setup();
    $GLOBALS['stellise_apple_root'] = $pki['root']['pem'];
    $GLOBALS['stellise_config_override']['allow_sandbox'] = false;
    as_user('free');
    assert(sync([make_jws(['environment' => 'Sandbox'])])->body['premium'] === false);
    assert(sync([make_jws([])])->body['premium'] === true);
};
$tests['購入：空のリストを送ると購入なし（解約・返金後）'] = function () use ($pki) {
    setup();
    $GLOBALS['stellise_apple_root'] = $pki['root']['pem'];
    as_user('free');
    assert(sync([make_jws([])])->body['premium'] === true);
    assert(sync([])->body['premium'] === false);
};
$tests['購入：1つの購入を使い回せるのは5UIDまで'] = function () use ($pki) {
    setup();
    $GLOBALS['stellise_apple_root'] = $pki['root']['pem'];
    $jws = make_jws([]);
    for ($i = 1; $i <= 6; $i++) {
        as_user('free', "u{$i}");
        $premium = sync([$jws], "u{$i}")->body['premium'];
        assert($premium === ($i <= 5), "u{$i}");
    }
};
$tests['購入：不正な形式は400'] = function () {
    setup();
    foreach (['not json', '{"signed_transactions": "x"}', json_encode(['signed_transactions' => array_fill(0, 11, 'a')])] as $body) {
        assert(call('POST', '/sync_entitlement', [], make_token(), $body)->status === 400, $body);
    }
};
$tests['アカウント削除で体験・購入の記録も消える'] = function () {
    setup([':commit' => ['status' => 200, 'body' => '{}'], '/sleep_logs' => ['status' => 200, 'body' => '{}'],
        'accounts:delete' => ['status' => 200, 'body' => '{}']]);
    as_user('paid');
    assert(call('DELETE', '/delete_account', [], make_token())->status === 200);
    $left = $GLOBALS['stellise_quota_pdo']->query("SELECT COUNT(*) FROM entitlements WHERE uid = 'user-1'")->fetchColumn();
    assert((int) $left === 0);
};

// ---------- 継続率の計測 ----------
function send_events(array $events, string $uid = 'user-1'): ApiResponse
{
    return call('POST', '/event', [], make_token(['sub' => $uid, 'exp' => $GLOBALS['stellise_now'] + 3600]), json_encode(['events' => $events]));
}
$tests['イベント：知っている種類だけ数え、同じ日の同じ種類はまとめる'] = function () {
    setup();
    $r = send_events([['name' => 'app_open'], ['name' => 'app_open'], ['name' => 'hack'], ['name' => 'night_started']]);
    assert($r->status === 200 && $r->body['accepted'] === 3);
    $rows = $GLOBALS['stellise_quota_pdo']->query("SELECT name, count FROM events ORDER BY name")->fetchAll(PDO::FETCH_KEY_PAIR);
    assert($rows === ['app_open' => 2, 'night_started' => 1]);
};
$tests['イベント：7日チャレンジの印と完走も数える'] = function () {
    setup();
    $r = send_events([['name' => 'challenge_marked'], ['name' => 'challenge_completed']]);
    assert($r->status === 200 && $r->body['accepted'] === 2, json_encode($r->body));
};
$tests['イベント：不正な形式は400、多すぎる件数も400'] = function () {
    setup();
    $token = make_token();
    assert(call('POST', '/event', [], $token, 'x')->status === 400);
    assert(call('POST', '/event', [], $token, json_encode(['events' => array_fill(0, 51, ['name' => 'app_open'])]))->status === 400);
    assert(call('POST', '/event', [], null, json_encode(['events' => []]))->status === 401);
};
$tests['継続率：1日後・3日後に戻った人の割合、まだ来ていない日は null'] = function () {
    setup();
    $day0 = NOW;
    foreach (['a', 'b', 'c', 'd'] as $u) {
        $GLOBALS['stellise_now'] = $day0;
        send_events([['name' => 'app_open']], $u);
    }
    $GLOBALS['stellise_now'] = $day0 + 86400;     // 1日後: a, b, c が戻る
    foreach (['a', 'b', 'c'] as $u) send_events([['name' => 'morning_viewed']], $u);
    $GLOBALS['stellise_now'] = $day0 + 3 * 86400; // 3日後: a だけ
    send_events([['name' => 'departed']], 'a');
    $r = call('GET', '/stats', [], null, '', );
    assert($r->status === 404); // 合言葉なしは存在しないふり
    $r = handle_api(new ApiRequest('GET', '/stats', [], ['X-Admin-Token' => 'secret-admin']));
    assert($r->status === 200, json_encode($r->body));
    $c = $r->body['cohorts'][0];
    assert($c['new_users'] === 4 && $c['d1_rate'] === 0.75 && $c['d3_rate'] === 0.25 && $c['d7_rate'] === null, json_encode($c));
    assert($r->body['users_reaching_each_step']['departed'] === 1);
    assert($r->body['summary']['active_trials'] === 0); // 3日後の夕方なので3朝無料はもう終わっている
};
$tests['継続率：間違った合言葉は404'] = function () {
    setup();
    assert(handle_api(new ApiRequest('GET', '/stats', [], ['X-Admin-Token' => 'wrong']))->status === 404);
};

ini_set('zend.assertions', '1');
ini_set('assert.exception', '1');
$failed = 0;
foreach ($tests as $name => $test) {
    try {
        $test();
        echo "✓ {$name}\n";
    } catch (Throwable $e) {
        $failed++;
        echo "✗ {$name}\n    " . get_class($e) . ': ' . $e->getMessage() . ' (' . basename($e->getFile()) . ':' . $e->getLine() . ")\n";
    }
}
exec('rm -rf ' . escapeshellarg($dataDir));
echo "\n" . (count($tests) - $failed) . '/' . count($tests) . " passed\n";
exit($failed === 0 ? 0 : 1);
