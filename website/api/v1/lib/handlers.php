<?php
declare(strict_types=1);

/**
 * Stellise アプリ用 API v1。旧 Flask 版（backend.py）と同じパス・同じ応答形式にしてあるので、
 * アプリ側はベースURLを差し替えるだけで移行できる。
 */

const MAX_BODY_BYTES = 50000;
const TRAVEL_FALLBACK = ['duration_seconds' => 1800, 'has_delay' => false];

function handle_api(ApiRequest $request): ApiResponse
{
    $route = trim($request->path, '/');
    $routes = [
        '' => ['GET', 'api_health', false],
        'get_weather' => ['GET', 'api_get_weather', true],
        'get_travel_time' => ['GET', 'api_get_travel_time', true],
        'suggest_tasks' => ['POST', 'api_suggest_tasks', true],
        'delete_account' => ['DELETE', 'api_delete_account', true],
        'sync_entitlement' => ['POST', 'api_sync_entitlement', true],
        'event' => ['POST', 'api_event', true],
        'stats' => ['GET', 'api_stats', false],
    ];
    if (!isset($routes[$route])) {
        return ApiResponse::error(404, 'Not Found');
    }
    [$method, $handler, $needsAuth] = $routes[$route];
    if ($request->method !== $method) {
        return ApiResponse::json(405, ['error' => 'Method Not Allowed'], ['Allow' => $method]);
    }
    if (!$needsAuth) {
        return $handler($request);
    }
    $uid = firebase_uid_from_request($request);
    if ($uid === null) {
        return ApiResponse::error(401, 'Unauthorized');
    }
    return $handler($request, $uid);
}

/** 設定漏れが一目で分かるヘルスチェック（値そのものは返さない）。 */
function api_health(ApiRequest $request): ApiResponse
{
    $config = stellise_config();
    $checks = [
        'gemini' => $config['gemini_api_key'] !== '',
        'openweather' => $config['openweather_api_key'] !== '',
        'google_maps' => $config['google_maps_api_key'] !== '',
        'firebase_project' => $config['firebase_project_id'] !== '',
        'service_account' => is_file($config['service_account_path']),
        'quota_db' => premium_db() !== null,
        'apple_root' => apple_root_pem() !== null,
    ];
    return ApiResponse::json(200, [
        'ok' => !in_array(false, $checks, true),
        'service' => 'Stellise Backend',
        'checks' => $checks,
    ]);
}

// --- 天気（要認証。OpenWeather の無料枠を外部から使い切られないように） ---
function api_get_weather(ApiRequest $request, string $uid): ApiResponse
{
    $lat = filter_var($request->query['lat'] ?? null, FILTER_VALIDATE_FLOAT);
    $lon = filter_var($request->query['lon'] ?? null, FILTER_VALIDATE_FLOAT);
    if ($lat === false || $lon === false || !is_finite($lat) || !is_finite($lon)
        || $lat < -90 || $lat > 90 || $lon < -180 || $lon > 180) {
        return ApiResponse::error(400, 'Invalid coordinates');
    }
    $key = stellise_config()['openweather_api_key'];
    if ($key === '') {
        return ApiResponse::error(500, 'No API Key');
    }
    // 不正リクエストや設定不備ではクォータを消費しない
    if (!quota_consume($uid, 'weather')) {
        return ApiResponse::error(429, 'Too Many Requests');
    }
    $url = 'https://api.openweathermap.org/data/2.5/weather?' . http_build_query([
        'lat' => $lat, 'lon' => $lon, 'appid' => $key, 'units' => 'metric', 'lang' => 'ja',
    ]);
    $response = stellise_http_json('GET', $url);
    if ($response['status'] === 0 || $response['json'] === null) {
        return ApiResponse::error(502, 'Weather Unavailable');
    }
    return ApiResponse::json($response['status'], $response['json']);
}

