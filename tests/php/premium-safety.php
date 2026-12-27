<?php
declare(strict_types=1);

// php tests/php/premium-safety.php（PHP 8.1+・PDO SQLite・OpenSSL）。通信・署名・実データは使わない。
$lib = dirname(__DIR__, 2) . '/website/api/v1/lib';
require $lib . '/core.php';
require $lib . '/firebase.php';
require $lib . '/quota.php';
require $lib . '/events.php';
require $lib . '/handlers.php';

function check(bool $ok, string $label): void
{
    if (!$ok) {
        throw new RuntimeException($label);
    }
}

function rows(PDO $pdo, string $uid): array
{
    $rows = [];
    foreach (['usage', 'entitlements', 'purchase_claims', 'events'] as $table) {
        $query = $pdo->prepare("SELECT * FROM {$table} WHERE uid = ?");
        $query->execute([$uid]);
        $rows[$table] = $query->fetchAll(PDO::FETCH_ASSOC);
    }
    return $rows;
}

// __DIR__ から読む既定の証明書を壊す試験なので、実物には手を触れない。
$dir = sys_get_temp_dir() . '/stellise-premium-' . bin2hex(random_bytes(12));
check(mkdir($dir, 0700), 'fixture directory');
$cert = $dir . '/AppleRootCA-G3.pem';
try {
    check(copy($lib . '/premium.php', $dir . '/premium.php'), 'fixture source');
    require $dir . '/premium.php';
    $now = 1_800_000_000;
    $GLOBALS['stellise_now'] = $now;
    $GLOBALS['stellise_config_override'] = [
        'data_dir' => $dir, 'service_account_path' => '', 'firebase_project_id' => 'fixture',
        'gemini_api_key' => '', 'openweather_api_key' => '', 'google_maps_api_key' => '',
        'allow_sandbox' => false, 'bundle_id' => 'test.invalid',
    ];
    $pdo = new PDO('sqlite::memory:');
    $GLOBALS['stellise_quota_pdo'] = $pdo;
    quota_migrate($pdo);
    foreach (['A', 'B'] as $uid) {
        $pdo->prepare('INSERT INTO usage VALUES (?, ?, ?, ?)')->execute([$uid, '2027-01-15', 'weather', 3]);
        $pdo->prepare('INSERT INTO entitlements VALUES (?, ?, ?, ?, ?, ?)')
            ->execute([$uid, $now - 1000, $now - 1, $now + 100, PRO_PRODUCT_IDS[0], $now - 10]);
        $pdo->prepare('INSERT INTO purchase_claims VALUES (?, ?)')->execute(['test-purchase', $uid]);
        $pdo->prepare('INSERT INTO events VALUES (?, ?, ?, ?)')->execute([$uid, 'app_open', '2027-01-15', 1]);
    }
    $a = rows($pdo, 'A');
    $b = rows($pdo, 'B');
    $sync = static fn (string $body): ApiResponse => api_sync_entitlement(new ApiRequest('POST', '/sync_entitlement', [], [], $body), 'B');
    $health = static fn (): bool => api_health(new ApiRequest('GET', '/'))->body['checks']['apple_root'];
    foreach (['missing', 'malformed'] as $state) {
        if ($state === 'malformed') {
            file_put_contents($cert, 'not a certificate');
        }
        check(!$health(), "{$state} root: health");
        check($sync('{"signed_transactions":["unreadable"]}')->status === 503, "{$state} root: sync");
        check($sync('{"signed_transactions":[]}')->status === 503, "{$state} root: no destructive sync");
        check(rows($pdo, 'B') === $b, "{$state} root: previous purchase intact");
        check($sync('{}')->body['source'] === 'purchase', "{$state} root: status still readable");
    }
    check($sync('{"signed_transactions":{}}')->status === 400, 'object is not a cancellation');
    check(rows($pdo, 'B') === $b, 'no mutation on bad payload');
    foreach ([99 => true, 100 => false, 101 => false] as $offset => $expected) {
        $GLOBALS['stellise_now'] = $now + $offset;
        check($sync('{}')->body['premium'] === $expected, "purchase boundary +{$offset}");
    }
    $GLOBALS['stellise_now'] = $now;

    // Google の呼び出しは偽の応答だけ。既存のキャッシュ経路に仮値を入れ署名も行わない。
    stellise_cache_set('google-access-token', 'fixture', 600);
    $calls = [];
    $responses = [
        '/sleep_logs?' => [200, '{}'], ':commit' => [200, '{}'], 'accounts:delete' => [200, '{}'],
    ];
    $empty = ['usage' => [], 'entitlements' => [], 'purchase_claims' => [], 'events' => []];
    $GLOBALS['stellise_http'] = static function (string $method, string $url) use (&$calls, &$responses, $pdo, $empty): array {
        check(!$pdo->inTransaction(), 'no DB lock while calling Firebase');
        foreach ($responses as $path => [$status, $body]) {
            if (str_contains($url, $path)) {
                $calls[] = $path;
                if ($path === 'accounts:delete') {
                    check(rows($pdo, 'A') === $empty, 'Auth must be deleted last');
                }
                return ['status' => $status, 'body' => $body, 'headers' => []];
            }
        }
        throw new RuntimeException('unexpected HTTP request');
    };
    $delete = static fn (): ApiResponse => api_delete_account(new ApiRequest('DELETE', '/delete_account'), 'A');
    $GLOBALS['stellise_quota_pdo'] = null;
    check($delete()->status === 503 && !$calls, 'no DB: do not start remote deletion');
    $GLOBALS['stellise_quota_pdo'] = $pdo;
    $responses['/sleep_logs?'] = [200, 'invalid JSON'];
    check($delete()->status === 500 && rows($pdo, 'A') === $a, 'unreadable logs: no deletion');
    $responses['/sleep_logs?'] = [200, '{}'];
    $responses[':commit'] = [503, '{}'];
    check($delete()->status === 500 && rows($pdo, 'A') === $a, 'Firestore failure');
    $responses[':commit'] = [200, '{}'];
    $pdo->exec("CREATE TRIGGER fail_last BEFORE DELETE ON purchase_claims BEGIN SELECT RAISE(ABORT, 'fixture'); END");
    check($delete()->status === 503 && rows($pdo, 'A') === $a, 'purchase DELETE fails: roll back all four tables');
    check(!in_array('accounts:delete', $calls, true), 'can still authenticate for retry');
    $pdo->exec('DROP TRIGGER fail_last');
    $responses['accounts:delete'] = [500, '{"error":{"message":"NOT_USER_NOT_FOUND"}}'];
    check($delete()->status === 500, 'Auth error is not success');
    $responses['accounts:delete'] = [200, '{}'];
    check($delete()->status === 200 && rows($pdo, 'A') === $empty, 'retry succeeds');
    $responses['accounts:delete'] = [400, '{"error":{"message":"USER_NOT_FOUND"}}'];
    check($delete()->status === 200 && rows($pdo, 'B') === $b, 'duplicate deletion leaves other user intact');

    // 正常系は同梱する実物を使う。公開ルートがなければこの試験も失敗する。
    check(is_file($lib . '/AppleRootCA-G3.pem') && copy($lib . '/AppleRootCA-G3.pem', $cert), 'missing bundled root');
    check($health(), 'bundled root must match the pin');
    check($sync('{"signed_transactions":["unreadable"]}')->body['source'] === 'purchase', 'unverifiable is not empty');
    check(rows($pdo, 'B') === $b, 'invalid receipt preserves purchase');
    check($sync('{"signed_transactions":[]}')->body['premium'] === false, 'explicit cancellation');
    echo "premium safety checks passed\n";
} finally {
    foreach ([$dir . '/premium.php', $dir . '/cache-google-access-token.json', $cert] as $file) {
        if (is_file($file)) {
            unlink($file);
        }
    }
    rmdir($dir);
}
