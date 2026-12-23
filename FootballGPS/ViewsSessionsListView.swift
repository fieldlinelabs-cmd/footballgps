//
//  SessionsListView.swift
//  FootballGPS
//
//  Created by 木下美樹 on 2025/12/10.
//

import SwiftUI
import Combine

struct SessionsListView: View {
    /// 開いている月ごとのまとめ（§27.5）
    @State private var recapMonth: RecapMonth?
    @ObservedObject private var dataManager = SessionDataManager.shared
    @ObservedObject private var connectivityService = PhoneWatchConnectivityService.shared
    @ObservedObject private var nativeAdManager = NativeAdManager.shared
    @State private var splitReviewSession: TrainingSession?
    @State private var pendingCascadeDeletion: TrainingSession?

    var body: some View {
        NavigationStack {
            Group {
                if dataManager.sessions.isEmpty {
                    emptyStateView
                } else {
                    sessionsList
                }
            }
            .navigationTitle("My Sessions")
            // 月ごとのまとめはリスト全体に付ける（カードに付けると、開いた瞬間に「見た」と記録されてカードと一緒に閉じる）
            .monthlyRecapPresenter(month: $recapMonth)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        // 接続状態を表示
                        print("🔄 接続状態: \(connectivityService.isPaired ? "ペアリング済み" : "未ペアリング")")
                    } label: {
                        Image(systemName: connectivityService.isPaired ? "applewatch" : "applewatch.slash")
                            .foregroundStyle(connectivityService.isPaired ? .green : .secondary)
                    }
                }
            }
            .sheet(item: $splitReviewSession) { session in
                DrillSplitReviewView(session: session)
            }
            .confirmationDialog(
                "分割前の元の記録も含めて完全に削除されます",
                isPresented: Binding(
                    get: { pendingCascadeDeletion != nil },
                    set: { if !$0 { pendingCascadeDeletion = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("削除する", role: .destructive) {
                    if let session = pendingCascadeDeletion {
                        dataManager.deleteSession(session)
                    }
                    pendingCascadeDeletion = nil
                }
                Button("キャンセル", role: .cancel) {
                    pendingCascadeDeletion = nil
                }
            } message: {
                Text("これはこの分割グループで最後に残ったドリルです。削除すると、分割前の元の記録も一緒に完全に削除され、復元できなくなります。")
            }
        }
    }
    
    private var emptyStateView: some View {
        VStack(spacing: 20) {
            Image(systemName: "figure.run.circle")
                .font(.system(size: 80))
                .foregroundStyle(.secondary)
            
            Text("セッションがありません")
                .font(.title2)
                .fontWeight(.semibold)
            
            Text("Apple Watchでトレーニングを\n記録してください")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
        }
        .padding()
    }
    
    private var sessionsList: some View {
        let grouped = groupedSessions
        let dates = grouped.keys.sorted(by: >)
        let adSlots = Self.nativeAdSlots(dates: dates, grouped: grouped)

        return List {
            // まだ見ていない月ごとのまとめ（技術実装仕様書 §27.5）
            if let latest = MonthlyRecapEngine.availableMonths(sessions: dataManager.sessions).first,
               !MonthlyRecapSeen.isViewed(latest) {
                Section {
                    MonthlyRecapUnseenCard(month: latest) { recapMonth = $0 }
                }
            }
            ForEach(dates, id: \.self) { date in
                Section {
                    ForEach(grouped[date] ?? []) { session in
                        NavigationLink {
                            sessionDetailView(for: session)
                        } label: {
                            SessionRow(session: session)
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                if dataManager.deletingSessionWouldAlsoDeleteOriginal(session) {
                                    pendingCascadeDeletion = session
                                } else {
                                    dataManager.deleteSession(session)
                                }
                            } label: {
                                Label("削除", systemImage: "trash")
                            }
                            let isExcluded = session.duration < 300 || session.isExcludedFromAverage
                            if session.duration >= 300 {
                                Button {
                                    dataManager.updateExcludeFromAverage(
                                        for: session.id,
                                        excluded: !session.isExcludedFromAverage
                                    )
                                } label: {
                                    Label(
                                        session.isExcludedFromAverage ? "集計に含める" : "集計から除外",
                                        systemImage: session.isExcludedFromAverage ? "checkmark.circle" : "minus.circle"
                                    )
                                }
                                .tint(session.isExcludedFromAverage ? .green : .orange)
                            }
                        }

                        if let breaks = session.pendingSplitBreaks {
                            let count = DrillSplitDetector.segmentRanges(totalDuration: session.duration, breaks: breaks).count
                            Button {
                                splitReviewSession = session
                            } label: {
                                Label("🏃 \(count)本のドリルを検出 — 確認する", systemImage: "arrow.triangle.branch")
                                    .font(.caption)
                            }
                            .tint(.blue)
                        }
                    }
                } header: {
                    Text(formatSectionDate(date))
                }

                // ネイティブ広告（広告仕様書§4.1①）。読み込めていない位置には何も出さない
                if let slot = adSlots[date], slot < nativeAdManager.ads.count {
                    Section {
                        NativeAdCardView(nativeAd: nativeAdManager.ads[slot])
                            .frame(height: 64)
                    }
                }
            }
        }
        .onAppear { nativeAdManager.loadIfNeeded(slotCount: adSlots.count) }
        .onChange(of: adSlots.count) { _, count in nativeAdManager.loadIfNeeded(slotCount: count) }
        .refreshable {
            // Pull to Refreshでデータを再読み込み
            await refreshData()
        }
    }
    
    /// セッション詳細ビューを取得
    @ViewBuilder
    private func sessionDetailView(for session: TrainingSession) -> some View {
        if let gpsData = dataManager.getGPSData(for: session.id) {
            SessionDetailView(session: session, gpsData: gpsData)
        } else {
            VStack {
                Text("GPSデータが見つかりません")
                    .foregroundStyle(.secondary)
            }
        }
    }
    
    /// ネイティブ広告を挟む位置（広告仕様書§4.1①）。日付のまとまりの途中には入れず、
    /// 上から3件目を含むまとまりの後に1枚、以降は前の広告から10件以上進んだまとまりの後に1枚ずつ。
    /// 戻り値は「この日付のまとまりの後に何番目の広告を出すか」
    private static func nativeAdSlots(dates: [Date], grouped: [Date: [TrainingSession]]) -> [Date: Int] {
        var slots: [Date: Int] = [:]
        var sessionCount = 0
        var nextThreshold = 3
        for date in dates {
            sessionCount += grouped[date]?.count ?? 0
            if sessionCount >= nextThreshold {
                slots[date] = slots.count
                nextThreshold = sessionCount + 10
            }
        }
        return slots
    }

    // セッションを日付でグループ化
    private var groupedSessions: [Date: [TrainingSession]] {
        Dictionary(grouping: dataManager.sessions.filter { !$0.isSupersededBySplit }) { session in
            Calendar.current.startOfDay(for: session.date)
        }
    }
    
    private func formatSectionDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.locale = Locale(identifier: "ja_JP")
        
        let calendar = Calendar.current
        if calendar.isDateInToday(date) {
            return "今日"
        } else if calendar.isDateInYesterday(date) {
            return "昨日"
        } else {
            return formatter.string(from: date)
        }
    }
    
    /// Pull to Refreshでデータを再読み込み
    private func refreshData() async {
        print("🔄 データを再読み込み中...")
        dataManager.reloadSessions()
        print("✅ データ再読み込み完了: \(dataManager.sessions.count)件")
    }
}