// --- 移動時間（要認証＋Pro限定。Google Maps は従量課金のため） ---
function api_get_travel_time(ApiRequest $request, string $uid): ApiResponse
{
    $origin = trim((string) ($request->query['origin'] ?? ''));
    $destination = trim((string) ($request->query['destination'] ?? ''));
    $mode = (string) ($request->query['mode'] ?? 'driving');
    $originLength = mb_strlen($origin);
    $destinationLength = mb_strlen($destination);
    if ($originLength < 1 || $originLength > 300 || $destinationLength < 1 || $destinationLength > 300) {
        return ApiResponse::error(400, 'Invalid route');
    }
    if (!in_array($mode, ['driving', 'walking', 'transit', 'bicycling'], true)) {
        return ApiResponse::error(400, 'Invalid mode');
    }
    // 無料ユーザーは端末内 MapKit で計算するのでここには来ない。来たら改造クライアント等なので拒否（Pro はサーバーの記録だけで判定）
    if (!is_premium($uid)) {
        return ApiResponse::json(403, ['error' => 'Premium Required', 'summary' => 'プレミアム限定'] + TRAVEL_FALLBACK);
    }
    if (!quota_consume($uid, 'travel_premium')) {
        return ApiResponse::json(429, ['error' => 'Too Many Requests', 'summary' => '上限到達'] + TRAVEL_FALLBACK);
    }
    $key = stellise_config()['google_maps_api_key'];
    if ($key === '') {
        return ApiResponse::json(200, ['summary' => 'サーバ設定エラー', 'degraded' => true] + TRAVEL_FALLBACK);
    }

    $url = 'https://maps.googleapis.com/maps/api/distancematrix/json?' . http_build_query([
        'origins' => $origin,
        'destinations' => $destination,
        'mode' => $mode,
        'language' => 'ja',
        'departure_time' => 'now',
        'key' => $key,
    ]);
    $response = stellise_http_json('GET', $url);
    $matrix = $response['json'];
    // アプリは {duration_seconds, has_delay, summary} の3点でデコードするので、どの分岐でも揃える。
    // degraded: true は「推定値（30分）で代用した」印。アプリはこれを見てユーザーに知らせる。
    if (!is_array($matrix) || ($matrix['status'] ?? '') !== 'OK') {
        error_log('Stellise Maps error: ' . ($matrix['status'] ?? 'no response'));
        return ApiResponse::json(200, ['summary' => '取得エラー', 'degraded' => true] + TRAVEL_FALLBACK);
    }
    $element = $matrix['rows'][0]['elements'][0] ?? [];
    if (($element['status'] ?? '') !== 'OK') {
        return ApiResponse::json(200, ['summary' => '経路不明', 'degraded' => true] + TRAVEL_FALLBACK);
    }
    $duration = (int) ($element['duration']['value'] ?? 1800);
    $withTraffic = (int) ($element['duration_in_traffic']['value'] ?? $duration);
    $delay = $withTraffic - $duration;
    $hasDelay = $delay > 300;
    return ApiResponse::json(200, [
        'duration_seconds' => $withTraffic,
        'has_delay' => $hasDelay,
        'summary' => $hasDelay ? '渋滞 (+' . intdiv($delay, 60) . '分)' : '順調',
    ]);
}

// AIが出しがちな不自然なタスク（起床行為そのもの・朝に行わない行動）
const BANNED_TASK_KEYWORDS = ['起きる', '起床', '目を覚ます', 'アラーム', '湯船', '就寝', '寝る', '夕食', '夕飯'];

