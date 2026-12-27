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
    'events' => 100,          // 匿名イベントの送信（まとめて送るので通常は数回/日）
];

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
    events_migrate($pdo);
}

/** 上限内なら1増やして true。DBが使えないときは課金APIを守るため false（拒否）。 */
function quota_consume(string $uid, string $kind): bool
{
    $pdo = quota_db();
    if ($pdo === null) {
        return false;
    }
    $limit = DAILY_LIMITS[$kind] ?? 100;
    $day = stellise_today_tokyo();
    try {
        // BEGIN IMMEDIATE で書き込みロックを先に取り、同時リクエストでの数え漏れを防ぐ
        $pdo->exec('BEGIN IMMEDIATE');
        $select = $pdo->prepare('SELECT count FROM usage WHERE uid = ? AND day = ? AND kind = ?');
        $select->execute([$uid, $day, $kind]);
        $count = (int) ($select->fetchColumn() ?: 0);
        if ($count >= $limit) {
            $pdo->exec('COMMIT');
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
        $pdo->exec('COMMIT');
        return true;
    } catch (Throwable $e) {
        // BEGIN を SQL で発行しているので PDO::inTransaction() では判定できない
        try {
            $pdo->exec('ROLLBACK');
        } catch (Throwable) {
        }
        error_log('Stellise quota: ' . get_class($e));
        return false;
    }
}

function quota_forget(PDO $pdo, string $uid): bool
{
    return $pdo->prepare('DELETE FROM usage WHERE uid = ?')->execute([$uid]);
}
