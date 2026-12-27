<?php
declare(strict_types=1);

// /api/v1/<endpoint> はすべてここに来る（.htaccess で書き換え）
require __DIR__ . '/lib/core.php';
require __DIR__ . '/lib/firebase.php';
require __DIR__ . '/lib/quota.php';
require __DIR__ . '/lib/premium.php';
require __DIR__ . '/lib/handlers.php';

// クエリで経路を渡すと ?route= の上書きが起きうるので、実際のURLパスから決める
$uriPath = (string) parse_url((string) ($_SERVER['REQUEST_URI'] ?? ''), PHP_URL_PATH);
$path = preg_replace('#^.*/api/v1#', '', $uriPath) ?? '';
$path = $path === '/index.php' ? '' : $path;
$query = $_GET;

$headers = function_exists('getallheaders') ? (getallheaders() ?: []) : [];
if (!isset($headers['Authorization']) && isset($_SERVER['HTTP_AUTHORIZATION'])) {
    // さくらの CGI 版 PHP では Authorization が getallheaders に出ないことがある
    $headers['Authorization'] = $_SERVER['HTTP_AUTHORIZATION'];
}
if (!isset($headers['Authorization']) && isset($_SERVER['REDIRECT_HTTP_AUTHORIZATION'])) {
    $headers['Authorization'] = $_SERVER['REDIRECT_HTTP_AUTHORIZATION'];
}

$body = (string) file_get_contents('php://input', false, null, 0, MAX_BODY_BYTES + 1);

try {
    $response = handle_api(new ApiRequest(
        (string) ($_SERVER['REQUEST_METHOD'] ?? 'GET'),
        $path,
        $query,
        $headers,
        $body,
        (string) ($_SERVER['REMOTE_ADDR'] ?? ''),
    ));
} catch (Throwable $e) {
    error_log('Stellise API: ' . get_class($e));
    $response = ApiResponse::error(500, 'Internal Error');
}

http_response_code($response->status);
header('Content-Type: application/json; charset=utf-8');
header('Cache-Control: no-store');
header('X-Content-Type-Options: nosniff');
foreach ($response->headers as $name => $value) {
    header("{$name}: {$value}");
}
echo json_encode($response->body, JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES);