/** Gemini の出力から不自然なタスクを除き、所要時間を1〜30分に収める。 */
function sanitize_tasks(array $tasks): array
{
    $cleaned = [];
    foreach ($tasks as $task) {
        if (!is_array($task)) {
            continue;
        }
        $title = trim((string) ($task['title'] ?? ''));
        if ($title === '' || mb_strlen($title) > 60) {
            continue;
        }
        foreach (BANNED_TASK_KEYWORDS as $word) {
            if (str_contains($title, $word)) {
                continue 2;
            }
        }
        $time = (string) ($task['time'] ?? '');
        if (!preg_match('/^([01]?\d|2[0-3]):([0-5]\d)$/', $time, $m)) {
            continue;
        }
        // 深夜（20時〜4時）だけ捨てる。以前は4〜12時以外を捨てていたため、
        // 午後に予定がある日（大学の3限など）の提案が全部消えていた
        $hour = (int) $m[1];
        if ($hour < 4 || $hour >= 20) {
            continue;
        }
        $minutes = preg_match('/\d+/', (string) ($task['duration'] ?? ''), $d) ? max(1, min((int) $d[0], 30)) : 5;
        $cleaned[] = [
            'title' => $title,
            'time' => $time,
            'duration' => "{$minutes} min",
            'source' => (string) ($task['source'] ?? 'ai'),
        ];
        if (count($cleaned) === 15) {
            break;
        }
    }
    return $cleaned;
}

function short_text(mixed $value, int $limit = 300): string
{
    return mb_substr(is_scalar($value) ? (string) $value : '', 0, $limit);
}

/** 入力を検証して、プロンプトに渡す材料に整える。不正なら null。 */
function parse_suggest_payload(mixed $data): ?array
{
    if (!is_array($data) || array_is_list($data)) {
        return null;
    }
    $lists = [];
    foreach (['feedback_history' => 10, 'user_master_tasks' => 20, 'calendar_events' => 10] as $key => $max) {
        $value = $data[$key] ?? [];
        if (!is_array($value) || !array_is_list($value)) {
            return null;
        }
        $items = array_values(array_filter(array_slice($value, 0, $max), 'is_array'));
        foreach ($items as $item) {
            foreach ($item as $field) {
                if (is_array($field) || mb_strlen((string) $field) > 500) {
                    return null;
                }
            }
        }
        $lists[$key] = $items;
    }

    $weather = $data['weather_info'] ?? [];
    if (!is_array($weather)) {
        return null;
    }
    $main = $weather['main'] ?? [];
    $items = $weather['weather'] ?? [];
    if (!is_array($main) || !is_array($items)) {
        return null;
    }
    $temperature = $main['temp'] ?? 0;
    if (!is_int($temperature) && !is_float($temperature)) {
        return null;
    }
    if (!is_finite((float) $temperature) || $temperature < -100 || $temperature > 100) {
        return null;
    }
    $sleepScore = $data['sleep_score'] ?? 0;
    if (!is_int($sleepScore) || $sleepScore < 0 || $sleepScore > 100) {
        return null;
    }

    $good = [];
    $bad = [];
    foreach ($lists['feedback_history'] as $feedback) {
        $title = short_text($feedback['title'] ?? '');
        if (!empty($feedback['is_good'])) {
            $good[] = $title;
        } else {
            $bad[] = $title;
        }
    }

    return [
        'master_tasks' => array_map(static fn (array $t): string => short_text($t['title'] ?? ''), $lists['user_master_tasks']),
        'calendar_events' => array_map(static fn (array $e): array => [
            'title' => short_text($e['title'] ?? ''),
            'start' => short_text($e['start'] ?? ''),
            'end' => short_text($e['end'] ?? ''),
        ], $lists['calendar_events']),
        'good' => $good,
        'bad' => $bad,
        'weather_description' => short_text(is_array($items[0] ?? null) ? ($items[0]['description'] ?? '不明') : '不明', 100),
        'temperature' => (float) $temperature,
        'departure_time' => short_text($data['departure_time'] ?? '指定なし', 500),
        'sleep_score' => $sleepScore,
    ];
}

function json_ja(mixed $value): string
{
    return json_encode($value, JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES);
}

