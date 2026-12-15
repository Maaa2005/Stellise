//
//  MorningChallenge.swift
//  Stellise
//
//  「7日チャレンジ」：朝のタスクをすべて終えた朝に印をつけ、7つそろったらお祝いする。
//  - 連続でなくてよい。朝が弱い人は1日つまずくと続けるのをやめやすいので、
//    「途切れたら0から」にはしない（docs/decisions C-12）
//  - 記録は端末の中だけ（UserDefaults）。サーバーには日付ごとの「印がついた」「完走した」の匿名イベントだけ送る
//

import SwiftUI
import Combine

@MainActor
final class MorningChallenge: ObservableObject {
    static let shared = MorningChallenge()
    static let goal = 7

    /// 印がついた朝（yyyy-MM-dd、端末の暦）。古い順
    @Published private(set) var marks: [String]
    /// 7つそろった日。もう一度挑戦するまで残す
    @Published private(set) var completedDay: String?
    /// 完走のお祝いをまだ見ていない
    @Published var shouldCelebrate: Bool

    private let marksKey = "morningChallengeMarks"
    private let completedKey = "morningChallengeCompletedDay"
    private let celebrateKey = "morningChallengePendingCelebration"

    private init() {
        let d = UserDefaults.standard
        marks = d.stringArray(forKey: marksKey) ?? []
        completedDay = d.string(forKey: completedKey)
        shouldCelebrate = d.bool(forKey: celebrateKey)
    }

    var count: Int { min(marks.count, Self.goal) }
    var isComplete: Bool { completedDay != nil }
    var isMarkedToday: Bool { marks.last == Self.dayKey(Date()) }

    /// 今朝の印をつける。同じ日に何度呼んでも1つだけ。
    /// - Returns: この呼び出しで7つ目がそろったら true
    @discardableResult
    func markToday(now: Date = Date()) -> Bool {
        let today = Self.dayKey(now)
        guard !isComplete, marks.last != today else { return false }
        marks.append(today)
        EventTracker.shared.trackOncePerDay(.challengeMarked)
        if marks.count >= Self.goal {
            completedDay = today
            shouldCelebrate = true
            EventTracker.shared.trackOncePerDay(.challengeCompleted)
        }
        save()
        return isComplete
    }

    func celebrationShown() {
        shouldCelebrate = false
        save()
    }

    /// 完走したあと、もう一度0から始める
    func restart() {
        marks = []
        completedDay = nil
        shouldCelebrate = false
        save()
    }

    #if DEBUG
    /// 過去の日付で印を n 個つける（今日はあけておく）
    func debugSetMarks(_ n: Int) {
        restart()
        marks = (1...n).reversed().map { Self.dayKey(Date().addingTimeInterval(Double(-$0) * 86400)) }
        save()
    }
    #endif

    /// データを全部消すとき用（AppState のリセットから呼ぶ）
    func reset() { restart() }

    private func save() {
        let d = UserDefaults.standard
        d.set(marks, forKey: marksKey)
        d.set(completedDay, forKey: completedKey)
        d.set(shouldCelebrate, forKey: celebrateKey)
    }

    static func dayKey(_ date: Date) -> String {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }
}

// MARK: - 7つの印

/// 7つの丸。ついた印は塗り、今朝ついたものは少し大きく光らせる
struct ChallengeMarksView: View {
    let count: Int
    var highlightLast: Bool = false
    var size: CGFloat = 14

    var body: some View {
        HStack(spacing: size * 0.6) {
            ForEach(0..<MorningChallenge.goal, id: \.self) { i in
                let filled = i < count
                let isNew = highlightLast && i == count - 1
                Circle()
                    .fill(filled ? AnyShapeStyle(Theme.Palette.accent) : AnyShapeStyle(Color.white.opacity(0.12)))
                    .overlay(Circle().stroke(Color.white.opacity(filled ? 0 : 0.35), lineWidth: 1))
                    .frame(width: size, height: size)
                    .scaleEffect(isNew ? 1.25 : 1)
                    .shadow(color: isNew ? Theme.Palette.accent.opacity(0.8) : .clear, radius: 6)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("7日チャレンジ、\(MorningChallenge.goal)回中\(count)回")
    }
}

/// 「準備完了」のカードの下に出す進み具合
struct ChallengeProgressCard: View {
    @ObservedObject var challenge: MorningChallenge

    var body: some View {
        VStack(spacing: 10) {
            Text("新生活7日チャレンジ")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white.opacity(0.7))
            ChallengeMarksView(count: challenge.count, highlightLast: challenge.isMarkedToday)
            Text(message)
                .font(.footnote)
                .foregroundStyle(.white.opacity(0.85))
                .multilineTextAlignment(.center)
            if challenge.isComplete {
                Button("もう一度挑戦する") { challenge.restart() }
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Theme.Palette.accentLight)
                    .padding(.top, 2)
            }
        }
        .padding(.vertical, 18)
        .padding(.horizontal, 24)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24))
    }

    private var message: String {
        let left = MorningChallenge.goal - challenge.count
        if challenge.isComplete { return "7回の朝を完走しました" }
        if challenge.count == 0 { return "朝のタスクを全部終えると、印がひとつつきます" }
        // 連続でなくてよいことをはっきり伝える（1日休んでも、やめなくていい）
        return "あと\(left)回。続けてでなくても大丈夫です"
    }
}

// MARK: - 完走のお祝い

struct ChallengeCelebrationView: View {
    var onClose: () -> Void
    @State private var appear = false

    var body: some View {
        ZStack {
            Color.black.opacity(0.55).ignoresSafeArea()
                .onTapGesture { onClose() }
            VStack(spacing: 20) {
                Image(systemName: "sunrise.fill")
                    .font(.system(size: 54, weight: .light))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(Theme.Palette.accentLight, Theme.Palette.accent)
                    .scaleEffect(appear ? 1 : 0.6)
                Text("7回の朝、完走")
                    .font(.title2.weight(.bold))
                    .foregroundStyle(.white)
                ChallengeMarksView(count: MorningChallenge.goal, size: 18)
                Text("朝の支度を最後まで終えた朝が、7回になりました。\nこのリズムが、新しい生活の土台になります。")
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.white.opacity(0.8))
                    .lineSpacing(4)
                Button(action: onClose) {
                    Text("閉じる")
                        .font(.headline)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 40)
                        .padding(.vertical, 12)
                        .background(Theme.Palette.accent, in: Capsule())
                }
                .padding(.top, 4)
            }
            .padding(32)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 32))
            .padding(.horizontal, 28)
            .opacity(appear ? 1 : 0)
        }
        .onAppear {
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            withAnimation(.spring(response: 0.6, dampingFraction: 0.7)) { appear = true }
        }
    }
}
