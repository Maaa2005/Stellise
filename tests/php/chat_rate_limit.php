<?php
declare(strict_types=1);

// php tests/php/chat_rate_limit.php — 各リクエストは独立したCLI。通信・実設定・共有領域の掃除なし。
if (PHP_SAPI !== 'cli') {
    exit(1);
}
const TEST_TIME = 1700000000;
const TEST_ADDRESS = '192.0.2.7';
$api = realpath(dirname(__DIR__, 2) . '/website/api/chat.php');

if (($argv[1] ?? '') === 'request') {
    [, , $sandbox, $address, $now, $origin, $failure] = $argv;
    if (realpath(sys_get_temp_dir()) !== realpath($sandbox)
        || !preg_match('/^stellise-chat-test-[a-f0-9]{32}$/D', basename($sandbox))) {
        exit(2); // 旧版でも本物の一時領域を走査させない
    }
    // PHP 8 の disable_functions でこの子プロセスだけ時計と入力を差し替える。
    function time(): int { return (int) $GLOBALS['now']; }
    function random_int(int $min, int $max): int { return $min; } // 必ず掃除する回
    if ($failure === 'rename') {
        function rename(string $from, string $to): bool { return false; }
    }
    if ($failure === 'flock') {
        function flock($stream, int $operation): bool { return false; }
    }
    function file_get_contents(string $path, mixed ...$args): string|false
    {
        if ($path === 'php://input') {
            $GLOBALS['readInput'] = true;
            return '{"question":"fixture"}';
        }
        if (basename($path) === 'support-manual.md') {
            return 'fixture';
        }
        if (!str_starts_with($path, $GLOBALS['sandbox'] . DIRECTORY_SEPARATOR)) {
            throw new RuntimeException('Unexpected read');
        }
        $stream = fopen($path, 'rb');
        if (!$stream) {
            return false;
        }
        $raw = stream_get_contents($stream, $args[3] ?? -1);
        fclose($stream);
        return $raw;
    }
    $_SERVER['REQUEST_METHOD'] = 'POST';
    $_SERVER['HTTP_ORIGIN'] = $origin;
    $_SERVER['REMOTE_ADDR'] = $address;
    $_SERVER['DOCUMENT_ROOT'] = $sandbox . '/public';
    $readInput = false;
    ob_start();
    register_shutdown_function(static function (): void {
        ob_end_clean();
        echo json_encode([http_response_code(), $GLOBALS['readInput']]);
    });
    require $api;
    exit(2);
}

function check(bool $ok, string $message): void
{
    if (!$ok) {
        throw new RuntimeException($message);
    }
}

function request(int $expected, int $now = TEST_TIME, string $address = TEST_ADDRESS,
    string $origin = 'https://stellise-app.com', string $failure = ''): void
{
    global $sandbox;
    $disabled = 'time,random_int,file_get_contents,curl_exec' . ($failure === '' ? '' : ',' . $failure);
    $proc = proc_open([PHP_BINARY, '-d', "sys_temp_dir=$sandbox", '-d', "disable_functions=$disabled",
        __FILE__, 'request', $sandbox, $address, (string) $now, $origin, $failure],
        [1 => ['pipe', 'w'], 2 => ['pipe', 'w']], $pipes, null,
        ['TMPDIR' => $sandbox, 'STELLISE_CONFIG_PATH' => $sandbox . '/absent', 'GEMINI_API_KEY' => '']);
    check(is_resource($proc), 'CLIを起動できない');
    $stdout = stream_get_contents($pipes[1]);
    $result = json_decode($stdout, true);
    fclose($pipes[1]);
    $stderr = stream_get_contents($pipes[2]); // 例外のログは応答に混ぜない
    fclose($pipes[2]);
    $exit = proc_close($proc);
    if ($exit !== 0) {
        preg_match('/(?:Fatal error|Warning): ([^\n]{1,120})/', $stdout . $stderr, $diagnostic);
        throw new RuntimeException("CLI異常終了: $exit (" . ($diagnostic[1] ?? 'unknown') . ')');
    }
    $actual = (int) ($result[0] ?? 0);
    check($result === [$expected, $expected === 200], "期待 HTTP {$expected}、実際 HTTP {$actual} または入力を読む順番が不正");
}

$sandbox = realpath(sys_get_temp_dir()) . '/stellise-chat-test-' . bin2hex(random_bytes(16));
check(mkdir($sandbox, 0700), '試験用領域を作成できない');
$dir = $sandbox . '/stellise-support-' . hash('sha256', dirname($api));
$name = hash('sha256', TEST_ADDRESS) . '.json';
$record = $dir . '/' . $name;
$legacy = $sandbox . '/stellise-support-' . $name;
$unrelated = $sandbox . '/stellise-support-unrelated.json';
$other = '198.51.100.9';
$stale = $dir . '/' . hash('sha256', 'stale') . '.json';
try {
    file_put_contents($unrelated, 'fixture');
    touch($unrelated, TEST_TIME - 601);
    request(403, origin: 'https://invalid.example');
    check(!file_exists($dir), '拒否した送信元を記録した');

    // 旧版は回数ファイルが開けなくても先へ進み、無関係なファイルまで消す。
    mkdir($legacy, 0700);
    file_put_contents($dir, 'not a directory');
    request(503);
    check(is_file($unrelated), '共有領域の別ファイルを削除した');
    unlink($dir);
    rmdir($legacy);
    request(503, failure: 'flock');
    check(!file_exists($record), 'ロック失敗時に記録した');

    file_put_contents($stale, '[1]');
    touch($stale, TEST_TIME - 601);
    file_put_contents($dir . '/unrelated.json', 'fixture');
    touch($dir . '/unrelated.json', TEST_TIME - 601);
    request(200);
    check(!file_exists($stale) && is_file($unrelated) && is_file($dir . '/unrelated.json'), '掃除の範囲が不正');
    $first = file_get_contents($record);
    request(503, failure: 'rename');
    check(file_get_contents($record) === $first, '書き込み失敗で以前の回数が消えた');
    for ($i = 2; $i <= 15; $i++) {
        request(200);
    }
    request(429);
    request(429, TEST_TIME - 1); // 時刻が逆順でも枠をリセットしない
    request(200, address: $other);
    request(429, TEST_TIME + 599);
    request(200, TEST_TIME + 600);
    check(json_decode(file_get_contents($record), true) === [TEST_TIME + 600], '600秒ちょうどの扱いが不正');
    foreach (['', '{', '{}', '[1,"bad"]'] as $bad) {
        file_put_contents($record, $bad);
        request(503);
        check(file_get_contents($record) === $bad, '壊れた記録を0回で上書きした');
    }
    echo "OK: 送信前の拒否・専用領域・記録の失敗・15回と600秒の境界\n";
} finally {
    // この試験が作った名前だけを片付ける。
    foreach ([$record, $dir . '/' . hash('sha256', $other) . '.json', $stale, $dir . '/unrelated.json',
        $dir . '/.lock', $legacy, $unrelated, $dir, $sandbox] as $path) {
        if (is_file($path)) {
            unlink($path);
        } elseif (is_dir($path)) {
            rmdir($path);
        }
    }
}
