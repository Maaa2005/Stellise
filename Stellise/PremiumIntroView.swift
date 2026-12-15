//
//  PremiumIntroView.swift
//  Stellise
//
//  Created by yuu on 2026/03/21.
//

import SwiftUI
import StoreKit

struct PremiumIntroView: View {
    /// どこから開かれたか。オンボーディングでは「3朝無料で始める」、体験終了後は「無料プランで続ける」になる
    enum Context { case onboarding, trialEnded, upgrade }
    var context: Context = .upgrade

    @EnvironmentObject var appState: AppState
    @EnvironmentObject var subscriptionManager: SubscriptionManager
    @Environment(\.dismiss) private var dismiss
    
    // EULAとプライバシーポリシーのURL
    let eulaURL = URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!
    let privacyURL = URL(string: "https://stellise-app.com/privacy.html")!
    
    var body: some View {
        // 文言を省略しない代わりに、小さい画面では縦にスクロールできるようにする（大きい画面では今まで通り中央に配置）
        GeometryReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                content
                    .frame(minHeight: proxy.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .onAppear {
            EventTracker.shared.track(context == .trialEnded ? .trialEndOfferShown : .paywallViewed)
        }
    }

    private var content: some View {
        VStack(spacing: 20) {
            Spacer()
            
            Image(systemName: "crown.fill")
                .font(.system(size: 80))
                .foregroundStyle(.yellow)
            
            Text("Stellise Pro")
                .font(.largeTitle).bold()

            if let headline {
                Text(headline)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    // 縦に詰まると1行に省略されてしまうので、必ず全文を表示する
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal)
            }
            
            VStack(alignment: .leading, spacing: 15) {
                FeatureRow(icon: "sparkles", text: "AIによる執事モードのタスク提案")
                FeatureRow(icon: "car.fill", text: "リアルタイム交通状況の自動監視")
                FeatureRow(icon: "moon.zzz.fill", text: "すべての睡眠環境音の解放")
            }
            .padding()

            Spacer()
            
            // プレミアム購入ボタン（年額を上・強調、月額を下に表示）
            if !subscriptionManager.products.isEmpty {
                VStack(spacing: 10) {
                    ForEach(sortedPlans, id: \.id) { product in
                        Button(action: {
                            Task {
                                // 1. 購入処理を実行
                                await subscriptionManager.purchase(product)

                                // 2. 実際に購入できていれば次へ（3朝無料の体験中も isPremium は true なので isPurchased で見る）
                                if subscriptionManager.isPurchased {
                                    await leave()
                                }
                            }
                        }) {
                            VStack(spacing: 2) {
                                Text(planTitle(for: product))
                                    .fontWeight(.bold)
                                // App Store Connect で無料トライアルを設定すると自動表示される
                                if let intro = product.subscription?.introductoryOffer,
                                   intro.paymentMode == .freeTrial {
                                    Text("\(periodText(intro.period))無料トライアル付き")
                                        .font(.caption2)
                                }
                            }
                            .frame(width: 300, height: 54)
                            .background(isYearly(product) ? Color.appAccent : Color(.systemGray5))
                            .foregroundStyle(isYearly(product) ? .white : .primary)
                            .cornerRadius(12)
                        }
                    }
                }

                // ★追加: サブスクリプションの必須説明文（小さく表示）
                Text(legalText())
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    // 価格・期間・自動更新の説明は全文が見えないと審査で差し戻される（ガイドライン 3.1.2）
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal)
            }

            // 無料で始める／閉じるボタン
            Button(action: {
                Task { await leave() }
            }) {
                Text(skipLabel)
                    .font(context == .onboarding ? .callout.bold() : .callout)
                    .foregroundStyle(context == .onboarding ? Color.appAccent : .secondary)
            }

            // 機種変更ユーザー向けの復元導線（審査ガイドライン3.1.1でも必須）
            Button(action: {
                Task { await subscriptionManager.restore() }
            }) {
                Text("購入を復元")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .underline()
            }
            .padding(.top, 2)

            // ★追加: 規約へのリンク群
            HStack(spacing: 15) {
                Link("利用規約(EULA)", destination: eulaURL)
                    .font(.caption)
                    .foregroundColor(.appAccent)

                Text("|").font(.caption).foregroundColor(.secondary)

                Link("プライバシーポリシー", destination: privacyURL)
                    .font(.caption)
                    .foregroundColor(.appAccent)
            }
            .padding(.bottom, 10)
        }
        .padding()
        // ※権限リクエストはここでは出さない。ペイウォールの上に権限ダイアログが被さると
        //   購入率・許可率の両方が下がるため、位置情報はオンボーディング完了時に要求する。
    }

    // MARK: - 開かれた場所ごとの文言

    private var headline: String? {
        switch context {
        case .onboarding:
            return "最初の3朝は、Proのすべての機能を無料でお試しいただけます。\n支払い情報の入力は不要で、自動で課金されることはありません。"
        case .trialEnded:
            return "3朝の無料体験が終わりました。\n天気や睡眠に合わせた朝の段取りを、明日からも続けませんか？"
        case .upgrade:
            return nil
        }
    }

    private var skipLabel: String {
        switch context {
        case .onboarding: return "まずは3朝、無料で試す"
        case .trialEnded: return "無料プランで続ける"
        case .upgrade: return "閉じる"
        }
    }

    private func leave() async {
        if context == .onboarding {
            await appState.finishOnboarding(didLinkCalendar: appState.userData.calendarLinked)
        } else {
            dismiss()
        }
    }

    // MARK: - プラン表示・法定表記（月額/年額・Introductory Offer 対応）

    /// 年額を先頭にして表示（お得なプランを推す）
    private var sortedPlans: [Product] {
        subscriptionManager.products.sorted { isYearly($0) && !isYearly($1) }
    }

    private func isYearly(_ product: Product) -> Bool {
        product.subscription?.subscriptionPeriod.unit == .year
    }

    private func planTitle(for product: Product) -> String {
        if isYearly(product) {
            return "年額 \(product.displayPrice)\(yearlySavingsText)"
        }
        return "月額 \(product.displayPrice)"
    }

    /// 「月額×12」と比べた年額プランの割引率（例: "（22%お得）"）
    private var yearlySavingsText: String {
        guard let monthly = subscriptionManager.products.first(where: { $0.subscription?.subscriptionPeriod.unit == .month }),
              let yearly = subscriptionManager.products.first(where: { isYearly($0) }) else { return "" }
        let fullYear = monthly.price * 12
        guard fullYear > 0 else { return "" }
        let percent = Int(truncating: NSDecimalNumber(decimal: (fullYear - yearly.price) / fullYear * 100))
        return percent > 0 ? "（\(percent)%お得）" : ""
    }

    private func legalText() -> String {
        var lines = ["プラン名称: Stellise Pro"]
        let priceParts = sortedPlans.map { p -> String in
            isYearly(p) ? "年額プラン \(p.displayPrice) / 年" : "月額プラン \(p.displayPrice) / 月"
        }
        if !priceParts.isEmpty {
            lines.append(priceParts.joined(separator: "・"))
        }
        if let trial = sortedPlans.compactMap({ $0.subscription?.introductoryOffer }).first(where: { $0.paymentMode == .freeTrial }) {
            lines.append("無料トライアル終了後、選択したプランの価格で自動更新されます。（トライアル期間: \(periodText(trial.period))）")
        }
        lines.append("お支払いはiTunesアカウントに請求されます。期間終了の24時間前までに解約しない限り自動更新されます。")
        return lines.joined(separator: "\n")
    }

    private func periodText(_ period: Product.SubscriptionPeriod) -> String {
        switch period.unit {
        case .day:   return "\(period.value)日間"
        case .week:  return "\(period.value * 7)日間"
        case .month: return "\(period.value)か月間"
        case .year:  return "\(period.value)年間"
        @unknown default: return ""
        }
    }
}

struct FeatureRow: View {
    let icon: String
    let text: String
    var body: some View {
        HStack {
            Image(systemName: icon).foregroundStyle(.appAccent).frame(width: 30)
            Text(text).font(.subheadline)
        }
    }
}