function build_task_prompt(array $p, bool $isPremium): string
{
    $tasks = json_ja($p['master_tasks']);
    $events = json_ja($p['calendar_events']);
    $departure = $p['departure_time'];
    $score = $p['sleep_score'];

    if (!$isPremium) {
        return <<<PROMPT
あなたはユーザーの「朝のルーティン」を作成する優秀なAIアシスタントです。
以下の予定とタスクから、今日の朝のスケジュールを作成してください。

予定: {$events}
タスク: {$tasks}
出発時刻: {$departure}
昨晩の睡眠スコア: {$score} / 100
（70点未満なら寝不足です。新しいタスクは追加せず、各タスクの所要時間と間隔にゆとりを持たせてください）

【スケジュール作成の絶対ルール（厳守）】
1. 時間計算:
   - 予定（出発時刻）がある場合: 起床から「出発時刻（{$departure}）」までの間にすべてのタスクが終わるように時間を逆算して組むこと。
   - 予定（出発時刻）が「指定なし」の場合: 起床から「2時間後まで」の間にすべてのタスクが終わるようにゆったりと組むこと。
2. 時間帯の制限:
   いかなる場合でも、夜や深夜（20:00〜04:00など）の時間は絶対に出力しないこと。必ず「朝（04:00以降）」の時刻を設定すること。
3. タスクの順番（超重要）:
   提供された「タスク」の配列の順番を【絶対に】変更せず、リストの上から順番通りにスケジュールを組むこと。
4. 所要時間の目安（日本人の朝の実態調査に基づく。durationはこれを基準にすること）:
   歯磨き・洗顔 2〜5分 / 朝食 10〜15分 / 着替え 3〜5分 / ヘアセット 3〜10分 /
   メイク 10〜25分 / シャワー 10〜15分 / 弁当の準備 10〜20分 / ゴミ出し 3〜5分
   30分を超えるdurationは禁止。
5. 禁止タスク（超重要）:
   「起きる」「起床する」「アラームを止める」など起床行為そのものをタスクにしないこと（スケジュールはすでに起きた後から始まる）。
6. 余った時間（超重要）:
   出発時刻まで時間が余っても、それを埋めるためのタスク（「出発準備」「最終確認」「自由時間」など）を作らないこと。
   各タスクは目安の所要時間のまま置き、余った時間は「ゆとり」として最後のタスクと出発の間に空けておくこと。

出力: [ {"title": "...", "time": "HH:MM", "duration": "XX min", "source": "ai"} ]
- JSONのみを出力してください。Markdown記法や余計な文章は一切不要です。
PROMPT;
    }

    $feedback = '';
    if ($p['good'] !== [] || $p['bad'] !== []) {
        $good = json_ja($p['good']);
        $bad = json_ja($p['bad']);
        $feedback = <<<FEEDBACK

【過去のユーザーの好み（超重要）】
- ユーザーが喜んだ提案(Good): {$good}
- ユーザーが不要だと感じた提案(Bad): {$bad}
-> Badリストにあるタスクや、それに似たタスクは【絶対に二度と提案しないでください】。
-> Goodリストにある傾向を学習し、それに沿った気遣いタスクを生成してください。

FEEDBACK;
    }
    $weather = $p['weather_description'];
    $temp = $p['temperature'];

    return <<<PROMPT
あなたはユーザー専属の、非常に気が利く優秀な執事です。
以下の「ユーザーの状況」を深く読み取り、最適な朝のタスクリスト(JSON)を作成してください。
{$feedback}
【ユーザーの状況】
1. 天気: {$weather}（気温: {$temp}℃）
   -> 雨なら「傘を持つ」タスクを追加したり、移動の準備を早めてください。
   -> 寒いなら「コートを着る」「マフラーを持つ」などを考慮してください。
2. 昨晩の睡眠スコア: {$score} / 100
   -> 70点未満なら「寝不足」です。準備時間を長めに確保し、気遣いタスクは休息系（白湯を飲む、深呼吸 等）だけに絞り、タスク総数を最小限にしてください。
   -> 90点以上なら「絶好調」です。朝の勉強や運動など、積極的なタスクを提案しても良いでしょう。
3. 出発時刻: {$departure}
4. マスタタスク(ルーティン): {$tasks}
5. カレンダーの予定: {$events}

【スケジュール作成の絶対ルール（厳守）】
1. 時間計算:
   - 予定（出発時刻）がある場合: 起床から「出発時刻（{$departure}）」までの間にすべてのタスクが終わるように逆算すること。
   - 予定（出発時刻）が「指定なし」の場合: 起床から「2時間後まで」の間にすべてのタスクが終わるようにゆったりと組むこと。
2. 時間帯の制限:
   いかなる場合でも、夜や深夜（20:00〜04:00など）の時間は絶対に出力しないこと。必ず「朝（04:00以降）」の時刻を設定すること。
3. タスクの順番（超重要）:
   「マスタタスク(ルーティン)」の配列の順番を【絶対に】変更せず、上から順番通りにスケジュールを組むこと。
4. 気遣いタスクの追加:
   マスタタスクの順番を維持した上で、その前後や合間に、天候や睡眠スコアに合わせた「気遣いタスク」を自然な流れで追加してください。
   日本の朝の生活実態に合った提案にすること。例:
   - 雨・悪天候: 「傘を持つ」「レインコートを出す」
   - 寒い日: 「白湯を飲む」「コート・マフラーを出す」
   - 平日: 「ゴミ出し」（日本ではゴミは回収日の朝8時までに出す習慣がある）
   - 睡眠スコアが高い日: 「軽いストレッチ」「朝の勉強」など前向きな提案
5. 最初のタスク（超重要）:
   先頭には必ず、起床直後の寝ぼけた頭でも迷わず実行できる1〜3分のマイクロタスク
   （「コップ一杯の水を飲む」「カーテンを開けて日光を浴びる」等）を1つ置くこと。
6. 所要時間の目安（日本人の朝の実態調査に基づく。各タスクのdurationはこれを基準にすること）:
   歯磨き・洗顔 2〜5分 / 水・白湯 2〜3分 / 朝食 10〜15分 / 着替え 3〜5分 /
   ヘアセット 3〜10分 / スキンケア 2〜5分 / メイク 10〜25分 / 髭剃り 3〜5分 /
   シャワー 10〜15分 / 弁当の準備 10〜20分 / ゴミ出し 3〜5分
   目安にない気遣いタスク（傘を持つ 等）は1〜5分とすること。30分を超えるdurationは禁止。
7. 禁止タスク（超重要）:
   - 「起きる」「起床する」「目を覚ます」「アラームを止める」など、起床行為そのものは絶対にタスクにしないこと。
   - 「湯船に浸かる」「夕食」「就寝準備」など、日本の朝のルーティンとして不自然な行動を出力しないこと。
8. 余った時間（超重要）:
   出発時刻まで時間が余っても、それを埋めるためのタスク（「出発準備」「最終確認」「自由時間」など）を作らないこと。
   各タスクは目安の所要時間のまま置き、余った時間は「ゆとり」として最後のタスクと出発の間に空けておくこと。

【出力ルール】
- 出発時刻には絶対に間に合わせること。
- フォーマット: [ {"title": "タスク名", "time": "HH:MM", "duration": "XX min", "source": "ai"} ]
- JSONのみを出力してください。Markdown記法は不要です。
PROMPT;
}

