import Foundation
import StoreKit
import FirebaseAuth
import Combine

/// アプリ用APIの場所。2026-12 に PythonAnywhere からさくらへ移した（docs/decisions A-1）
enum StelliseAPI {
    static let baseURL = "https://stellise-app.com/api/v1"

    static func authorizedRequest(path: String, method: String = "GET") async -> URLRequest? {
        guard let url = URL(string: baseURL + path) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 20
        if let token = try? await Auth.auth().currentUser?.getIDToken() {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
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
    /// 画面で Pro 機能を開けてよいか（購入済み・3朝無料の体験中・デバッグ強制ON）
    @Published private(set) var isPremium: Bool = false
    /// App Store で実際に購入しているか（購入ボタンを出すかの判定に使う）
    @Published private(set) var isPurchased: Bool = false
    /// 3朝無料の終わり（サーバーが決める）。まだ一度もサーバーに繋がっていなければ nil
    @Published private(set) var trialEndsAt: Date? = nil
    /// 3朝無料が終わった直後に、1度だけ Pro の案内を出す
    @Published var showTrialEndedOffer: Bool = false
    /// サーバーの判定（"purchase" / "trial" / nil=無料）。デバッグ欄で、購入がサーバーで検証できたかを見るために使う
    @Published private(set) var serverSource: String? = nil
    /// サーバーと最後に同期できた時刻（nil は一度も繋がっていない）
    @Published private(set) var lastServerSync: Date? = nil
    @Published var products: [Product] = []
    
    // デバッグ用フラグ
    @Published var isDebugModeEnabled: Bool = false

    var isOnTrial: Bool {
        guard let end = trialEndsAt else { return false }
        return !isPurchased && end > Date()
    }

    private static let trialEndOfferShownKey = "trialEndOfferShown"
    private var serverPremium = false
    private weak var appState: AppState?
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
        guard let session = state.consentSession else {
            serverPremium = false
            serverSource = nil
            lastServerSync = nil
            trialEndsAt = nil
            showTrialEndedOffer = false
            isPremium = isPurchased || isDebugModeEnabled
            return
        }
        authListener = Auth.auth().addStateDidChangeListener { [weak self] _, user in
            guard user != nil else { return }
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
        let session = appState?.consentSession
        do {
            let result = try await product.purchase()
            switch result {
            case .success(let verification):
                let transaction = try checkVerified(verification)
                await transaction.finish()
                await updateStatus()
                if let session, appState?.consentSession == session { EventTracker.shared.track(.purchased) }
                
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
        guard let session = appState?.consentSession else { return }
        var purchased = false
        var signedTransactions: [String] = []

        // 1. StoreKit 2 で現在の有効なサブスクリプションを確認
        for await result in Transaction.currentEntitlements {
            do {
                let transaction = try checkVerified(result)
                if transaction.productType == .autoRenewable || transaction.productType == .nonRenewable {
                    purchased = true
                    // サーバーで Apple の署名を検証してもらうため、署名付きの原本（JWS）を送る
                    signedTransactions.append(result.jwsRepresentation)
                }
            } catch {
                debugLog("❌ 無効なトランザクションをスキップしました")
            }
        }
        guard appState?.consentSession == session else { return }
        self.isPurchased = purchased

        // 2. サーバーと同期する（購入の検証と、3朝無料の残り）。
        //    以前はアプリが Firestore の isPremium を直接書いていたが、改造で Pro になれたので廃止した。
        await syncWithServer(signedTransactions: signedTransactions, session: session)
        guard appState?.consentSession == session else { return }

        if isDebugModeEnabled {
            debugLog("🔧 Debug Mode: 画面上の Pro 機能を強制的にONにします（サーバー機能は3朝無料かサンドボックス購入で確認する）")
        }
        self.isPremium = purchased || serverPremium || isDebugModeEnabled
        debugLog("👑 プレミアム状態: 購入=\(purchased) サーバー=\(serverPremium) 体験中=\(isOnTrial)")
    }

    private struct EntitlementResponse: Decodable {
        let premium: Bool
        let source: String?
        let trial_active: Bool
        let trial_ends_at: String?
    }

    private func syncWithServer(signedTransactions: [String], session: UUID) async {
        guard appState?.consentSession == session,
              let uid = Auth.auth().currentUser?.uid,
              var request = await StelliseAPI.authorizedRequest(path: "/sync_entitlement", method: "POST"),
              appState?.consentSession == session, Auth.auth().currentUser?.uid == uid,
              let body = try? JSONEncoder().encode(["signed_transactions": signedTransactions]) else { return }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard appState?.consentSession == session, Auth.auth().currentUser?.uid == uid,
                  (response as? HTTPURLResponse)?.statusCode == 200 else { return }
            let result = try JSONDecoder().decode(EntitlementResponse.self, from: data)
            serverPremium = result.premium
            serverSource = result.source
            lastServerSync = Date()
            trialEndsAt = result.trial_ends_at.flatMap { ISO8601DateFormatter().date(from: $0) }

            // 3朝無料が終わり、まだ買っていない人に、1度だけ Pro の案内を出す
            let defaults = UserDefaults.standard
            if !result.trial_active, trialEndsAt != nil, !isPurchased,
               !defaults.bool(forKey: Self.trialEndOfferShownKey) {
                defaults.set(true, forKey: Self.trialEndOfferShownKey)
                showTrialEndedOffer = true
            }
        } catch {
            // 通信できないときは前回の結果のまま（体験中の人が圏外で急に無料にならないように）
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
