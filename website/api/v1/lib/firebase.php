<?php
declare(strict_types=1);

/**
 * Firebase を SDK なしで使う。
 *  - IDトークン検証：Google公開鍵で RS256 署名を確認（openssl 拡張のみ）
 *  - Firestore / Auth 管理：サービスアカウントで OAuth アクセストークンを取って REST を叩く
 *
 * さくらのレンタルサーバでは Composer と gRPC 拡張を前提にできないため、
 * 公式 Admin SDK ではなく REST と標準拡張だけで書いている（docs/decisions/0002）。
 */

const FIREBASE_CERTS_URL = 'https://www.googleapis.com/robot/v1/metadata/x509/securetoken@system.gserviceaccount.com';
const CLOCK_SKEW_SECONDS = 300;

/** @return array<string,string> kid => PEM証明書 */
function firebase_public_certs(): array
{
    $cached = stellise_cache_get('firebase-certs');
    if (is_array($cached) && $cached !== []) {
        return $cached;
    }
    $response = stellise_http('GET', FIREBASE_CERTS_URL, [], null, 5);
    $certs = json_decode($response['body'], true);
    if ($response['status'] !== 200 || !is_array($certs) || $certs === []) {
        return [];
    }
    // Google が Cache-Control: max-age で指定する期間だけ使い回す（鍵は定期的に入れ替わる）
    $ttl = 3600;
    if (preg_match('/max-age=(\d+)/', (string) ($response['headers']['cache-control'] ?? ''), $m)) {
        $ttl = max(60, (int) $m[1]);
    }
    stellise_cache_set('firebase-certs', $certs, $ttl);
    return $certs;
}

/** Authorization: Bearer <IDトークン> を検証し、UID を返す。不正なら null。 */
function firebase_verify_id_token(string $token): ?string
{
    $projectId = stellise_config()['firebase_project_id'];
    if ($projectId === '') {
        error_log('Stellise: firebase_project_id が未設定');
        return null;
    }
    $parts = explode('.', $token);
    if (count($parts) !== 3) {
        return null;
    }
    [$h64, $p64, $s64] = $parts;
    $header = json_decode((string) base64url_decode($h64), true);
    $payload = json_decode((string) base64url_decode($p64), true);
    $signature = base64url_decode($s64);
    if (!is_array($header) || !is_array($payload) || $signature === false) {
        return null;
    }
    if (($header['alg'] ?? '') !== 'RS256' || !is_string($header['kid'] ?? null)) {
        return null;
    }

    $certs = firebase_public_certs();
    $pem = $certs[$header['kid']] ?? null;
    if (!is_string($pem)) {
        return null;
    }
    $key = openssl_pkey_get_public($pem);
    if ($key === false || openssl_verify("{$h64}.{$p64}", $signature, $key, OPENSSL_ALGO_SHA256) !== 1) {
        return null;
    }

    // 署名が正しくても、別プロジェクト向けや期限切れのトークンは受け付けない
    $now = stellise_now();
    $sub = $payload['sub'] ?? null;
    $valid = ($payload['aud'] ?? null) === $projectId
        && ($payload['iss'] ?? null) === 'https://securetoken.google.com/' . $projectId
        && is_int($payload['exp'] ?? null) && $payload['exp'] > $now - CLOCK_SKEW_SECONDS
        && is_int($payload['iat'] ?? null) && $payload['iat'] <= $now + CLOCK_SKEW_SECONDS
        && is_int($payload['auth_time'] ?? null) && $payload['auth_time'] <= $now + CLOCK_SKEW_SECONDS
        && is_string($sub) && $sub !== '' && strlen($sub) <= 128;
    return $valid ? $sub : null;
}

function firebase_uid_from_request(ApiRequest $request): ?string
{
    $auth = $request->header('Authorization');
    if (!str_starts_with($auth, 'Bearer ')) {
        return null;
    }
    return firebase_verify_id_token(substr($auth, 7));
}