// --- AIタスク提案（要認証。無料/有料でモデルとクォータを分ける） ---
function api_suggest_tasks(ApiRequest $request, string $uid): ApiResponse
{
    $config = stellise_config();
    if ($config['gemini_api_key'] === '') {
        return ApiResponse::error(503, 'Server Unavailable');
    }
    if (strlen($request->body) > MAX_BODY_BYTES) {
        return ApiResponse::error(413, 'Payload Too Large');
    }
    $payload = parse_suggest_payload(json_decode($request->body, true));
    if ($payload === null) {
        return ApiResponse::error(400, 'Invalid payload');
    }

    $isPremium = is_premium($uid);
    if (!quota_consume($uid, $isPremium ? 'suggest_premium' : 'suggest_free')) {
        // 429 を返すとアプリは端末内のルーティン並べに切り替わる
        return ApiResponse::error(429, 'Too Many Requests');
    }

    $prompt = build_task_prompt($payload, $isPremium);
    $models = array_values(array_unique([
        $isPremium ? $config['gemini_model_premium'] : $config['gemini_model_free'],
        $config['gemini_model_fallback'],
    ]));
    // アプリは60秒で諦めるので、サーバー側は全体で45秒に収める
    $deadline = microtime(true) + 45;
    foreach ($models as $i => $model) {
        $remaining = (int) floor($deadline - microtime(true));
        if ($remaining < 5) {
            break;
        }
        $started = microtime(true);
        $tasks = gemini_generate_tasks($model, $prompt, min($i === 0 ? 25 : 20, $remaining));
        // どのモデルが何秒かかったかだけを残す（中身は残さない）。モデル選びの判断材料にする
        error_log(sprintf('Stellise Gemini %s %s %.1fs', $model, $tasks === null ? 'failed' : 'ok', microtime(true) - $started));
        if ($tasks !== null) {
            return ApiResponse::json(200, sanitize_tasks($tasks));
        }
    }
    // 空配列ではなく 502 を返し、アプリが「AIに繋がらなかった」と表示できるようにする
    return ApiResponse::error(502, 'AI Unavailable');
}

