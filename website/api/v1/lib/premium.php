<?php
declare(strict_types=1);

/**
 * Pro かどうかを決めるのはサーバーだけ（docs/decisions A-6）。
 *
 *  - 購入：アプリが送る StoreKit 2 の署名付きトランザクション（JWS）を、
 *    Apple の証明書チェーン（Apple Root CA - G3）と ES256 署名で検証してから記録する。
 *  - 3朝無料：初めて見たユーザーに、3日後の正午（日本時間）まで Pro を開放する。
 *
 * 以前はアプリ自身が Firestore の isPremium を書いていたため、改造すれば誰でも Pro になれた。
 */

const APPLE_ROOT_G3_SHA256 = '63343abfb89a6a03ebb57e9b3f5fa7be7c4f5c756f3017b3a8c488c3653e9179';
const APPLE_LEAF_OID = '1.2.840.113635.100.6.11.1';
const APPLE_INTERMEDIATE_OID = '1.2.840.113635.100.6.2.1';
const PRO_PRODUCT_IDS = ['com.yuutokiwai.Stellise.pro.monthly.v1', 'com.yuutokiwai.Stellise.pro.yearly.v1'];
const TRIAL_MORNINGS = 3;
const MAX_UIDS_PER_PURCHASE = 5; // 再インストールで匿名UIDが変わる分を許す。共有の乱用はここで止める

function premium_migrate(PDO $pdo): void
{
    $pdo->exec('CREATE TABLE IF NOT EXISTS entitlements (
        uid TEXT PRIMARY KEY,
        first_seen INTEGER NOT NULL,
        trial_ends INTEGER NOT NULL,
        purchase_expires INTEGER NOT NULL DEFAULT 0,
        product_id TEXT,
        updated INTEGER NOT NULL
    )');
    $pdo->exec('CREATE TABLE IF NOT EXISTS purchase_claims (
        original_tx TEXT NOT NULL,
        uid TEXT NOT NULL,
        PRIMARY KEY (original_tx, uid)
    )');
}

function premium_db(): ?PDO
{
    return quota_db(); // 表は quota_migrate() がまとめて作る
}

/** 3朝無料の終わり：初めて見た日（日本時間）の3日後の正午。夜に入れても朝に入れても3朝以上ある。 */
function trial_end_for(int $firstSeen): int
{
    $tokyo = new DateTimeZone('Asia/Tokyo');
    return (new DateTimeImmutable('@' . $firstSeen))->setTimezone($tokyo)
        ->setTime(12, 0)->modify('+' . TRIAL_MORNINGS . ' days')->getTimestamp();
}

/** trial_ends = 0 は送信元の上限で開始待ち。購入は妨げず、次回また枠を確認する。 */
function entitlement_row(string $uid): ?array
{
    $pdo = premium_db();
    if ($pdo === null || current_client_key() === false) {
        return null;
    }
    return quota_transaction($pdo, static function () use ($pdo, $uid): array {
        // 同じUIDの同時登録でも、枠を使うのは最初に体験を開始した1件だけ。
        $select = $pdo->prepare('SELECT * FROM entitlements WHERE uid = ?');
        $select->execute([$uid]);
        $row = $select->fetch(PDO::FETCH_ASSOC);
        if ($row !== false && (int) $row['trial_ends'] !== 0) {
            return $row; // 開始済み。期限後も再付与しない
        }
        $now = stellise_now();
        $start = ip_quota_consume('ip_new_trial', $pdo);
        if ($row === false) {
            $pdo->prepare('INSERT INTO entitlements (uid, first_seen, trial_ends, purchase_expires, updated) VALUES (?, ?, ?, 0, ?)')
                ->execute([$uid, $now, $start ? trial_end_for($now) : 0, $now]);
        } elseif ($start) {
            $pdo->prepare('UPDATE entitlements SET trial_ends = ?, updated = ? WHERE uid = ? AND trial_ends = 0')
                ->execute([trial_end_for($now), $now, $uid]);
        } else {
            return $row;
        }
        $select->execute([$uid]);
        return $select->fetch(PDO::FETCH_ASSOC);
    });
}

/** サーバー機能（執事モード・Google Maps 経路）を Pro として使えるか。 */
function premium_status(string $uid): ?array
{
    $row = entitlement_row($uid);
    $now = stellise_now();
    if ($row === null) {
        return null;
    }
    $purchase = (int) $row['purchase_expires'];
    $trial = (int) $row['trial_ends'];
    $source = $purchase > $now ? 'purchase' : ($trial > $now ? 'trial' : null);
    return [
        'premium' => $source !== null,
        'source' => $source,
        'trial_ends' => $trial > 0 ? $trial : null,
        'purchase_expires' => $purchase > 0 ? $purchase : null,
    ];
}

