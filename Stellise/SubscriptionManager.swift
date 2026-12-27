import Foundation
import StoreKit
import FirebaseAuth
import Combine

/// アプリ用APIの場所。2026-12 に PythonAnywhere からさくらへ移した（docs/decisions A-1）
enum StelliseAPI {
    static let baseURL = "https://stellise-app.com/api/v1"

    static func authorizedRequest(path: String, method: String = "GET", for uid: String) async -> URLRequest? {
        guard !uid.isEmpty, let url = URL(string: baseURL + path),
              let user = Auth.auth().currentUser, user.uid == uid,
              let token = try? await user.getIDToken(), !token.isEmpty,
              Auth.auth().currentUser?.uid == uid else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 20
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }
}

enum ProductID: String, CaseIterable {
    // ★ App Store Connectで登録する製品ID（プロダクトID）と完全に一致させること
    case proMonthly = "com.yuutokiwai.Stellise.pro.monthly.v1"
    case proYearly  = "com.yuutokiwai.Stellise.pro.yearly.v1"
}

/// Pro かどうかは「StoreKit で買っている」か「サーバーが3朝無料を認めている」か。
/// サーバー機能（執事モード・Google Maps 経路）はサーバー側の記録だけで判定される（docs/decisions A-6）。
@MainActor
class SubscriptionManager: ObservableObject {
    private struct Access {
        let uid: String
        let session: UUID
        var storeExpiresAt: Date?
        var server: EntitlementResponse?
        var lastSync: Date?
    }

    @Published private var access: Access?
    private var currentAccess: Access? {
        guard let access, access.session == appState?.consentSession,
              access.uid == Auth.auth().currentUser?.uid else { return nil }
        return access
    }

    // 通信失敗時も、前回の判定ではなく、現在の利用者と期限から毎回決める。
    var isPremium: Bool { isPurchased || serverSource != nil || isDebugModeEnabled }
    var isPurchased: Bool { (currentAccess?.storeExpiresAt ?? .distantPast) > Date() }
    var trialEndsAt: Date? { currentAccess?.server?.trial_ends_at }
    var lastServerSync: Date? { currentAccess?.lastSync }
    var serverSource: String? {
        guard let server = currentAccess?.server, server.premium else { return nil }
        switch server.source {
        case "purchase" where (server.purchase_expires_at ?? .distantPast) > Date(): return "purchase"
        case "trial" where server.trial_active && (server.trial_ends_at ?? .distantPast) > Date(): return "trial"
        default: return nil
        }
    }

    /// 3朝無料が終わった直後に、1度だけ Pro の案内を出す
    @Published var showTrialEndedOffer: Bool = false
    @Published var products: [Product] = []
    
    // デバッグ用フラグ
    @Published var isDebugModeEnabled: Bool = false

    var isOnTrial: Bool { !isPurchased && serverSource == "trial" }

    private static let trialEndOfferShownKey = "trialEndOfferShown"
    private weak var appState: AppState?
    private var revision: UInt64 = 0
    private var expiryTask: Task<Void, Never>?
    private var authListener: AuthStateDidChangeListenerHandle?
    
    // バックグラウンドでの課金状態監視用タスク
    private var updateListenerTask: Task<Void, Never>? = nil
    
    init() {
        // ★ 審査通過の絶対条件: アプリ起動時からバックグラウンドでトランザクションを監視する
        updateListenerTask = listenForTransactions()
    }

