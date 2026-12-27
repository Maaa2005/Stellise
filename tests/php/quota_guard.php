<?php
declare(strict_types=1);

// php tests/php/quota_guard.php — 認証と外部通信は偽物、DBはメモリ上だけ。
if (PHP_SAPI !== 'cli') {
    exit(1);
}
$lib = dirname(__DIR__, 2) . '/website/api/v1/lib';
require $lib . '/core.php';
require $lib . '/quota.php';
require $lib . '/premium.php';
require $lib . '/handlers.php';

const TEST_IP = '192.0.2.7';

function firebase_uid_from_request(ApiRequest $request): ?string
{
    return $request->header('X-Test-Uid');
}

function check(bool $ok, string $message): void
{
    if (!$ok) {
        throw new RuntimeException($message);
    }
}

function sync_user(string $uid, string $ip = TEST_IP): ApiResponse
{
    return handle_api(new ApiRequest('POST', '/sync_entitlement', [], ['X-Test-Uid' => $uid], '{}', $ip));
}

function trial_count(PDO $db): int
{
    $q = $db->prepare("SELECT count FROM usage WHERE uid = ? AND day = ? AND kind = 'ip_new_trial'");
    $q->execute([stellise_client_key(TEST_IP), stellise_today_tokyo()]);
    return (int) $q->fetchColumn();
}

$tests['共有できない鍵では課金先へ進まず、復旧後は同じ鍵を使う'] = static function (PDO $db, string $dir): void {
    $calls = 0;
    $GLOBALS['stellise_http'] = static function () use (&$calls): array {
        $calls++;
        return ['status' => 200, 'headers' => [],
            'body' => '{"status":"OK","rows":[{"elements":[{"status":"OK","duration":{"value":900}}]}]}'];
    };
    $db->exec("INSERT INTO entitlements VALUES ('paid', 1, 2, 2000000000, 'fixture', 1)");
    $request = new ApiRequest('GET', '/get_travel_time', ['origin' => 'A', 'destination' => 'B'],
        ['X-Test-Uid' => 'paid'], '', TEST_IP);
    $file = $dir . '/secret-ip-hash-key';
    // ファイルをディレクトリ代わりに指定。管理者権限でも書き込みが失敗する。
    check(file_put_contents($file, 'short') === 5, 'fixture');
    foreach ([$file, $dir] as $dataDir) {
        $GLOBALS['stellise_config_override']['data_dir'] = $dataDir;
        $r = handle_api($request);
        check($r->status === 429 && $calls === 0, '鍵の作成失敗・破損時も送信された');
    }
    check((int) $db->query('SELECT COUNT(*) FROM usage')->fetchColumn() === 0, '一時鍵で記録された');
    unlink($file);
    $r = handle_api($request);
    check($r->status === 200 && $r->body['duration_seconds'] === 900 && $calls === 1, '正常な経路を拒否');
    $key = current_client_key();
    check(is_file($file) && is_string($key) && $key !== '' && stellise_client_key(TEST_IP) === $key, '鍵が不安定');
    $GLOBALS['stellise_now']++;
    check(stellise_client_key(TEST_IP) !== $key, '日をまたいで同じ識別子');
};

$tests['20人目まで開始、21人目は保留。翌日から3朝、重複・期限後は再付与なし'] = static function (PDO $db): void {
    for ($i = 1; $i <= 20; $i++) {
        $r = sync_user("user-$i");
        check($r->status === 200 && $r->body['trial_active'] === true, "体験開始 #$i");
    }
    check(sync_user('user-1')->body['trial_active'] === true, '開始済みの人が上限で止まった');
    for ($i = 0; $i < 2; $i++) {
        $r = sync_user('waiting');
        check($r->status === 200 && $r->body['trial_active'] === false && $r->body['trial_ends_at'] === null,
            '開始できない体験を終了扱いにした');
    }
    check(trial_count($db) === 20, '重複で数が増えた');
    check(sync_user('other', '198.51.100.9')->body['trial_active'] === true, '別の送信元にも影響');
    sync_user('buyer');
    $db->exec("UPDATE entitlements SET purchase_expires = 2000000000, product_id = 'fixture' WHERE uid = 'buyer'");
    check(sync_user('buyer')->body['source'] === 'purchase', '体験の待機中に購入を無視');

    $GLOBALS['stellise_now']++; // 日本時間の 0:00:00 ちょうど
    $end = '2027-01-05T03:00:00Z';
    for ($i = 0; $i < 2; $i++) {
        $r = sync_user('waiting');
        check($r->body['source'] === 'trial' && $r->body['trial_ends_at'] === $end, '再試行から3朝にならない');
    }
    check(trial_count($db) === 1, '同じUIDを複数回計上');
    check(sync_user('buyer')->body['source'] === 'purchase', '開始時に購入を上書き');
    $GLOBALS['stellise_now'] = strtotime($end) - 1;
    check(sync_user('waiting')->body['trial_active'] === true, '期限の直前に終了');
    $GLOBALS['stellise_now']++;
    $r = sync_user('waiting');
    check($r->body['trial_active'] === false && $r->body['trial_ends_at'] === $end && trial_count($db) === 0,
        '期限ちょうどに再付与');
};

foreach (['usage' => "WHEN NEW.kind = 'ip_new_trial'", 'entitlements' => ''] as $table => $when) {
    $tests["$table の書き込み障害で体験も枠も失わない"] = static function (PDO $db) use ($table, $when): void {
        $db->exec("CREATE TEMP TRIGGER fail_write BEFORE INSERT ON $table $when BEGIN SELECT RAISE(ABORT, 'fixture'); END");
        $r = sync_user('retry');
        check($r->status === 503, 'DB障害を上限または正常と誤認');
        check(trial_count($db) === 0 && (int) $db->query('SELECT COUNT(*) FROM entitlements')->fetchColumn() === 0,
            '失敗した体験が記録された');
        $db->exec('DROP TRIGGER fail_write');
        $r = sync_user('retry');
        check($r->status === 200 && $r->body['source'] === 'trial' && trial_count($db) === 1, '復旧後に開始できない');
    };
}

$failed = 0;
foreach ($tests as $title => $test) {
    $dir = sys_get_temp_dir() . '/stellise-quota-test-' . bin2hex(random_bytes(16));
    check(mkdir($dir, 0700), '試験用領域を作成できない');
    try {
        $GLOBALS['stellise_now'] = strtotime('2027-01-01T23:59:59+09:00');
        $GLOBALS['stellise_config_override'] = ['data_dir' => $dir, 'google_maps_api_key' => 'fixture'];
        $GLOBALS['stellise_http'] = static fn () => throw new RuntimeException('想定外の送信');
        $db = $GLOBALS['stellise_quota_pdo'] = new PDO('sqlite::memory:');
        quota_migrate($db);
        $test($db, $dir);
        echo "OK: $title\n";
    } catch (Throwable $e) {
        $failed++;
        echo "FAIL: $title (" . get_class($e) . ':' . $e->getLine() . ")\n";
    } finally {
        $file = $dir . '/secret-ip-hash-key';
        if (is_file($file)) {
            unlink($file);
        }
        rmdir($dir);
    }
}
exit($failed === 0 ? 0 : 1);