function is_premium(string $uid): bool
{
    return premium_status($uid)['premium'] ?? false;
}

// ---------- Apple の署名付きトランザクション（JWS）の検証 ----------

function der_to_pem(string $der): string
{
    return "-----BEGIN CERTIFICATE-----\n" . chunk_split(base64_encode($der), 64, "\n") . "-----END CERTIFICATE-----\n";
}

/** JWS の ES256 署名（r||s 各32バイト）を、openssl_verify が読める DER に直す。 */
function es256_raw_to_der(string $raw): ?string
{
    if (strlen($raw) !== 64) {
        return null;
    }
    $int = static function (string $bytes): string {
        $bytes = ltrim($bytes, "\x00");
        if ($bytes === '' || ord($bytes[0]) > 0x7f) {
            $bytes = "\x00" . $bytes; // 先頭ビットが立つと負数になるので 0 を足す
        }
        return "\x02" . chr(strlen($bytes)) . $bytes;
    };
    $body = $int(substr($raw, 0, 32)) . $int(substr($raw, 32));
    return "\x30" . chr(strlen($body)) . $body;
}

function cert_has_oid(array $parsed, string $oid): bool
{
    return array_key_exists($oid, $parsed['extensions'] ?? []);
}

/**
 * Apple が署名した JWS を検証し、ペイロードを返す。不正なら null。
 * ルートは同梱の Apple Root CA - G3（指紋で固定）。テストでは $GLOBALS['stellise_apple_root'] で差し替える。
 */
function apple_verify_jws(string $jws): ?array
{
    $parts = explode('.', $jws);
    if (count($parts) !== 3 || strlen($jws) > 20000) {
        return null;
    }
    [$h64, $p64, $s64] = $parts;
    $header = json_decode((string) base64url_decode($h64), true);
    $payload = json_decode((string) base64url_decode($p64), true);
    $signature = base64url_decode($s64);
    if (!is_array($header) || !is_array($payload) || $signature === false || ($header['alg'] ?? '') !== 'ES256') {
        return null;
    }
    $x5c = $header['x5c'] ?? null;
    if (!is_array($x5c) || count($x5c) !== 3) {
        return null;
    }
    $ders = array_map(static fn ($c) => is_string($c) ? base64_decode($c, true) : false, $x5c);
    if (in_array(false, $ders, true)) {
        return null;
    }
    [$leafDer, $interDer, $rootDer] = $ders;

    // ルートは「送られてきたもの」ではなく、こちらが持っている Apple のルートと一致するものだけ信じる
    $rootPem = $GLOBALS['stellise_apple_root'] ?? (string) file_get_contents(__DIR__ . '/AppleRootCA-G3.pem');
    $expectedFingerprint = isset($GLOBALS['stellise_apple_root'])
        ? openssl_x509_fingerprint($rootPem, 'sha256')
        : APPLE_ROOT_G3_SHA256;
    if (!hash_equals((string) $expectedFingerprint, hash('sha256', $rootDer))) {
        return null;
    }
    $leafPem = der_to_pem($leafDer);
    $interPem = der_to_pem($interDer);
    if (openssl_x509_verify($interPem, $rootPem) !== 1 || openssl_x509_verify($leafPem, $interPem) !== 1) {
        return null;
    }
    $leaf = openssl_x509_parse($leafPem);
    $inter = openssl_x509_parse($interPem);
    if (!is_array($leaf) || !is_array($inter)
        || !cert_has_oid($leaf, APPLE_LEAF_OID) || !cert_has_oid($inter, APPLE_INTERMEDIATE_OID)) {
        return null;
    }
    // 証明書は「署名した時点」で有効だったかを見る（古い購入の再送でも検証できるように）
    $signedAt = intdiv((int) ($payload['signedDate'] ?? 0), 1000);
    foreach ([$leaf, $inter] as $cert) {
        if ($signedAt < (int) $cert['validFrom_time_t'] || $signedAt > (int) $cert['validTo_time_t']) {
            return null;
        }
    }
    $der = es256_raw_to_der($signature);
    $key = openssl_pkey_get_public($leafPem);
    if ($der === null || $key === false || openssl_verify("{$h64}.{$p64}", $der, $key, OPENSSL_ALGO_SHA256) !== 1) {
        return null;
    }
    return $payload;
}