    // StoreKit の監視は起動時から続け、匿名認証・サーバー同期は同意後にだけ開始する。
    func consentChanged(_ state: AppState) {
        appState = state
        if let authListener { Auth.auth().removeStateDidChangeListener(authListener) }
        authListener = nil
        let session = state.consentSession
        if session == nil || access?.session != session {
            revision &+= 1
            expiryTask?.cancel()
            access = nil
            showTrialEndedOffer = false
        }
        guard let session else { return }
        authListener = Auth.auth().addStateDidChangeListener { [weak self] _, _ in
            // サインアウト時も古い権利と同期中の応答を無効にする。
            Task { @MainActor in
                guard let self, self.appState?.consentSession == session else { return }
                await self.updateStatus()
            }
        }
        if Auth.auth().currentUser == nil {
            Auth.auth().signInAnonymously { _, error in
                if error != nil { debugLog("匿名サインイン失敗") }
            }
        }
        Task {
            guard state.consentSession == session else { return }
            await loadProducts()
            guard state.consentSession == session else { return }
            await updateStatus()
        }
    }
    
    deinit {
        updateListenerTask?.cancel()
        expiryTask?.cancel()
        if let authListener { Auth.auth().removeStateDidChangeListener(authListener) }
    }
    
    // ==========================================
    // MARK: - トランザクション監視 (プロモコード対応の要)
    // ==========================================
    
    /// アプリ外（App Storeや設定アプリ）でプロモコードが使われたり、
    /// サブスクが更新・解約されたりした時の変更をリアルタイムに受け取る
    private func listenForTransactions() -> Task<Void, Never> {
        return Task.detached {
            for await result in Transaction.updates {
                do {
                    let transaction = try self.checkVerified(result)
                    // トランザクションを完了させる (これをしないと未処理として残り続ける)
                    await transaction.finish()
                    // 状態を最新に更新
                    await self.updateStatus()
                } catch {
                    await MainActor.run {
                        debugLog("❌ トランザクションの検証に失敗しました")
                    }
                }
            }
        }
    }
    
    // ==========================================
    // MARK: - 商品取得と購入処理
    // ==========================================
    
    /// App Storeから商品情報(価格など)を取得する
    func loadProducts() async {
        do {
            self.products = try await Product.products(for: ProductID.allCases.map { $0.rawValue })
        } catch {
            debugLog("❌ StoreKit 読み込みエラー: \(error)")
        }
    }
    
    /// ユーザーが購入ボタンを押した時の処理
    func purchase(_ product: Product) async {
        guard let session = appState?.consentSession else { return }
        let uid = Auth.auth().currentUser?.uid
        do {
            let result = try await product.purchase()
            switch result {
            case .success(let verification):
                let transaction = try checkVerified(verification)
                await transaction.finish()
                guard appState?.consentSession == session, Auth.auth().currentUser?.uid == uid else { return }
                await updateStatus()
                if appState?.consentSession == session, Auth.auth().currentUser?.uid == uid {
                    EventTracker.shared.track(.purchased)
                }
                
            case .userCancelled, .pending:
                debugLog("購入がキャンセルされたか、保留中です")
                break
            @unknown default:
                break
            }
        } catch {
            debugLog("❌ 購入処理中にエラー発生: \(error)")
        }
    }
    
    // ==========================================
    // MARK: - ステータス確認と復元
    // ==========================================
    
    /// 現在プレミアムプランが有効かどうかを確認する
    func updateStatus() async {
        guard let session = appState?.consentSession, !Task.isCancelled else { return }
        revision &+= 1
        let started = revision
        let uid = Auth.auth().currentUser?.uid
        if access?.uid != uid || access?.session != session {
            expiryTask?.cancel()
            access = uid.map { Access(uid: $0, session: session) }
            showTrialEndedOffer = false
        }
        guard let uid else { return }
        var storeExpiry: Date?
        var signedTransactions: [String] = []
        var complete = true

        // 1. StoreKit 2 で現在の有効なサブスクリプションを確認
        for await result in Transaction.currentEntitlements {
            do {
                let transaction = try checkVerified(result)
                guard ProductID(rawValue: transaction.productID) != nil,
                      transaction.productType == .autoRenewable || transaction.productType == .nonRenewable,
                      transaction.revocationDate == nil, !transaction.isUpgraded else { continue }
                guard let end = transaction.expirationDate else {
                    complete = false
                    continue
                }
                // 端末の時計が進んでいても購入なしとは送らず、サーバーでも期限を照合する。
                signedTransactions.append(result.jwsRepresentation)
                if end > Date() {
                    storeExpiry = max(storeExpiry ?? end, end)
                }
            } catch {
                complete = false
                debugLog("❌ 無効なトランザクションをスキップしました")
            }
        }
        guard isCurrent(started) else { return }
        access?.storeExpiresAt = storeExpiry
        scheduleExpiry()

        // 2. サーバーと同期する（購入の検証と、3朝無料の残り）。
        //    以前はアプリが Firestore の isPremium を直接書いていたが、改造で Pro になれたので廃止した。
        // 検証できなかった場合は読み取りだけ。空配列（購入なし）とは区別する。
        await syncWithServer(signedTransactions: complete ? signedTransactions : nil, uid: uid, started: started)
    }