// MARK: - Session Row

struct SessionRow: View {
    let session: TrainingSession

    // 自己平均から除外されるか（5分未満 or 手動除外）
    private var isExcluded: Bool {
        session.duration < 300 || session.isExcludedFromAverage
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // セッション名と時間
            HStack {
                // バッジと時刻と並ぶので、長い名前（ドリルに分けた記録など）は折り返さずに少し小さくする
                Text(session.name)
                    .font(.headline)
                    .foregroundStyle(isExcluded ? .secondary : .primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)

                if session.duration < 300 {
                    Text("集計対象外")
                        .font(.caption2)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.gray.opacity(0.2))
                        .foregroundStyle(.secondary)
                        .cornerRadius(4)
                } else if session.isExcludedFromAverage {
                    Text("除外中")
                        .font(.caption2)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.15))
                        .foregroundStyle(.orange)
                        .cornerRadius(4)
                }

                if let position = session.position {
                    Text(position.displayName)
                        .font(.caption2.bold())
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.12))
                        .foregroundStyle(Color.accentColor)
                        .cornerRadius(4)
                }

                Spacer()

                Text(formatTime(session.date))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            
            // 統計サマリー。1行に収まらない時は、値の途中で折り返さずに2行に分ける
            let badges = statBadges
            ViewThatFits(in: .horizontal) {
                badgeRow(badges)
                VStack(alignment: .leading, spacing: 6) {
                    badgeRow(Array(badges.prefix(3)))
                    badgeRow(Array(badges.dropFirst(3)))
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func badgeRow(_ badges: [StatBadge]) -> some View {
        HStack(spacing: 14) {
            ForEach(badges, id: \.icon) { $0 }
        }
    }

    private var statBadges: [StatBadge] {
        var badges = [
            StatBadge(icon: "clock.fill", value: formatDuration(session.duration), color: .blue),
            StatBadge(icon: "figure.walk", value: formatDistance(session.totalDistance), color: .green),
            // GPSの精度が低い記録の最高速度は参考値なので灰色にする（統計推移仕様書 §10.1）
            StatBadge(icon: "speedometer", value: String(format: "%.1f km/h", session.maxSpeed * 3.6), color: .orange,
                      isReferenceOnly: session.isLowGPSAccuracy)
        ]
        // 平均心拍（技術実装仕様書 §25.4）
        if let bpm = session.heartRate, bpm > 0 {
            badges.append(StatBadge(icon: "heart.fill", value: String(format: "%.0f bpm", bpm), color: .red))
        }
        if let kcal = session.activeCalories, kcal > 0 {
            badges.append(StatBadge(icon: "flame.fill", value: String(format: "%.0f kcal", kcal), color: .orange))
        }
        return badges
    }

    private func formatTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
    
    private func formatDuration(_ seconds: TimeInterval) -> String {
        let hours = Int(seconds) / 3600
        let minutes = Int(seconds) / 60 % 60
        
        if hours > 0 {
            return "\(hours)h \(minutes)min"
        } else {
            return "\(minutes)min"
        }
    }
    
    private func formatDistance(_ meters: Double) -> String {
        if meters >= 1000 {
            return String(format: "%.1f km", meters / 1000)
        } else {
            return String(format: "%.0f m", meters)
        }
    }
}

// MARK: - Stat Badge

struct StatBadge: View {
    let icon: String
    let value: String
    let color: Color
    /// 参考値（GPSの精度が低い記録の最高速度など）。アイコンと数字を灰色にする
    var isReferenceOnly = false

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.caption2)
                .foregroundStyle(isReferenceOnly ? .secondary : color)

            Text(value)
                .font(.caption)
                .fontWeight(.medium)
                .foregroundStyle(isReferenceOnly ? .secondary : .primary)
                .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint(isReferenceOnly ? "参考値（GPSの精度が低い記録）" : "")
    }
}

#Preview {
    SessionsListView()
}
