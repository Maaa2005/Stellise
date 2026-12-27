<?php
declare(strict_types=1);

// php tests/php/event-deletion.php（PHP 8.1+、pdo_sqlite）。実DB・署名・通信は使わない。
$lib = dirname(__DIR__, 2) . '/website/api/v1/lib';
require $lib . '/core.php';
require $lib . '/premium.php';
require $lib . '/events.php';
require $lib . '/handlers.php';

// quota.php と firebase.php は読み込まない。接続不能と外部サービスの失敗を独立に再現する。
$db = null;
$remoteOK = true;
$remoteCalls = 0;
function quota_db(): ?PDO
{
    return $GLOBALS['db'];
}
function quota_forget(string $uid): void
{
    quota_db()?->prepare('DELETE FROM usage WHERE uid = ?')->execute([$uid]);
}
function firebase_delete_user(string $uid): bool
{
    $GLOBALS['remoteCalls']++;
    return $GLOBALS['remoteOK'];
}
function delete_fixture(): ApiResponse
{
    return api_delete_account(new ApiRequest('DELETE', '/delete_account'), 'first');
}
function check_case(bool $ok, string $label): void
{
    if (!$ok) {
        throw new RuntimeException($label);
    }
    echo "ok   {$label}\n";
}

$response = delete_fixture();
check_case($response->status === 503 && $remoteCalls === 0, 'DB接続不能なら成功を返さず認証も残す');
check_case(!events_forget('first'), '履歴の削除単体もDB接続不能を報告する');

$db = new PDO('sqlite::memory:');
$db->setAttribute(PDO::ATTR_ERRMODE, PDO::ERRMODE_EXCEPTION);
$db->exec('CREATE TABLE usage (uid TEXT PRIMARY KEY)');
premium_migrate($db);
events_migrate($db);
foreach (['first', 'last'] as $uid) {
    $db->prepare('INSERT INTO usage VALUES (?)')->execute([$uid]);
    $db->prepare('INSERT INTO entitlements (uid, first_seen, trial_ends, updated) VALUES (?, 1, 1, 1)')->execute([$uid]);
    $db->prepare("INSERT INTO purchase_claims VALUES ('fixture', ?)")->execute([$uid]);
    $db->prepare("INSERT INTO events (uid, name, day) VALUES (?, 'app_open', '2026-01-01')")->execute([$uid]);
}
function rows_are(array $expected): bool
{
    foreach (['usage', 'entitlements', 'purchase_claims', 'events'] as $table) {
        if (quota_db()->query("SELECT uid FROM {$table} ORDER BY uid")->fetchAll(PDO::FETCH_COLUMN) !== $expected) {
            return false;
        }
    }
    return true;
}

$remoteOK = false;
check_case(delete_fixture()->status === 500 && rows_are(['first', 'last']), '外部の削除に失敗したらDBを変えない');
$remoteOK = true;
$db->exec("CREATE TRIGGER block_events BEFORE DELETE ON events BEGIN SELECT RAISE(ABORT, 'fixture'); END");
foreach ([PDO::ERRMODE_EXCEPTION, PDO::ERRMODE_SILENT] as $mode) {
    $db->setAttribute(PDO::ATTR_ERRMODE, $mode);
    $response = delete_fixture();
    check_case($response->status === 503 && !$db->inTransaction() && rows_are(['first', 'last']),
        "履歴の削除失敗で成功を返さず、ほかの表も戻す（PDO mode {$mode}）");
}
$db->setAttribute(PDO::ATTR_ERRMODE, PDO::ERRMODE_EXCEPTION);
$db->exec('DROP TRIGGER block_events');
foreach (['再試行', '同じ削除の繰り返し'] as $label) {
    $response = delete_fixture();
    check_case($response->status === 200 && $response->body === ['status' => 'deleted'] && rows_are(['last']),
        "{$label}は成功し、別の利用者の記録は残す");
}