/** 検証済みペイロードが、今有効な Stellise Pro の購入か。有効なら期限（UNIX秒）。 */
function pro_expiry_from_transaction(array $tx): ?int
{
    $config = stellise_config();
    $environments = $config['allow_sandbox'] ? ['Production', 'Sandbox'] : ['Production'];
    $expires = intdiv((int) ($tx['expiresDate'] ?? 0), 1000);
    $ok = ($tx['bundleId'] ?? null) === $config['bundle_id']
        && in_array($tx['productId'] ?? null, PRO_PRODUCT_IDS, true)
        && in_array($tx['environment'] ?? null, $environments, true)
        && !isset($tx['revocationDate'])
        && is_string($tx['originalTransactionId'] ?? null)
        && $expires > stellise_now();
    return $ok ? $expires : null;
}

/** 1つの購入を使い回せるUIDの数を制限する。 */
function claim_purchase(PDO $pdo, string $originalTx, string $uid): bool
{
    $pdo->prepare('INSERT OR IGNORE INTO purchase_claims (original_tx, uid) VALUES (?, ?)')->execute([$originalTx, $uid]);
    $count = $pdo->prepare('SELECT COUNT(*) FROM purchase_claims WHERE original_tx = ?');
    $count->execute([$originalTx]);
    if ((int) $count->fetchColumn() <= MAX_UIDS_PER_PURCHASE) {
        return true;
    }
    $pdo->prepare('DELETE FROM purchase_claims WHERE original_tx = ? AND uid = ?')->execute([$originalTx, $uid]);
    error_log('Stellise: 1つの購入に紐づくUIDが上限を超えた');
    return false;
}

// --- POST /sync_entitlement：起動時・購入後・復元後にアプリが呼ぶ ---
function api_sync_entitlement(ApiRequest $request, string $uid): ApiResponse
{
    if (strlen($request->body) > MAX_BODY_BYTES) {
        return ApiResponse::error(413, 'Payload Too Large');
    }
    $data = $request->body === '' ? [] : json_decode($request->body, true);
    if (!is_array($data)) {
        return ApiResponse::error(400, 'Invalid payload');
    }
    $pdo = premium_db();
    if ($pdo === null || entitlement_row($uid) === null) {
        return ApiResponse::error(503, 'Server Unavailable');
    }

    // signed_transactions を送ってきたら、それが StoreKit の「今の権利」のすべて。
    // 空なら購入なし（解約・返金後）として扱う。減らす方向は本人にしか影響しないので信じてよい。
    if (array_key_exists('signed_transactions', $data)) {
        $list = $data['signed_transactions'];
        if (!is_array($list) || !array_is_list($list) || count($list) > 10) {
            return ApiResponse::error(400, 'Invalid payload');
        }
        $best = 0;
        $product = null;
        foreach ($list as $jws) {
            $tx = is_string($jws) ? apple_verify_jws($jws) : null;
            $expires = $tx === null ? null : pro_expiry_from_transaction($tx);
            if ($expires === null || !claim_purchase($pdo, (string) $tx['originalTransactionId'], $uid)) {
                continue;
            }
            if ($expires > $best) {
                $best = $expires;
                $product = (string) $tx['productId'];
            }
        }
        $pdo->prepare('UPDATE entitlements SET purchase_expires = ?, product_id = ?, updated = ? WHERE uid = ?')
            ->execute([$best, $product, stellise_now(), $uid]);
    }

    $status = premium_status($uid);
    if ($status === null) {
        return ApiResponse::error(503, 'Server Unavailable');
    }
    $now = stellise_now();
    $iso = static fn (?int $t): ?string => $t === null ? null : gmdate('Y-m-d\TH:i:s\Z', $t);
    return ApiResponse::json(200, [
        'premium' => $status['premium'],
        'source' => $status['source'],
        'trial_active' => $status['trial_ends'] !== null && $status['trial_ends'] > $now,
        'trial_ends_at' => $iso($status['trial_ends']),
        'purchase_expires_at' => $iso($status['purchase_expires']),
    ]);
}

function premium_forget(string $uid): void
{
    $pdo = premium_db();
    $pdo?->prepare('DELETE FROM entitlements WHERE uid = ?')->execute([$uid]);
    // 購入との紐付けは消さずに、UIDだけ元に戻せない形に置き換える。
    // 消すと「削除→作り直し」で1つの購入を何人でも使い回せてしまう（MAX_UIDS_PER_PURCHASE の抜け道）
    $pdo?->prepare('UPDATE OR IGNORE purchase_claims SET uid = ? WHERE uid = ?')
        ->execute(['deleted:' . substr(hash('sha256', $uid), 0, 32), $uid]);
}