/** サービスアカウントの OAuth アクセストークン（1時間有効）。取れなければ null。 */
function google_access_token(): ?string
{
    $cached = stellise_cache_get('google-access-token');
    if (is_string($cached) && $cached !== '') {
        return $cached;
    }
    $path = stellise_config()['service_account_path'];
    $account = is_file($path) ? json_decode((string) file_get_contents($path), true) : null;
    if (!is_array($account) || empty($account['client_email']) || empty($account['private_key'])) {
        error_log('Stellise: サービスアカウントJSONを読めません: ' . $path);
        return null;
    }
    $tokenUri = (string) ($account['token_uri'] ?? 'https://oauth2.googleapis.com/token');
    $now = stellise_now();
    $header = base64url_encode(json_encode(['alg' => 'RS256', 'typ' => 'JWT']));
    $claims = base64url_encode(json_encode([
        'iss' => $account['client_email'],
        'scope' => 'https://www.googleapis.com/auth/cloud-platform',
        'aud' => $tokenUri,
        'iat' => $now,
        'exp' => $now + 3600,
    ]));
    $signature = '';
    if (!openssl_sign("{$header}.{$claims}", $signature, $account['private_key'], OPENSSL_ALGO_SHA256)) {
        error_log('Stellise: サービスアカウント鍵で署名できません');
        return null;
    }
    $assertion = "{$header}.{$claims}." . base64url_encode($signature);
    $response = stellise_http('POST', $tokenUri, ['Content-Type: application/x-www-form-urlencoded'], http_build_query([
        'grant_type' => 'urn:ietf:params:oauth:grant-type:jwt-bearer',
        'assertion' => $assertion,
    ]), 10);
    $data = json_decode($response['body'], true);
    if ($response['status'] !== 200 || !is_string($data['access_token'] ?? null)) {
        error_log('Stellise: アクセストークン取得失敗 status=' . $response['status']);
        return null;
    }
    $ttl = max(60, (int) ($data['expires_in'] ?? 3600) - 300);
    stellise_cache_set('google-access-token', $data['access_token'], $ttl);
    return $data['access_token'];
}

function firestore_base(): string
{
    return 'https://firestore.googleapis.com/v1/projects/'
        . rawurlencode(stellise_config()['firebase_project_id'])
        . '/databases/(default)/documents';
}

/** Firestore REST。失敗時は status 0 / json null。 */
function firestore_call(string $method, string $path, mixed $payload = null): array
{
    $token = google_access_token();
    if ($token === null) {
        return ['status' => 0, 'json' => null, 'headers' => []];
    }
    return stellise_http_json($method, firestore_base() . $path, ['Authorization: Bearer ' . $token], $payload);
}

/**
 * 課金状態は Firestore の users/{uid} だけを信頼する（クライアント申告は使わない）。
 * アプリが StoreKit で確認するたびに premiumCheckedAt を更新するので、
 * 2日以上確認がない true は解約後の古い値とみなして無効にする。
 */
function firebase_is_premium(string $uid): bool
{
    $doc = firestore_call('GET', '/users/' . rawurlencode($uid));
    if ($doc['status'] !== 200 || !is_array($doc['json'])) {
        return false;
    }
    $fields = $doc['json']['fields'] ?? [];
    if (($fields['isPremium']['booleanValue'] ?? false) !== true) {
        return false;
    }
    $checkedAt = $fields['premiumCheckedAt']['timestampValue'] ?? null;
    if (!is_string($checkedAt)) {
        return false;
    }
    try {
        $checked = new DateTimeImmutable($checkedAt);
    } catch (Exception) {
        return false;
    }
    return stellise_now() - $checked->getTimestamp() <= 2 * 86400;
}

/** users/{uid}（とサブコレクション sleep_logs）と旧 usage/{uid}、Auth ユーザーを消す。 */
function firebase_delete_user(string $uid): bool
{
    $projectId = stellise_config()['firebase_project_id'];
    $userPath = '/users/' . rawurlencode($uid);
    $prefix = 'projects/' . $projectId . '/databases/(default)/documents';

    // Firestore は親ドキュメントを消してもサブコレクションが残るので、先に列挙して消す
    $names = [];
    $pageToken = '';
    do {
        $query = '?pageSize=300&mask.fieldPaths=__name__' . ($pageToken !== '' ? '&pageToken=' . rawurlencode($pageToken) : '');
        $list = firestore_call('GET', $userPath . '/sleep_logs' . $query);
        if ($list['status'] !== 200) {
            return false;
        }
        foreach ($list['json']['documents'] ?? [] as $doc) {
            $names[] = $doc['name'];
        }
        $pageToken = (string) ($list['json']['nextPageToken'] ?? '');
    } while ($pageToken !== '');

    $names[] = $prefix . $userPath;
    $names[] = $prefix . '/usage/' . rawurlencode($uid);
    foreach (array_chunk($names, 450) as $chunk) {
        $writes = array_map(static fn (string $name): array => ['delete' => $name], $chunk);
        $commit = firestore_call('POST', ':commit', ['writes' => $writes]);
        if ($commit['status'] !== 200) {
            return false;
        }
    }

    $token = google_access_token();
    if ($token === null) {
        return false;
    }
    $auth = stellise_http_json(
        'POST',
        'https://identitytoolkit.googleapis.com/v1/projects/' . rawurlencode($projectId) . '/accounts:delete',
        ['Authorization: Bearer ' . $token],
        ['localId' => $uid]
    );
    // 再試行時に Auth 側がすでに無いのは成功扱い
    $message = (string) ($auth['json']['error']['message'] ?? '');
    return $auth['status'] === 200 || str_contains($message, 'USER_NOT_FOUND');
}
