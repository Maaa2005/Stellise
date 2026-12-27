import Foundation
import AppIntents

/// アプリと Siri が同じファイルを更新するため、読み直しから書き込みまでをまとめて調整する。
@MainActor
struct SharedDataLoader: Sendable {
    private static let appGroupID = "group.com.stellise"
    
    // URLを生成するだけのヘルパー関数 (プロパティではない)
    private static func getSaveURL() -> URL? {
        guard !AppMode.isDemo else { return nil }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)?
            .appendingPathComponent("my_routines.json")
    }
    
    static func loadUserData() -> UserData? {
        guard let url = getSaveURL() else { return nil }
        return try? read(from: url)
    }

    static func read(from url: URL) throws -> UserData {
        try JSONDecoder().decode(UserData.self, from: Data(contentsOf: url))
    }

    static func write(_ data: UserData, to url: URL) throws {
        try JSONEncoder().encode(data).write(to: url, options: .atomic)
    }

    @discardableResult
    static func withWriteAccess(to url: URL, options: NSFileCoordinator.WritingOptions = [],
                                _ operation: (URL) throws -> Void) -> Bool {
        var error: NSError?
        var succeeded = false
        NSFileCoordinator().coordinate(writingItemAt: url, options: options, error: &error) { file in
            do {
                try operation(file)
                succeeded = true
            } catch { debugLog("共有データを更新できませんでした") }
        }
        if error != nil { debugLog("共有データの書き込みを開始できませんでした") }
        return succeeded
    }
    
    /// 今日のタスクがあるか（前日のタスクを読み上げたり完了にしたりしないため）
    static func hasTodaysTasks(_ data: UserData) -> Bool {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd" // AppState.dayKey と同じ形
        return data.lastScheduleDate == f.string(from: Date()) && !data.dailyTasks.isEmpty
    }

    static func completeNextTask() -> IntentDialog {
        var reply: IntentDialog = "データが見つかりません。"
        guard let url = getSaveURL() else { return reply }
        withWriteAccess(to: url) { file in
            var data = try read(from: file)
            guard hasTodaysTasks(data) else {
                reply = "今日のタスクはまだありません。アプリで朝のタスクを作ってください。"
                return
            }
            guard let index = data.dailyTasks.firstIndex(where: { !$0.isCompleted }) else {
                reply = "完了するタスクはありません。"
                return
            }
            let taskTitle = data.dailyTasks[index].title
            data.dailyTasks[index].isCompleted = true
            reply = "データの保存に失敗しました。"
            try write(data, to: file)
            reply = IntentDialog(stringLiteral: "\(taskTitle)を完了しました。次はどうしますか？")
        }
        return reply
    }
}

// ★ 修正2: 「今日のタスクを読み上げ」
struct ReadTasksIntent: AppIntent {
    static var title: LocalizedStringResource = "今日のタスクを読み上げ"
    static var description = IntentDescription("Stelliseの今日のタスクを確認します。")

    func perform() async throws -> some IntentResult {
        // static メソッドを直接呼ぶ
        if let data = await SharedDataLoader.loadUserData() {
            guard await SharedDataLoader.hasTodaysTasks(data) else {
                return .result(dialog: "今日のタスクはまだありません。アプリで朝のタスクを作ってください。")
            }
            if let nextTask = data.dailyTasks.first(where: { !$0.isCompleted }) {
                let timeText = formatTime(nextTask.time)
                let dialogString = "次のタスクは、\(timeText)、\(nextTask.title)、です。"
                return .result(dialog: IntentDialog(stringLiteral: dialogString))
            } else {
                return .result(dialog: "すべてのタスクが完了しています。お疲れ様でした！")
            }
        } else {
            return .result(dialog: "データの読み込みに失敗しました。アプリを起動してください。")
        }
    }
    
    private func formatTime(_ time: String) -> String {
        let components = time.split(separator: ":").map { Int($0) ?? 0 }
        if components.count >= 2 {
            let hour = components[0]
            let minute = components[1]
            return minute == 0 ? "\(hour)時" : "\(hour)時\(minute)分"
        }
        return time
    }
}

// ★ 修正3: 「現在のタスクを完了」
struct CompleteTaskIntent: AppIntent {
    static var title: LocalizedStringResource = "現在のタスクを完了"
    static var description = IntentDescription("現在のタスクを完了済みにします。")

    func perform() async throws -> some IntentResult {
        let reply = await SharedDataLoader.completeNextTask()
        return .result(dialog: reply)
    }
}

// ★ 修正4: ショートカット登録
struct StelliseShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: ReadTasksIntent(),
            phrases: [
                "\(.applicationName) でタスク読み上げ",
                "\(.applicationName) のタスクを教えて"
            ],
            shortTitle: "タスク読み上げ",
            systemImageName: "speaker"
        )
        
        AppShortcut(
            intent: CompleteTaskIntent(),
            phrases: [
                "\(.applicationName) でタスク完了",
                "\(.applicationName) で次へ",
                "\(.applicationName) で実行済みにして"
            ],
            shortTitle: "タスク完了",
            systemImageName: "checkmark.circle"
        )
    }
}