    private func isCurrent(_ started: UInt64) -> Bool {
        !Task.isCancelled && revision == started && currentAccess != nil
    }

    // 画面を開きっぱなしでも期限をまたいだ時点で表示を更新する。再同期や通信は不要。
    private func scheduleExpiry() {
        expiryTask?.cancel()
        let now = Date()
        let dates = [access?.storeExpiresAt, access?.server?.purchase_expires_at, access?.server?.trial_ends_at]
        guard let next = dates.compactMap({ $0 }).filter({ $0 > now }).min() else { return }
        expiryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(next.timeIntervalSince(Date()))) } catch { return }
            guard !Task.isCancelled else { return }
            self?.objectWillChange.send()
            self?.scheduleExpiry()
        }
    }

    private struct EntitlementResponse: Decodable {
        let premium: Bool
        let source: String?
        let trial_active: Bool
        let trial_ends_at: Date?
        let purchase_expires_at: Date?
    }

    private func syncWithServer(signedTransactions: [String]?, uid: String, started: UInt64) async {
        let payload = signedTransactions.map { ["signed_transactions": $0] } ?? [:]
        guard var request = await StelliseAPI.authorizedRequest(path: "/sync_entitlement", method: "POST", for: uid),
              isCurrent(started), let body = try? JSONEncoder().encode(payload) else { return }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200, isCurrent(started) else { return }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let result = try decoder.decode(EntitlementResponse.self, from: data)
            access?.server = result
            access?.lastSync = Date()
            scheduleExpiry()

            // 3朝無料が終わり、まだ買っていない人に、1度だけ Pro の案内を出す
            let defaults = UserDefaults.standard
            if !result.trial_active, let trialEndsAt, trialEndsAt <= Date(), !isPurchased, !result.premium,
               !defaults.bool(forKey: Self.trialEndOfferShownKey) {
                defaults.set(true, forKey: Self.trialEndOfferShownKey)
                showTrialEndedOffer = true
            }
        } catch {
            // 同じ利用者の確認済みの期限だけを残す。
            debugLog("⚠️ 課金状態の同期に失敗: \(error.localizedDescription)")
        }
    }
    
    /// 機種変更時などの「購入の復元」処理
    func restore() async {
        do {
            // AppStore.sync() は強制的にApp Storeと通信し、レシート情報を最新にする(iOS 15+)
            try await AppStore.sync()
            await updateStatus()
            debugLog("✅ 購入の復元が完了しました")
        } catch {
            debugLog("❌ 購入の復元に失敗: \(error)")
        }
    }
    
    // ==========================================
    // MARK: - ヘルパー関数
    // ==========================================
    
    /// トランザクションがAppleによって暗号的に署名・検証されているかチェックする
    nonisolated private func checkVerified<T>(_ result: VerificationResult<T>) throws -> T {
        switch result {
        case .unverified(_, let error):
            // 脱獄端末や不正なレシートによる偽造を防ぐ
            throw error
        case .verified(let safe):
            return safe
        }
    }
}