/** Gemini にタスクを作らせる。失敗・時間切れ・形が違うときは null。 */
function gemini_generate_tasks(string $model, string $prompt, int $timeout): ?array
{
    $response = stellise_http_json(
        'POST',
        'https://generativelanguage.googleapis.com/v1beta/models/' . rawurlencode($model) . ':generateContent',
        ['x-goog-api-key: ' . stellise_config()['gemini_api_key']],
        [
            'contents' => [['role' => 'user', 'parts' => [['text' => $prompt]]]],
            'generationConfig' => ['responseMimeType' => 'application/json'],
        ],
        $timeout
    );
    $text = $response['json']['candidates'][0]['content']['parts'][0]['text'] ?? null;
    $tasks = is_string($text) ? json_decode($text, true) : null;
    if ($response['status'] !== 200 || !is_array($tasks) || !array_is_list($tasks)) {
        return null;
    }
    return $tasks;
}

function api_delete_account(ApiRequest $request, string $uid): ApiResponse
{
    $pdo = quota_db();
    if ($pdo === null) {
        return ApiResponse::error(503, 'Server Unavailable');
    }
    if (!firestore_delete_user_data($uid)) {
        return ApiResponse::error(500, 'Internal Error');
    }

    // イベントを含む4表をまとめて確定してから Auth を消す。途中で失敗しても同じ UID でやり直せる。
    // 外部通信中は SQLite の書き込みロックを持たない。
    try {
        if (!$pdo->beginTransaction() || !quota_forget($pdo, $uid) || !premium_forget($pdo, $uid)
            || !events_forget($uid) || !$pdo->commit()) {
            throw new RuntimeException('Account cleanup failed');
        }
    } catch (Throwable $e) {
        if ($pdo->inTransaction()) {
            $pdo->rollBack();
        }
        error_log('Stellise account cleanup: ' . get_class($e));
        return ApiResponse::error(503, 'Server Unavailable');
    }
    if (!firebase_delete_auth_user($uid)) {
        return ApiResponse::error(500, 'Internal Error');
    }
    return ApiResponse::json(200, ['status' => 'deleted']);
}
