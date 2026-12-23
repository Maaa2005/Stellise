<?php
declare(strict_types=1);

/**
 * 共通処理：設定の読み込み、HTTPクライアント、JSONレスポンス。
 *
 * 外部通信はすべて stellise_http() を通す。テストでは $GLOBALS['stellise_http'] に
 * 偽の関数を入れて、ネットワークなしで Gemini・Google・OpenWeather を差し替える。
 */

final class ApiResponse
{
    public function __construct(
        public readonly int $status,
        public readonly mixed $body,
        public readonly array $headers = [],
    ) {
    }

    public static function json(int $status, mixed $body, array $headers = []): self
    {
        return new self($status, $body, $headers);
    }

    public static function error(int $status, string $message, array $extra = []): self
    {
        return new self($status, ['error' => $message] + $extra);
    }
}

final class ApiRequest
{
    public function __construct(
        public readonly string $method,
        public readonly string $path,
        public readonly array $query = [],
        public readonly array $headers = [],
        public readonly string $body = '',
    ) {
    }

    public function header(string $name): string
    {
        $wanted = strtolower($name);
        foreach ($this->headers as $key => $value) {
            if (strtolower((string) $key) === $wanted) {
                return (string) $value;
            }
        }
        return '';
    }
}

/**
 * 秘密設定は公開フォルダの1つ上の stellise-secrets.php に置く（チャットボットと共用）。
 * 環境変数があればそちらを優先する（ローカル開発・テスト用）。
 */
function stellise_config(): array
{
    static $config = null;
    if (isset($GLOBALS['stellise_config_override'])) {
        return $GLOBALS['stellise_config_override'];
    }
    if ($config !== null) {
        return $config;
    }

    $documentRoot = rtrim((string) ($_SERVER['DOCUMENT_ROOT'] ?? ''), DIRECTORY_SEPARATOR);
    $outside = $documentRoot !== '' ? dirname($documentRoot) : sys_get_temp_dir();
    $path = (string) (getenv('STELLISE_CONFIG_PATH') ?: $outside . DIRECTORY_SEPARATOR . 'stellise-secrets.php');
    $file = [];
    if (is_file($path)) {
        $loaded = require $path;
        if (is_array($loaded)) {
            $file = $loaded;
        }
    }

    $pick = static function (string $env, string $key, string $default = '') use ($file): string {
        $fromEnv = getenv($env);
        if ($fromEnv !== false && $fromEnv !== '') {
            return $fromEnv;
        }
        return (string) ($file[$key] ?? $default);
    };

    $config = [
        'gemini_api_key' => $pick('GEMINI_API_KEY', 'gemini_api_key'),
        // 既定は、サポートチャットで本番運用できている速いモデル。
        // gemini-flash-latest（考えてから答える型）は長い日本語の指示で25秒を超え、全員が失敗していた（2026-12-15 本番で確認）
        'gemini_model_free' => $pick('STELLISE_MODEL_FREE', 'tasks_model_free', 'gemini-3.5-flash-lite'),
        'gemini_model_premium' => $pick('STELLISE_MODEL_PREMIUM', 'tasks_model_premium', 'gemini-3.5-flash-lite'),
        // 1つ目のモデルが失敗・時間切れのときに使う。サポートチャットの設定（gemini_model）を流用する
        'gemini_model_fallback' => $pick('STELLISE_MODEL_FALLBACK', 'gemini_model', 'gemini-3.5-flash-lite'),
        'openweather_api_key' => $pick('OPENWEATHER_API_KEY', 'openweather_api_key'),
        'google_maps_api_key' => $pick('GOOGLE_MAPS_API_KEY', 'google_maps_api_key'),
        'firebase_project_id' => $pick('FIREBASE_PROJECT_ID', 'firebase_project_id'),
        'service_account_path' => $pick(
            'FIREBASE_SERVICE_ACCOUNT_PATH',
            'firebase_service_account_path',
            $outside . DIRECTORY_SEPARATOR . 'stellise-service-account.json'
        ),
        'data_dir' => $pick('STELLISE_DATA_DIR', 'data_dir', $outside . DIRECTORY_SEPARATOR . 'stellise-data'),
        // /stats を見るための合言葉。空なら /stats は常に 404
        'admin_token' => trim($pick('STELLISE_ADMIN_TOKEN', 'admin_token')),
        'bundle_id' => $pick('STELLISE_BUNDLE_ID', 'bundle_id', 'com.yuutokiwai.Stellise.dev'),
        // App Review と TestFlight はサンドボックス購入で動くので、既定で受け付ける
        'allow_sandbox' => $pick('STELLISE_ALLOW_SANDBOX', 'allow_sandbox', '1') !== '0',
    ];
    return $config;
}

