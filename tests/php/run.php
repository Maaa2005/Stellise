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
    $GLOBALS['stellise_config_override'] = [
        'gemini_api_key' => 'g', 'gemini_model_free' => 'lite', 'gemini_model_premium' => 'flash',
        'openweather_api_key' => 'w', 'google_maps_api_key' => 'm',
        'firebase_project_id' => PROJECT, 'service_account_path' => $dataDir . '/sa.json',
        'data_dir' => $dir,
    ];
    $GLOBALS['stellise_quota_pdo'] = new PDO('sqlite::memory:');
    $GLOBALS['stellise_quota_pdo']->setAttribute(PDO::ATTR_ERRMODE, PDO::ERRMODE_EXCEPTION);
    quota_migrate($GLOBALS['stellise_quota_pdo']);
    $calls = [];
    $fake += [
        'securetoken@system' => ['status' => 200, 'body' => json_encode(['kid1' => $certPem]), 'headers' => ['cache-control' => 'max-age=600']],
        'oauth2.googleapis.com/token' => ['status' => 200, 'body' => json_encode(['access_token' => 'at', 'expires_in' => 3600])],
        '/users/user-1' => ['status' => 404, 'body' => '{}'],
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

function premium_doc(int $checkedAgo = 3600): array
{
    $at = gmdate('Y-m-d\TH:i:s\Z', NOW - $checkedAgo);
    return ['status' => 200, 'body' => json_encode(['fields' => [
        'isPremium' => ['booleanValue' => true],
        'premiumCheckedAt' => ['timestampValue' => $at],
    ]])];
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
    $r = call('GET', '/get_travel_time', ['origin' => 'A', 'destination' => 'B', 'mode' => 'transit'], make_token());
    assert($r->status === 403 && $r->body['duration_seconds'] === 1800 && $r->body['has_delay'] === false);
    assert(called('maps.googleapis') === 0);
};
$tests['経路：確認から2日超えたProは無料扱い'] = function () {
    setup(['/users/user-1' => premium_doc(3 * 86400)]);
    $r = call('GET', '/get_travel_time', ['origin' => 'A', 'destination' => 'B'], make_token());
    assert($r->status === 403);
};
$tests['経路：Proは渋滞込みの時間を返す'] = function () {
    setup([
        '/users/user-1' => premium_doc(),
        'maps.googleapis' => ['status' => 200, 'body' => json_encode(['status' => 'OK', 'rows' => [['elements' => [[
            'status' => 'OK', 'duration' => ['value' => 1200], 'duration_in_traffic' => ['value' => 1800],
        ]]]]])],
    ]);
    $r = call('GET', '/get_travel_time', ['origin' => '東京駅', 'destination' => '新宿駅', 'mode' => 'driving'], make_token());
    assert($r->status === 200 && $r->body['duration_seconds'] === 1800 && $r->body['has_delay'] === true);
    assert($r->body['summary'] === '渋滞 (+10分)');
};
$tests['経路：Mapsが落ちていたら推定値と degraded を返す'] = function () {
    setup(['/users/user-1' => premium_doc()]);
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
        ['title' => '朝食', 'time' => '07:00', 'duration' => '90 min'],
    ])]);
    $r = call('POST', '/suggest_tasks', [], make_token(), $validBody);
    assert($r->status === 200);
    assert(array_column($r->body, 'title') === ['水を飲む', '朝食']);
    assert($r->body[1]['duration'] === '30 min' && $r->body[0]['source'] === 'ai');
    global $calls;
    $gemini = array_values(array_filter($calls, static fn ($c) => str_contains($c[1], 'generativelanguage')))[0];
    assert(str_contains($gemini[1], '/models/lite:'));
    assert(str_contains($gemini[2], '歯磨き') && !str_contains($gemini[2], '執事'));
};
$tests['タスク：Proは執事モードで好みを渡す'] = function () use ($validBody) {
    setup(['/users/user-1' => premium_doc(), 'generativelanguage' => gemini_reply([])]);
    call('POST', '/suggest_tasks', [], make_token(), $validBody);
    global $calls;
    $gemini = array_values(array_filter($calls, static fn ($c) => str_contains($c[1], 'generativelanguage')))[0];
    assert(str_contains($gemini[1], '/models/flash:'));
    $prompt = json_decode($gemini[2], true)['contents'][0]['parts'][0]['text'];
    assert(str_contains($prompt, '執事') && str_contains($prompt, '瞑想') && str_contains($prompt, '小雨'));
};
$tests['タスク：Geminiが落ちたら502（アプリはフォールバックへ）'] = function () use ($validBody) {
    setup(['generativelanguage' => ['status' => 500, 'body' => 'oops']]);
    assert(call('POST', '/suggest_tasks', [], make_token(), $validBody)->status === 502);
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
