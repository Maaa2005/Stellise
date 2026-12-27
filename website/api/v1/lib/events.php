<?php
declare(strict_types=1);

/**
 * 継続率を測るための匿名イベント（docs/decisions A-8）。
 *
 * 送るのは「何が起きたか」と「その日付」だけ。タスク名・場所・睡眠の数値などの中身は受け取らない。
 * 広告SDKや外部の分析サービスは使わず、このサーバーの SQLite にだけ置く。
 */

const EVENT_NAMES = [
    'app_open',               // アプリを開いた（その日アクティブ）
    'onboarding_done',        // 初期設定を終えた
    'night_started',          // 夜の記録を始めた
    'morning_viewed',         // 朝のタスク画面を見た
    'tasks_ai',               // AI のタスクで朝を組めた
    'tasks_fallback',         // AI が使えず、いつもの順番になった
    'departed',               // 朝のタスクをすべて終えた
    'paywall_viewed',         // Pro の案内を見た
    'purchased',              // Pro を購入した
    'trial_end_offer_shown',  // 3朝無料の終了後の案内を見た
    'challenge_marked',       // 7日チャレンジの印がついた
    'challenge_completed',    // 7日チャレンジを完走した
];
const EVENTS_PER_REQUEST = 50;

function events_migrate(PDO $pdo): void
{
    $pdo->exec('CREATE TABLE IF NOT EXISTS events (
        uid TEXT NOT NULL,
        name TEXT NOT NULL,
        day TEXT NOT NULL,
        count INTEGER NOT NULL DEFAULT 1,
        PRIMARY KEY (uid, name, day)
    )');
    $pdo->exec('CREATE INDEX IF NOT EXISTS events_day ON events (day, name)');
}

function tokyo_day(int $timestamp): string
{
    return (new DateTimeImmutable('@' . $timestamp))->setTimezone(new DateTimeZone('Asia/Tokyo'))->format('Y-m-d');
}

