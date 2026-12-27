//
//  AppClock.swift
//  Stellise
//
//  画面に出す「いまの時刻」。本番は Date() そのもの。
//  デバッグ版だけ、起動引数 `-demo <場面>` で時刻を固定し、サンプルの朝・夜を表示できる。
//  公式サイトや App Store のスクリーンショットを、実際のアプリの画面で撮るため。
//

import Foundation

/// 起動時に一度だけ決まる。画面ができる前の認証や、画面を経由しない処理でも同じ判定を使う。
nonisolated enum AppMode {
    #if DEBUG
    static let isDemo = DemoScene.current != nil
    #else
    static let isDemo = false
    #endif
}

enum AppClock {
    static func now() -> Date {
        #if DEBUG
        if let fixed = DemoScene.current?.clock { return fixed }
        #endif
        return Date()
    }
}

#if DEBUG
/// スクリーンショット用の場面。例: `xcrun simctl launch <端末> <バンドルID> -demo morning-rain`
nonisolated enum DemoScene: String {
    case morningRain = "morning-rain"   // 雨の朝。タスクの一部が終わったところ
    case morningClear = "morning-clear" // 晴れの朝
    case morningDone = "morning-done"   // 全部終えた
    case night = "night"                // 寝る前のリング
    case sleep = "sleep"                // 睡眠データ（1週間ぶん）

    static let current: DemoScene? = {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-demo") else { return nil }
        // 場面名の指定ミスで実アカウントの認証や無料体験を始めない。
        guard i + 1 < args.count, let scene = DemoScene(rawValue: args[i + 1]) else {
            print("-demo の場面名が不正なため、morning-clear を表示します")
            return .morningClear
        }
        return scene
    }()

    var isNight: Bool { self == .night }

    /// 今日の、場面に合った時刻
    var clock: Date {
        // 朝は 7:02（7時前はアプリが天気に関係なく「夜明け」の空にするため）
        let (h, m) = isNight ? (23, 40) : (7, 2)
        return Calendar.current.date(bySettingHour: h, minute: m, second: 0, of: Date()) ?? Date()
    }
}
#endif
