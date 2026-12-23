//
//  FirstPlanPreviewView.swift
//  Stellise
//
//  初期設定が終わった直後に、明日の朝の段取りを AI に1回作らせて見せる。
//  以前は、入れた日に AI の段取りを一度も見られず（朝のアラームか「タスクを生成」まで空）、
//  「使い方がよくわからない」と言われた（2026-12-16、知り合いの声）。
//

import SwiftUI

struct FirstPlanPreviewView: View {
    @EnvironmentObject var appState: AppState
    @EnvironmentObject var subscriptionManager: SubscriptionManager
    @Environment(\.dismiss) private var dismiss
    @State private var isGenerating = true

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("明日の朝は、こうなります")
                        .font(.title2.bold())
                    Text("いまの設定で、AIが明日の朝の段取りを作りました。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                planCard

                VStack(alignment: .leading, spacing: 14) {
                    Text("使い方は3つだけ")
                        .font(.headline)
                    step(1, "寝る前", "夜の画面のまま、iPhone を枕元に置く（伏せると画面が暗くなります）")
                    step(2, "朝", "アラームが鳴ったら止める。AIの段取りがもう画面に出ています")
                    step(3, "支度", "一番上をやって、終わったらタップ。最初の支度が終わらないまま時間が過ぎると、もう一度鳴ります")
                }

                Button {
                    dismiss()
                } label: {
                    Text("わかった")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(Color.appAccent, in: RoundedRectangle(cornerRadius: 14))
                        .foregroundStyle(.white)
                }
            }
            .padding(24)
        }
        .task {
            // 段取りを1回作る（AI が使えないときは、端末の中のいつもの順番になる）
            await appState.refreshSmartSchedule(isPremium: subscriptionManager.isPremium)
            isGenerating = false
        }
        .interactiveDismissDisabled(isGenerating)
    }

    @ViewBuilder
    private var planCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            if isGenerating {
                HStack(spacing: 12) {
                    ProgressView()
                    Text("AIが段取りを考えています…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 120)
            } else if appState.dailyTasks.isEmpty {
                Text("いまは段取りを作れませんでした。明日の朝、アラームのあとに作られます。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 24)
            } else {
                ForEach(Array(appState.dailyTasks.enumerated()), id: \.element.id) { index, task in
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(task.time)
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 48, alignment: .leading)
                        Text(task.title)
                            .font(task.title == "出発" ? .body.bold() : .body)
                        Spacer()
                        if task.title != "出発" {
                            Text(task.duration.replacingOccurrences(of: " min", with: "分"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 10)
                    if index < appState.dailyTasks.count - 1 {
                        Divider()
                    }
                }
                if let notice = appState.taskPlanNotice {
                    Text(notice)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.top, 8)
                }
            }
        }
        .padding(16)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
    }

    private func step(_ number: Int, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(number)")
                .font(.subheadline.bold())
                .foregroundStyle(.white)
                .frame(width: 26, height: 26)
                .background(Color.appAccent, in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.bold())
                Text(text)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