// --- POST /event：アプリがまとめて送る（圏外のあいだは端末に溜めておく） ---
function api_event(ApiRequest $request, string $uid): ApiResponse
{
    if (strlen($request->body) > 20000) {
        return ApiResponse::error(413, 'Payload Too Large');
    }
    $data = json_decode($request->body, true);
    $events = is_array($data) ? ($data['events'] ?? null) : null;
    if (!is_array($events) || !array_is_list($events) || count($events) > EVENTS_PER_REQUEST) {
        return ApiResponse::error(400, 'Invalid payload');
    }
    $pdo = premium_db();
    if ($pdo === null) {
        return ApiResponse::error(503, 'Server Unavailable');
    }
    if (!quota_consume($uid, 'events')) {
        return ApiResponse::error(429, 'Too Many Requests');
    }
    // まだ /sync_entitlement を呼ぶ前でも、初めて見た日（継続率の起点）を記録しておく
    entitlement_row($uid);

    $now = stellise_now();
    $accepted = 0;
    $insert = $pdo->prepare('INSERT INTO events (uid, name, day, count) VALUES (?, ?, ?, 1)
        ON CONFLICT (uid, name, day) DO UPDATE SET count = count + 1');
    foreach ($events as $event) {
        $name = is_array($event) ? ($event['name'] ?? null) : null;
        if (!is_string($name) || !in_array($name, EVENT_NAMES, true)) {
            continue; // 知らない種類は黙って捨てる（古いサーバーに新しいアプリが送っても壊れないように）
        }
        $at = is_string($event['at'] ?? null) ? strtotime($event['at']) : false;
        // 端末の時計がずれていても、過去7日〜未来1時間の範囲に収める
        $at = $at === false ? $now : max($now - 7 * 86400, min($now + 3600, $at));
        $insert->execute([$uid, $name, tokyo_day($at)]);
        $accepted++;
    }
    return ApiResponse::json(200, ['accepted' => $accepted]);
}

/**
 * GET /stats：継続率と各段階の人数（管理用。X-Admin-Token が要る）。
 *
 * 継続率は「初めて来た日から N 日後に、何か1つでも操作した人の割合」。
 * まだ N 日経っていない日の分は null（0% と区別する）。
 */
function api_stats(ApiRequest $request): ApiResponse
{
    $token = stellise_config()['admin_token'];
    if ($token === '' || !hash_equals($token, $request->header('X-Admin-Token'))) {
        return ApiResponse::error(404, 'Not Found'); // 口があること自体を知らせない
    }
    $pdo = premium_db();
    if ($pdo === null) {
        return ApiResponse::error(503, 'Server Unavailable');
    }
    $days = max(1, min(90, (int) ($request->query['days'] ?? 30)));
    $now = stellise_now();
    $today = tokyo_day($now);
    $from = tokyo_day($now - ($days - 1) * 86400);

    $users = $pdo->query('SELECT uid, first_seen, trial_ends, purchase_expires FROM entitlements')->fetchAll(PDO::FETCH_ASSOC);
    $activeDays = [];
    foreach ($pdo->query('SELECT DISTINCT uid, day FROM events') as $row) {
        $activeDays[$row['uid']][$row['day']] = true;
    }

    $cohorts = [];
    foreach ($users as $user) {
        $start = tokyo_day((int) $user['first_seen']);
        if ($start < $from) {
            continue;
        }
        $cohorts[$start] ??= ['day' => $start, 'new_users' => 0, 'd1' => 0, 'd3' => 0, 'd7' => 0];
        $cohorts[$start]['new_users']++;
        foreach ([1, 3, 7] as $n) {
            $target = (new DateTimeImmutable($start))->modify("+{$n} days")->format('Y-m-d');
            if (isset($activeDays[$user['uid']][$target])) {
                $cohorts[$start]["d{$n}"]++;
            }
        }
    }
    ksort($cohorts);
    $rows = [];
    $totals = ['new_users' => 0, 'd1' => [0, 0], 'd3' => [0, 0], 'd7' => [0, 0]];
    foreach ($cohorts as $cohort) {
        $row = ['day' => $cohort['day'], 'new_users' => $cohort['new_users']];
        foreach ([1, 3, 7] as $n) {
            $target = (new DateTimeImmutable($cohort['day']))->modify("+{$n} days")->format('Y-m-d');
            if ($target > $today) {
                $row["d{$n}_rate"] = null; // まだその日が来ていない
                continue;
            }
            $row["d{$n}_rate"] = round($cohort["d{$n}"] / $cohort['new_users'], 3);
            $totals["d{$n}"][0] += $cohort["d{$n}"];
            $totals["d{$n}"][1] += $cohort['new_users'];
        }
        $totals['new_users'] += $cohort['new_users'];
        $rows[] = $row;
    }

    $funnel = [];
    $count = $pdo->prepare('SELECT COUNT(DISTINCT uid) FROM events WHERE name = ? AND day >= ?');
    foreach (EVENT_NAMES as $name) {
        $count->execute([$name, $from]);
        $funnel[$name] = (int) $count->fetchColumn();
    }

    $rate = static fn (array $pair): ?float => $pair[1] > 0 ? round($pair[0] / $pair[1], 3) : null;
    return ApiResponse::json(200, [
        'period' => ['from' => $from, 'to' => $today],
        'summary' => [
            'new_users' => $totals['new_users'],
            'd1_rate' => $rate($totals['d1']),
            'd3_rate' => $rate($totals['d3']),
            'd7_rate' => $rate($totals['d7']),
            'active_purchases' => count(array_filter($users, static fn ($u) => (int) $u['purchase_expires'] > $now)),
            'active_trials' => count(array_filter($users, static fn ($u) => (int) $u['trial_ends'] > $now && (int) $u['purchase_expires'] <= $now)),
        ],
        'users_reaching_each_step' => $funnel,
        'cohorts' => $rows,
    ]);
}

function events_forget(string $uid): bool
{
    $delete = premium_db()?->prepare('DELETE FROM events WHERE uid = ?');
    // 再試行で対象が0件なのは成功。接続・準備・実行の失敗とは区別する。
    return $delete && $delete->execute([$uid]);
}
