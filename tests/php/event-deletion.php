<?php
declare(strict_types=1);

// php tests/php/event-deletion.php（PHP 8.1+、pdo_sqlite）。実DB・署名・通信は使わない。
$lib = dirname(__DIR__, 2) . '/website/api/v1/lib';
require $lib . '/core.php';
require $lib . '/quota.php';
require $lib . '/premium.php';
require $lib . '/events.php';
require $lib . '/handlers.php';

// 実際の4表の削除を通し、Firestore と Auth の境界だけを置き換える。
$GLOBALS['stellise_quota_pdo'] = null;
$firestoreOK = $authOK = true;
$remoteCalls = [];
function firestore_delete_user_data(string $uid): bool
{
    if ($uid !== 'first' || quota_db()->inTransaction()) {
        throw new RuntimeException('unexpected Firestore call');
    }
    $GLOBALS['remoteCalls'][] = 'firestore';
    return $GLOBALS['firestoreOK'];
}
function firebase_delete_auth_user(string $uid): bool
{
    if ($uid !== 'first' || quota_db()->inTransaction() || !rows_are(['last'])) {
        throw new RuntimeException('Auth must follow the commit of all four tables');
    }
    $GLOBALS['remoteCalls'][] = 'auth';
    return $GLOBALS['authOK'];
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
check_case($response->status === 503 && $remoteCalls === [], 'DB接続不能なら成功を返さず認証も残す');
check_case(!events_forget('first'), '履歴の削除単体もDB接続不能を報告する');

$db = $GLOBALS['stellise_quota_pdo'] = new PDO('sqlite::memory:');
$db->setAttribute(PDO::ATTR_ERRMODE, PDO::ERRMODE_EXCEPTION);
$db->exec('PRAGMA foreign_keys = ON');
quota_migrate($db);
foreach (['first', 'last'] as $uid) {
    $db->prepare("INSERT INTO usage VALUES (?, '2026-01-01', 'events', 1)")->execute([$uid]);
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

$firestoreOK = false;
check_case(delete_fixture()->status === 500 && rows_are(['first', 'last']) && $remoteCalls === ['firestore'],
    'Firestoreの削除に失敗したらDBと認証を変えない');
$firestoreOK = true;
foreach (['usage', 'entitlements', 'purchase_claims', 'events', 'commit'] as $step) {
    if ($step === 'commit') {
        // 各 DELETE は成功し、確定したときにだけ失敗する。
        $db->exec('CREATE TABLE blocker (uid TEXT REFERENCES entitlements(uid) DEFERRABLE INITIALLY DEFERRED)');
        $db->exec("INSERT INTO blocker VALUES ('first')");
    } else {
        $db->exec("CREATE TRIGGER block_delete BEFORE DELETE ON {$step} BEGIN SELECT RAISE(ABORT, 'fixture'); END");
    }
    foreach ([PDO::ERRMODE_EXCEPTION, PDO::ERRMODE_SILENT] as $mode) {
        $remoteCalls = [];
        $db->setAttribute(PDO::ATTR_ERRMODE, $mode);
        $response = delete_fixture();
        check_case($response->status === 503 && !$db->inTransaction() && rows_are(['first', 'last'])
            && $remoteCalls === ['firestore'], "{$step}失敗で全表を戻し認証を残す（PDO mode {$mode}）");
    }
    $db->setAttribute(PDO::ATTR_ERRMODE, PDO::ERRMODE_EXCEPTION);
    $db->exec($step === 'commit' ? 'DROP TABLE blocker' : 'DROP TRIGGER block_delete');
}
$authOK = false;
$remoteCalls = [];
check_case(delete_fixture()->status === 500 && rows_are(['last']) && $remoteCalls === ['firestore', 'auth'],
    '確定後の認証削除失敗を成功扱いしない');
$authOK = true;
foreach (['再試行', '同じ削除の繰り返し'] as $label) {
    $remoteCalls = [];
    $response = delete_fixture();
    check_case($response->status === 200 && $response->body === ['status' => 'deleted'] && rows_are(['last'])
        && $remoteCalls === ['firestore', 'auth'],
        "{$label}は成功し、別の利用者の記録は残す");
}