function stellise_data_dir(): string
{
    $dir = stellise_config()['data_dir'];
    if (!is_dir($dir)) {
        @mkdir($dir, 0700, true);
    }
    return $dir;
}

/**
 * 外部APIを呼ぶ。戻り値は ['status' => int, 'body' => string, 'headers' => array]。
 * 通信自体に失敗したら status 0。
 */
function stellise_http(string $method, string $url, array $headers = [], ?string $body = null, int $timeout = 10): array
{
    if (isset($GLOBALS['stellise_http']) && is_callable($GLOBALS['stellise_http'])) {
        return ($GLOBALS['stellise_http'])($method, $url, $headers, $body, $timeout);
    }

    $responseHeaders = [];
    $curl = curl_init($url);
    curl_setopt_array($curl, [
        CURLOPT_CUSTOMREQUEST => $method,
        CURLOPT_RETURNTRANSFER => true,
        CURLOPT_CONNECTTIMEOUT => 5,
        CURLOPT_TIMEOUT => $timeout,
        CURLOPT_HTTPHEADER => $headers,
        CURLOPT_HEADERFUNCTION => static function ($curl, string $line) use (&$responseHeaders): int {
            $parts = explode(':', $line, 2);
            if (count($parts) === 2) {
                $responseHeaders[strtolower(trim($parts[0]))] = trim($parts[1]);
            }
            return strlen($line);
        },
    ]);
    if ($body !== null) {
        curl_setopt($curl, CURLOPT_POSTFIELDS, $body);
    }
    $raw = curl_exec($curl);
    $status = (int) curl_getinfo($curl, CURLINFO_RESPONSE_CODE);
    $errno = curl_errno($curl);
    curl_close($curl);

    if ($raw === false) {
        // URL のクエリには出発地などが入るので、ホスト名と cURL のエラー番号だけを残す
        $host = (string) parse_url($url, PHP_URL_HOST);
        error_log("Stellise HTTP {$method} {$host} failed: curl#{$errno}");
        return ['status' => 0, 'body' => '', 'headers' => []];
    }
    return ['status' => $status, 'body' => (string) $raw, 'headers' => $responseHeaders];
}

function stellise_http_json(string $method, string $url, array $headers = [], mixed $payload = null, int $timeout = 10): array
{
    $body = null;
    if ($payload !== null) {
        $body = json_encode($payload, JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES);
        $headers[] = 'Content-Type: application/json';
    }
    $response = stellise_http($method, $url, $headers, $body, $timeout);
    $decoded = json_decode($response['body'], true);
    return [
        'status' => $response['status'],
        'json' => is_array($decoded) ? $decoded : null,
        'headers' => $response['headers'],
    ];
}

function stellise_now(): int
{
    return isset($GLOBALS['stellise_now']) ? (int) $GLOBALS['stellise_now'] : time();
}

function stellise_today_tokyo(): string
{
    return (new DateTimeImmutable('@' . stellise_now()))
        ->setTimezone(new DateTimeZone('Asia/Tokyo'))
        ->format('Y-m-d');
}

function base64url_encode(string $data): string
{
    return rtrim(strtr(base64_encode($data), '+/', '-_'), '=');
}

function base64url_decode(string $data): string|false
{
    $padded = strtr($data, '-_', '+/');
    $padded .= str_repeat('=', (4 - strlen($padded) % 4) % 4);
    return base64_decode($padded, true);
}

/** 小さなファイルキャッシュ（公開鍵・アクセストークン用）。 */
function stellise_cache_get(string $name): mixed
{
    $file = stellise_data_dir() . DIRECTORY_SEPARATOR . 'cache-' . $name . '.json';
    if (!is_file($file)) {
        return null;
    }
    $data = json_decode((string) @file_get_contents($file), true);
    if (!is_array($data) || ($data['expires'] ?? 0) <= stellise_now()) {
        return null;
    }
    return $data['value'] ?? null;
}

function stellise_cache_set(string $name, mixed $value, int $ttl): void
{
    $file = stellise_data_dir() . DIRECTORY_SEPARATOR . 'cache-' . $name . '.json';
    $tmp = $file . '.' . bin2hex(random_bytes(4));
    if (@file_put_contents($tmp, json_encode(['expires' => stellise_now() + $ttl, 'value' => $value])) !== false) {
        @chmod($tmp, 0600);
        @rename($tmp, $file);
    }
}
