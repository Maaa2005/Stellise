#!/bin/bash
# リポジトリ直下で bash tests/swift/account-deletion.sh。SwiftUI・認証・通信・端末消去は代役。
set -euo pipefail
{
    printf '%s\n' 'import Foundation' 'import Combine'
    awk '/^enum StelliseAPI / { api=1 }
         api && /static let baseURL =/ { print "    static let baseURL = \"https://fixture.invalid/api/v1\""; next }
         api { print } api && /^}/ { exit }' Stellise/SubscriptionManager.swift
    printf '%s\n' '@MainActor final class AppState {' \
        '    let serverBaseURL = StelliseAPI.baseURL' \
        '    struct UserData { var hasConsented = true }' '    var userData = UserData()' \
        '    var needsOnboarding = false, reminders = true, invalidations = 0' \
        '    func invalidateSchedule() { invalidations += 1 }' \
        '    func clearBedtimeReminders() { reminders = false }' \
        '    func scheduleBedtimeReminder() { reminders = true }' \
        '    func resetAllUserData() { events.append("reset"); needsOnboarding = true; userData.hasConsented = false }'
    awk '/^    private var accountID =/ { consent=1 }
         consent { print } /^    var canUseApp:/ { exit }' Stellise/AppState.swift
    awk '/^    @Published private\(set\) var isDeletingAccount|^    func deleteRemoteAccount\(/ { deletion=1 }
         /^    (private )?func resetAllUserData\(/ { exit } deletion { print }' Stellise/AppState.swift
    printf '%s\n' '}' '@MainActor final class SettingsView {' \
        '    let appState: AppState' '    init(_ state: AppState) { appState = state }' \
        '    var deleteErrorMessage: String?, deletionUID: String?' \
        '    var showDeleteAlert = false, isDeletingAccount = false'
    # 実際のボタン操作と、それが呼ぶ非同期処理を同じ順序で動かす。
    awk '/Button\(.*アカウントを完全に削除/ { print "    func open() {"; button=index($0, "Button"); next }
         /Button\("削除する", role: .destructive/ { print "    func confirm(_ uid: String) {"; button=index($0, "Button"); next }
         button && /^ +}$/ && index($0, "}") == button { print "    }"; button=0; next }
         /^    private func deleteAccount\(/ { action=1 }
         button || action { print } action && /^    }$/ { exit }' Stellise/SettingsView.swift
    printf '%s\n' '}'
    awk '1' tests/swift/account-deletion.swift
} | swift -default-isolation MainActor -
