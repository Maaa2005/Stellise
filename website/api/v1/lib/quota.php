<?php
declare(strict_types=1);

/**
 * UIDごと・日ごとの利用回数（コストの保険）。
 *
 * 旧サーバーは Firestore のトランザクションで数えていたが、1リクエストごとに
 * Firestore の読み書きが2回増え、遅く・課金も増える。カウンタはこのサーバーの中で
 * 完結すればよい情報なので、PHP 標準の SQLite に置く（docs/decisions/0003）。
 */

const DAILY_LIMITS = [
    'suggest_free' => 5,      // 無料：タスク生成（アプリは通常1〜2回/日）
    'suggest_premium' => 30,  // 有料：再生成を多用しても十分
    'travel_premium' => 120,  // 有料：朝の交通監視（15分間隔×数時間でも余裕）
    'weather' => 200,         // 天気：フォアグラウンド復帰ごとに1回
];

/**
 * 送信元（IP）ごと・日ごとの上限（docs/decisions A-9）。
 *
 * 匿名UIDはいくらでも作り直せるので、UIDごとの上限だけでは使い捨てで抜けられる。
 * 一方で、携帯回線や学校のWi-Fiでは大勢が同じIPを共有するので、1人分の何十倍もの余裕を持たせる。
 * 普通の使い方では当たらず、スクリプトで大量に叩いたときだけ止まる値にしてある。
 */
const IP_DAILY_LIMITS = [
    'ip_suggest_tasks' => 300,      // AIは一番高いので一番きつく
    'ip_get_travel_time' => 2000,
    'ip_get_weather' => 3000,
    'ip_sync_entitlement' => 3000,
    'ip_delete_account' => 30,
    'ip_new_trial' => 20,           // 3朝無料を新しく始められる人数
];
const IP_DEFAULT_LIMIT = 3000;

/** 今のリクエストの送信元の鍵（stellise_client_key）。handle_api が入れる */
function current_client_key(string|false|null $set = null): string|false
{
    static $key = '';
    if ($set !== null) {
        $key = $set;
    }
    return $key;
}

/** 体験開始時は既にロックした接続を使い、回数と体験の記録を一緒に確定する。 */
function ip_quota_consume(string $kind, ?PDO $locked = null): bool
{
    $key = current_client_key();
    if ($key === false) {
        return false;
    }
    if ($key === '') {
        return true;
    }
    $limit = IP_DAILY_LIMITS[$kind] ?? IP_DEFAULT_LIMIT;
    return $locked === null
        ? quota_consume($key, $kind, $limit)
        : quota_consume_locked($locked, $key, $kind, $limit);
}

function quota_db(): ?PDO
{
    static $pdo = null;
    if (array_key_exists('stellise_quota_pdo', $GLOBALS)) {
        return $GLOBALS['stellise_quota_pdo'];
    }
    if ($pdo instanceof PDO) {
        return $pdo;
    }
    try {
        $pdo = new PDO('sqlite:' . stellise_data_dir() . DIRECTORY_SEPARATOR . 'usage.sqlite');
        $pdo->setAttribute(PDO::ATTR_ERRMODE, PDO::ERRMODE_EXCEPTION);
        $pdo->exec('PRAGMA busy_timeout = 3000');
        quota_migrate($pdo);
        return $pdo;
    } catch (Throwable $e) {
        $pdo = null; // 初期化途中の接続を次の呼び出しで再利用しない
        error_log('Stellise quota DB: ' . get_class($e));
        return null;
    }
}

function quota_migrate(PDO $pdo): void
{
    $pdo->exec('CREATE TABLE IF NOT EXISTS usage (
        uid TEXT NOT NULL,
        day TEXT NOT NULL,
        kind TEXT NOT NULL,
        count INTEGER NOT NULL,
        PRIMARY KEY (uid, day, kind)
    )');
    premium_migrate($pdo);
}

/** 上限内なら1増やして true。DBが使えないときは課金APIを守るため false（拒否）。 */
function quota_consume(string $uid, string $kind, ?int $limit = null): bool
{
    $pdo = quota_db();
    if ($pdo === null) {
        return false;
    }
    $limit ??= DAILY_LIMITS[$kind] ?? 100;
    return quota_transaction($pdo, static fn () => quota_consume_locked($pdo, $uid, $kind, $limit)) === true;
}

/** 読む前に書き込みロックを取る。上限到達（false）とDB障害（null）は区別する。 */
function quota_transaction(PDO $pdo, callable $work): mixed
{
    $started = false;
    try {
        $pdo->exec('BEGIN IMMEDIATE');
        $started = true;
        $result = $work();
        $pdo->exec('COMMIT');
        return $result;
    } catch (Throwable $e) {
        // SQL での BEGIN は PDO::inTransaction() で判定できない。他の処理のロックは戻さない。
        if ($started) {
            try {
                $pdo->exec('ROLLBACK');
            } catch (Throwable) {
            }
        }
        error_log('Stellise quota: ' . get_class($e));
        return null;
    }
}

/** quota_transaction 内専用。DB障害は呼び出し元まで伝え、処理全体を取り消す。 */
function quota_consume_locked(PDO $pdo, string $uid, string $kind, int $limit): bool
{
    $day = stellise_today_tokyo();
    $select = $pdo->prepare('SELECT count FROM usage WHERE uid = ? AND day = ? AND kind = ?');
    $select->execute([$uid, $day, $kind]);
    $count = (int) ($select->fetchColumn() ?: 0);
    if ($count >= $limit) {
        error_log("Stellise quota exceeded: kind={$kind}");
        return false;
    }
    $pdo->prepare('INSERT OR REPLACE INTO usage (uid, day, kind, count) VALUES (?, ?, ?, ?)')
        ->execute([$uid, $day, $kind, $count + 1]);
    // 古い行は1/50の確率でついでに掃除（cronを使わずにDBを小さく保つ）
    if (random_int(1, 50) === 1) {
        $cutoff = (new DateTimeImmutable($day))->modify('-14 days')->format('Y-m-d');
        $pdo->prepare('DELETE FROM usage WHERE day < ?')->execute([$cutoff]);
    }
    return true;
}

function quota_forget(PDO $pdo, string $uid): bool
{
    return $pdo->prepare('DELETE FROM usage WHERE uid = ?')->execute([$uid]);
}
