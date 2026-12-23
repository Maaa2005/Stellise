import SwiftUI
import Combine
import CoreMotion

/// 歩数を数える。数字は端末の中で使うだけで、保存も送信もしない
@MainActor
final class StepCounter: ObservableObject {
    @Published private(set) var steps = 0
    /// 歩数を使えない（許可していない・センサーがない）
    @Published private(set) var isUnavailable = false
    private let pedometer = CMPedometer()

    func start() {
        let status = CMPedometer.authorizationStatus()
        guard CMPedometer.isStepCountingAvailable(), status != .denied, status != .restricted else {
            isUnavailable = true
            return
        }
        steps = 0
        pedometer.startUpdates(from: Date()) { @Sendable [weak self] data, error in
            let count = data?.numberOfSteps.intValue
            let failed = error != nil
            Task { @MainActor [weak self] in
                if let count { self?.steps = count }
                if failed { self?.isUnavailable = true }
            }
        }
    }

    func stop() {
        pedometer.stopUpdates()
    }
}

/// 起きたことの確認。15歩歩くか、歩けないときは1分間起きていてから「起きています」を押す。
/// 計算やパズルは使わない。最初の版にあった計算問題は、朝の一番のストレスだったので 2026-07 に捨てた
struct WakeCheckView: View {
    static let goal = 15
    private static let waitSeconds = 60

    /// 起きたと確認できた
    var onPassed: () -> Void
    /// 「今日はもう鳴らさない」
    var onSkipped: () -> Void

    @Environment(\.dismiss) private var dismiss
    @StateObject private var counter = StepCounter()
    @State private var usesWait = false
    @State private var remaining = WakeCheckView.waitSeconds
    @Environment(\.scenePhase) private var scenePhase
    @State private var isConfirmingSkip = false
    @State private var hasPassed = false

    private var showsWait: Bool { usesWait || counter.isUnavailable }

    var body: some View {
        ScrollView {
            VStack(spacing: 28) {
                if showsWait { wait } else { walk }

                VStack(spacing: 16) {
                    if !showsWait {
                        Button("歩けないとき") { usesWait = true }
                    }
                    Button("今日はもう鳴らさない") { isConfirmingSkip = true }
                        .foregroundStyle(.secondary)
                    Button("閉じる") { dismiss() }
                        .foregroundStyle(.secondary)
                }
                .font(.subheadline)
            }
            .padding(28)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .presentationDetents([.large])
        .onAppear {
            counter.start()
            // 歩いている間・待っている間に、自動ロックで中断しないように
            UIApplication.shared.isIdleTimerDisabled = true
        }
        .onDisappear {
            counter.stop()
            UIApplication.shared.isIdleTimerDisabled = false
        }
        .onChange(of: counter.steps) { _, steps in
            if steps >= Self.goal { pass() }
        }
        .confirmationDialog("今日の二度寝防止を終わりますか？", isPresented: $isConfirmingSkip, titleVisibility: .visible) {
            Button("終わる", role: .destructive) { onSkipped() }
            Button("続ける", role: .cancel) {}
        } message: {
            Text("このあと、二度寝防止のアラームは鳴りません。")
        }
    }

    private var walk: some View {
        VStack(spacing: 20) {
            Text("\(Self.goal)歩、歩いてみましょう")
                .font(.system(.title2, design: .rounded, weight: .bold))
            ZStack {
                Circle().stroke(Color.primary.opacity(0.12), lineWidth: 14)
                Circle()
                    .trim(from: 0, to: min(1, Double(counter.steps) / Double(Self.goal)))
                    .stroke(Color.appAccent, style: StrokeStyle(lineWidth: 14, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.easeOut(duration: 0.4), value: counter.steps)
                VStack(spacing: 4) {
                    Image(systemName: "figure.walk").font(.title)
                    Text("\(min(counter.steps, Self.goal)) / \(Self.goal)")
                        .font(.system(.largeTitle, design: .rounded, weight: .bold).monospacedDigit())
                }
            }
            .frame(width: 200, height: 200)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(Self.goal)歩のうち\(min(counter.steps, Self.goal))歩")
            Text("iPhoneを持って歩いてください。\n数字は少し遅れて増えます。")
                .font(.subheadline)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
        }
    }

    private var wait: some View {
        VStack(spacing: 20) {
            Text("1分だけ、起きていましょう")
                .font(.system(.title2, design: .rounded, weight: .bold))
            Text(remaining > 0 ? "あと\(remaining)秒" : "おはようございます")
                .font(.system(.largeTitle, design: .rounded, weight: .bold).monospacedDigit())
                .frame(height: 120)
            Button { pass() } label: {
                Text("起きています")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                    .background(Color.appAccent.opacity(remaining > 0 ? 0.35 : 1), in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(remaining > 0)
            Text("時間がきたら、ボタンを押してください。\n画面を閉じると、はじめからになります。")
                .font(.subheadline)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
        }
        // 画面を離れたら数え直す。戻ってきたときに、また1分から始まる
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            remaining = Self.waitSeconds
            while remaining > 0 {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                remaining -= 1
            }
        }
    }

    private func pass() {
        guard !hasPassed else { return }
        hasPassed = true
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        onPassed()
    }
}

/// 二度寝防止が動いている間、朝の画面に出す案内。押すと確認の画面へ
struct SnoozeGuardBanner: View {
    let plan: SnoozeGuardPlan
    let onTap: () -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            if plan.isActive(at: context.date) {
                Button(action: onTap) {
                    HStack(spacing: 12) {
                        Image(systemName: "figure.walk").font(.title3)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(WakeCheckView.goal)歩で、アラームを終わりにする")
                                .font(.subheadline.weight(.semibold))
                            if let next = plan.nextRing(after: context.date) {
                                Text("起きたと確認できるまで、次は\(AppState.hhmmFormatter.string(from: next))に鳴ります")
                                    .font(.caption)
                            }
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right").font(.caption.weight(.bold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .background(Color.appAccent.opacity(0.9), in: RoundedRectangle(cornerRadius: 16))
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 16)
            }
        }
    }
}
