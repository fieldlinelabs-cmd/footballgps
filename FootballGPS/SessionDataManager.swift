//
//  SessionDataManager.swift
//  FootballGPS
//
//  Created on 2025/01/08.
//

import Foundation
import Combine
import CoreLocation

/// セッションデータを管理するクラス（iPhone側）
@MainActor
class SessionDataManager: ObservableObject {

    static let shared = SessionDataManager()

    @Published var sessions: [TrainingSession] = []
    private var gpsDataCache: [String: GPSData] = [:]  // sessionId -> GPSData（LRU、最大3件）
    @Published var isMigrating: Bool = false

    private let sessionsKey = "savedSessions"
    private let gpsDataPrefix = "gpsData_"                  // 旧 UserDefaults キー（移行時のみ使用）
    private let migrationKey = "gpsDataMigrationCompleted"
    private let iCloudBackupEnabledKey = "gpsDataiCloudBackupEnabled"

    // LRU キャッシュ管理（最大3件）
    private var lruOrder: [String] = []
    private let maxCacheSize = 3

    private init() {
        loadSessions()
        print("📱 SessionDataManager初期化完了: \(sessions.count)件のセッション")

        // GPS / アジリティ ディレクトリを確保してマイグレーション実行
        ensureGPSDirectoryExists()
        ensureAgilityDirectoryExists()
        migrateGPSDataIfNeeded()

        // シミュレーター用: Watch側から保存されたデータを読み込む
        #if targetEnvironment(simulator)
        loadPendingSessionsFromWatch()
        #endif
    }

    // MARK: - Save/Load Sessions

    /// セッションを保存（sprintCount は GPS データから再計算して上書きする）
    func saveSession(_ session: TrainingSession, gpsData: GPSData) {
        if let index = sessions.firstIndex(where: { $0.id == session.id }) {
            // 同じ記録が届き直しても、ユーザーが書いた振り返りは消さない
            let reflection = session.reflection ?? sessions[index].reflection
            sessions[index] = session
            sessions[index].reflection = reflection
        } else {
            sessions.append(session)
        }
        sessions.sort { $0.date > $1.date }

        cacheGPSData(gpsData, for: session.id)
        persistGPSData(gpsData)

        // GPS データからスプリント回数を計算して上書き
        let count = SessionDataManager.calculateSprintCount(from: gpsData)
        if let index = sessions.firstIndex(where: { $0.id == session.id }) {
            sessions[index].sprintCount = count
            sessions[index].highSpeedDistance = SessionDataManager.computeHighSpeedDistance(gpsData.points)
            // Watch が記録中に出した最高速度ではなく、外れ値を除いた速度から計算し直す（技術実装仕様書 §1.8）
            if !gpsData.points.isEmpty {
                sessions[index].maxSpeed = SessionDataManager.cleanedMaxSpeed(gpsData.points)
            }
            sessions[index].gpsAccuracyMedian = SessionDataManager.medianAccuracy(gpsData.points)
            // 平均心拍・最大心拍は心拍の列から計算し直す（Watch の値は記録中の簡易計算のため、§25.4）
            if let summary = HeartRateAnalysis.summarize(HeartRateAnalysis.series(for: gpsData), age: nil) {
                sessions[index].heartRate = summary.averageBPM
                sessions[index].maxHeartRate = summary.maxBPM
            }
        }

        // GPS データからアジリティ（方向転換）を検出
        let agilityEvents = SessionDataManager.detectAgilityEventsFromGPS(gpsData.points)
        let agilityTurnCount = agilityEvents.count
        let agilityScore: Int
        if agilityEvents.isEmpty {
            agilityScore = 0
        } else {
            let avgAngle = agilityEvents.map(\.magnitude).reduce(0, +) / Double(agilityEvents.count)
            // 60°=0点、180°=100点でスコア化
            agilityScore = max(0, min(100, Int((avgAngle - 60.0) / 120.0 * 100)))
        }
        if let idx = sessions.firstIndex(where: { $0.id == session.id }) {
            sessions[idx].agilityTurnCount = agilityTurnCount
            sessions[idx].agilityScore = agilityScore
        }
        saveAgilityData(AgilityData(sessionId: session.id, events: agilityEvents))
        print("✅ GPSアジリティ検出完了: \(agilityTurnCount)回, スコア=\(agilityScore)")

        persistSessions()
        refreshPositionMetrics(for: session.id, gpsData: gpsData)

        print("✅ セッション保存完了: \(session.name), スプリント: \(count)回")
        print("📊 総セッション数: \(sessions.count)")
    }

    /// 年齢・性別に応じたスプリント開始閾値を返す（m/s）。根拠は技術実装仕様書 §13.4
    /// - 16〜39歳: プロの基準（男子 25km/h＝FIFA・Jリーグ、女子 23km/h＝FIFA女子W杯）
    /// - 15歳以下: 育成年代の研究の最高速度 × プロと同じ割合
    /// - 40歳以上: 地域のマスターズ大会の中央値の速さ × プロと同じ割合
    /// 未設定は 25歳・男子扱い。表を変えたら sprintThresholdVersion を上げる
    static func sprintThreshold(age: Int?, gender: Gender?) -> Double {
        let kmh: Double
        switch (gender ?? .male, age ?? 25) {
        case (.female, ..<12):   kmh = 16.0
        case (.female, 12):      kmh = 18.0
        case (.female, 13..<16): kmh = 20.5
        case (.female, 16..<40): kmh = 23.0
        case (.female, 40..<50): kmh = 16.0
        case (.female, 50..<60): kmh = 15.5
        case (.female, 60..<70): kmh = 14.5
        case (.female, _):       kmh = 13.0

        case (_, ..<12):   kmh = 16.0
        case (_, 12):      kmh = 18.0
        case (_, 13):      kmh = 19.5
        case (_, 14..<16): kmh = 20.0
        case (_, 16..<40): kmh = 25.0
        case (_, 40..<50): kmh = 18.5
        case (_, 50..<60): kmh = 17.5
        case (_, 60..<70): kmh = 16.5
        case (_, _):       kmh = 15.0
        }
        return kmh / 3.6
    }

    /// GPS データからスプリント回数を計算する。数え方はセッション詳細・一括再計算と同じ
    /// `computeSprintSegments`（基準以上で走り始め、1秒以上続いたもの。Jリーグと同じ1秒）
    static func calculateSprintCount(from gpsData: GPSData) -> Int {
        computeSprintSegments(gpsData.points).count
    }

    // MARK: - 速度の外れ値除去（docs/技術実装仕様書.md §1.8）

    /// サッカーで物理的にあり得ない速度の上限（38km/h。サッカーでの公式な計測記録は37km/h前後が最高）
    static let maxPlausibleSpeed: Double = 38.0 / 3.6

    /// GPS の誤読による速度の外れ値を、点ごとに直した点列を返す（点の数・順序・位置は変えない）。
    /// セッションや指標を丸ごと捨てるのではなく、おかしな点の速度だけを前後の点から補う。
    /// 1. 各点の速度を、前後の点と合わせた3点の真ん中の値にする（＝2回続けて記録された速度だけを採用）。
    ///    本物のスプリントは最高速度に近い速度が2点以上続くので残り、1点だけ高い値や、
    ///    上下にギザギザ揺れながら上がる誤読は消える。先頭・末尾は隣の点との低い方
    /// 2. 1 のあとも 38km/h を超える点（誤読が続いた場合）は、前後の上限以内の点で補う
    /// 3. 1〜2点だけ前後より 5km/h 以上高い山のうち、GPS精度が悪い（10m以上）か、位置の移動から
    ///    求めた速度と大きくずれる（30%以上）ものは誤読とみなし、前後の高い方の速度にする。
    ///    1 の中央値では2点続く誤読は消えないため（実データで時速21km以上の大半がこれだった）
    /// 生データ（GPSファイル）は書き換えず、速度を使う計算の入口でこの関数を通す
    static func removingSpeedSpikes(_ points: [GPSPoint]) -> [GPSPoint] {
        guard points.count >= 2 else { return points }
        let raw = points.map(\.speed)
        var speeds = raw

        // 1. 3点の中央値
        for i in raw.indices {
            let window = raw[max(0, i - 1)...min(raw.count - 1, i + 1)].sorted()
            speeds[i] = window.count == 3 ? window[1] : window[0]
        }

        // 2. 上限超え。前後で最も近い上限以内の点の平均で補う
        for i in speeds.indices where speeds[i] > maxPlausibleSpeed {
            let left = speeds[..<i].last(where: { $0 <= maxPlausibleSpeed })
            let right = speeds[(i + 1)...].first(where: { $0 <= maxPlausibleSpeed })
            let neighbors = [left, right].compactMap { $0 }
            speeds[i] = neighbors.isEmpty ? 0 : neighbors.reduce(0, +) / Double(neighbors.count)
        }

        // 3. 2点まで続く誤読の山
        removeShortUnreliablePeaks(&speeds, points: points)

        guard speeds != raw else { return points }
        return zip(points, speeds).map { point, speed in
            guard point.speed != speed else { return point }
            return GPSPoint(
                timestamp: point.timestamp,
                latitude: point.latitude,
                longitude: point.longitude,
                speed: speed,
                altitude: point.altitude,
                horizontalAccuracy: point.horizontalAccuracy,
                heartRate: point.heartRate
            )
        }
    }

    /// 山とみなす、前後の点との速度差（5km/h）
    static let shortPeakMinJump: Double = 5.0 / 3.6
    /// これ以上の GPS 精度（m）の点は、山の速度を信用しない
    static let shortPeakPoorAccuracy: Double = 10.0
    /// 位置の移動から求めた速度と GPS 速度のずれがこの割合以上なら、山の速度を信用しない
    static let shortPeakMismatchRatio: Double = 0.3

    /// removingSpeedSpikes の 3。speeds は 1・2 を済ませた速度で、points と同じ並び
    private static func removeShortUnreliablePeaks(_ speeds: inout [Double], points: [GPSPoint]) {
        guard speeds.count >= 3 else { return }
        var i = 1
        while i < speeds.count - 1 {
            for length in 1...2 {
                let end = i + length - 1
                guard end < speeds.count - 1 else { continue }
                let left = speeds[i - 1]
                let right = speeds[end + 1]
                let lowestInPeak = speeds[i...end].min() ?? 0
                guard lowestInPeak - left >= shortPeakMinJump,
                      lowestInPeak - right >= shortPeakMinJump else { continue }

                let poorAccuracy = points[i...end].contains { $0.horizontalAccuracy >= shortPeakPoorAccuracy }
                // 山の前後の点を含む区間で、位置の移動から求めた速度と GPS 速度を比べる
                let from = i - 1, to = end + 1
                let elapsed = points[to].timestamp.timeIntervalSince(points[from].timestamp)
                var mismatch = false
                if elapsed > 0 {
                    var distance = 0.0
                    for j in from..<to {
                        let a = CLLocation(latitude: points[j].latitude, longitude: points[j].longitude)
                        let b = CLLocation(latitude: points[j + 1].latitude, longitude: points[j + 1].longitude)
                        distance += a.distance(from: b)
                    }
                    let implied = distance / elapsed
                    let gps = speeds[from...to].reduce(0, +) / Double(to - from + 1)
                    mismatch = abs(implied - gps) > shortPeakMismatchRatio * max(gps, 1)
                }
                guard poorAccuracy || mismatch else { continue }

                for k in i...end { speeds[k] = max(left, right) }
                break
            }
            i += 1
        }
    }

    /// GPS 精度（horizontalAccuracy）の中央値（m）。点がなければ nil
    static func medianAccuracy(_ points: [GPSPoint]) -> Double? {
        guard !points.isEmpty else { return nil }
        let sorted = points.map(\.horizontalAccuracy).sorted()
        return sorted[sorted.count / 2]
    }

    /// 外れ値を除いた速度での最高速度（m/s）
    static func cleanedMaxSpeed(_ points: [GPSPoint]) -> Double {
        removingSpeedSpikes(points).map(\.speed).max() ?? 0
    }

    /// 時間帯別運動量を5分単位で集計（非永続化）
    static func computeTimeSeries(
        gpsPoints rawPoints: [GPSPoint],
        intervalSeconds: TimeInterval = 300
    ) -> [TimeSeriesBucket] {
        let gpsPoints = removingSpeedSpikes(rawPoints)
        guard let first = gpsPoints.first, let last = gpsPoints.last else { return [] }
        let totalDuration = last.timestamp.timeIntervalSince(first.timestamp)
        guard totalDuration > 0 else { return [] }

        let bucketCount = max(1, Int(ceil(totalDuration / intervalSeconds)))
        var distances   = [Double](repeating: 0, count: bucketCount)
        var maxSpeeds   = [Double](repeating: 0, count: bucketCount)
        var sprintCounts = [Int](repeating: 0, count: bucketCount)

        let threshold = sprintThreshold(
            age: UserProfileManager.shared.age,
            gender: UserProfileManager.shared.profile.gender
        )
        var isInSprint = false

        for i in gpsPoints.indices {
            let point = gpsPoints[i]
            let elapsed = point.timestamp.timeIntervalSince(first.timestamp)
            let b = min(Int(elapsed / intervalSeconds), bucketCount - 1)

            // 距離（前点との差分）
            if i > 0 {
                let prev = gpsPoints[i - 1]
                let prevElapsed = prev.timestamp.timeIntervalSince(first.timestamp)
                let prevB = min(Int(prevElapsed / intervalSeconds), bucketCount - 1)
                if prevB == b && point.speed >= 0.3 {
                    let loc1 = CLLocation(latitude: prev.latitude, longitude: prev.longitude)
                    let loc2 = CLLocation(latitude: point.latitude, longitude: point.longitude)
                    distances[b] += loc1.distance(from: loc2)
                }
            }

            // 最高速度
            if point.speed > maxSpeeds[b] { maxSpeeds[b] = point.speed }

            // スプリント回数（開始検出）
            let wasInSprint = isInSprint
            if point.speed >= threshold { isInSprint = true }
            else if point.speed < threshold * 0.72 { isInSprint = false }
            if !wasInSprint && isInSprint { sprintCounts[b] += 1 }
        }

        return (0..<bucketCount).map { i in
            let bucketStart = Double(i) * intervalSeconds
            let durationSeconds = min(intervalSeconds, totalDuration - bucketStart)
            return TimeSeriesBucket(
                id: i,
                startMinute: i * Int(intervalSeconds / 60),
                distance: distances[i],
                sprintCount: sprintCounts[i],
                maxSpeed: maxSpeeds[i],
                durationSeconds: durationSeconds
            )
        }
    }

    /// スタミナ低下率を計算（後半/前半の「距離÷実時間」レートの比率）
    /// 最終バケットは5分未満になりうるため、バケット数の単純平均ではなく実時間で重み付けする
    /// （そうしないと短い最終バケットが後半平均を不当に押し下げてしまう）
    /// 返値: 0.85未満なら後半スタミナ低下とみなす
    /// 前半か後半が `minHalfSeconds` に満たないときは比べられないので nil（判定しない）
    static func computeStaminaDropRate(buckets: [TimeSeriesBucket]) -> Double? {
        guard hasComparableHalves(buckets) else { return nil }
        let mid = buckets.count / 2
        let firstBuckets = buckets[0..<mid]
        let secondBuckets = buckets[mid...]

        let firstDuration = firstBuckets.map(\.durationSeconds).reduce(0, +)
        let secondDuration = secondBuckets.map(\.durationSeconds).reduce(0, +)

        let firstRate = firstBuckets.map(\.distance).reduce(0, +) / firstDuration
        let secondRate = secondBuckets.map(\.distance).reduce(0, +) / secondDuration
        guard firstRate > 0 else { return nil }
        return secondRate / firstRate
    }

    /// 前半・後半それぞれに最低限必要な長さ（秒）。5分5秒の記録だと後半が最後の5秒だけになり、
    /// 練習を終えて歩いた数秒で「後半に落ちた」と判定されていた（2026-11-08）
    static let minHalfSeconds: TimeInterval = 120

    /// 前半と後半（区間の数の半分で区切る）の両方が `minHalfSeconds` 以上あるか。
    /// スタミナ低下率と前後半の平均心拍で同じ条件を使う
    static func hasComparableHalves(_ buckets: [TimeSeriesBucket]) -> Bool {
        guard buckets.count >= 2 else { return false }
        let mid = buckets.count / 2
        let firstDuration = buckets[0..<mid].map(\.durationSeconds).reduce(0, +)
        let secondDuration = buckets[mid...].map(\.durationSeconds).reduce(0, +)
        return firstDuration >= minHalfSeconds && secondDuration >= minHalfSeconds
    }

    /// サード別滞在割合を計算（守備/中盤/攻撃、永続化しない）
    static func computeThirdRatios(
        gpsData: GPSData,
        field: Field,
        orientation: CourtOrientation
    ) -> (defensive: Double, middle: Double, attacking: Double) {
        var defensiveCount = 0
        var middleCount    = 0
        var attackingCount = 0

        for coord in field.dwellCoordinates(of: gpsData.points, orientation: orientation) {
            let fy = coord.y
            let length = field.dimensions.length
            if fy < length / 3 {
                defensiveCount += 1
            } else if fy < length * 2 / 3 {
                middleCount += 1
            } else {
                attackingCount += 1
            }
        }

        let total = defensiveCount + middleCount + attackingCount
        guard total > 0 else { return (0, 0, 0) }
        return (
            defensive: Double(defensiveCount) / Double(total) * 100,
            middle:    Double(middleCount)    / Double(total) * 100,
            attacking: Double(attackingCount) / Double(total) * 100
        )
    }

    // MARK: - Style Sync Analysis

    /// プロスタイルを2段階で診断する
    /// - ステップ1: ヒートマップの空間類似度のみでポジション（カテゴリ）を判定
    /// - ステップ2: 判定済みポジション内のスタイルを、スタッツ類似度50% + サード滞在比率50%でタイプ判定。
    ///   スタッツはスプリント（45分あたり）と最高速度。アジリティは使わない（技術実装仕様書 §18、2026-12-23）
    /// セッションに設定したポジションで、ステップ1の候補を絞る（docs/統計推移仕様書.md §5.6）。GK の手動設定は nil
    static func computeStyleSync(
        gpsData: GPSData,
        field: Field,
        orientation: CourtOrientation,
        position sessionPosition: PlayingPosition?,
        positionSource: PositionSource?,
        sprintCount: Int,
        duration: TimeInterval,
        maxSpeed: Double
    ) -> StyleSyncDiagnosis? {
        guard !gpsData.points.isEmpty else { return nil }
        let candidates = styleSyncCandidates(position: sessionPosition, positionSource: positionSource)
        guard candidates?.isEmpty != true else { return nil }

        let userGrid    = computeHeatmapGrid(gpsData: gpsData, field: field, orientation: orientation)
        // スプリントは記録の長さに関係なく比べられるよう45分あたりに直す（レーダーと同じ換算）。
        // 基準の15回/45分は、以前の基準（1試合30回）を45分あたりにした値
        let halves      = max(duration / 60.0, 1.0) / 45.0
        let userSprint  = min(Double(sprintCount) / halves / ProStyle.sprintsPer45Full, 1.0)
        let userSpeed   = min(maxSpeed / 8.0, 1.0)
        let userThirds  = computeThirdRatios(gpsData: gpsData, field: field, orientation: orientation)

        // ステップ1: ヒートマップ（空間類似度）のみでポジションを判定
        let spatialByStyle: [(style: ProStyle, spatialSim: Double)] = ProStyle.all.map { style in
            (style, spatialSimilarity(userGrid, style: style))
        }
        let positionScoreByCategory = Dictionary(grouping: spatialByStyle, by: { $0.style.category })
            .mapValues { entries in entries.map(\.spatialSim).max() ?? 0 }
            .filter { candidates?.contains($0.key) ?? true }
        guard let topCategory = positionScoreByCategory.max(by: { $0.value < $1.value }) else { return nil }
        let position = PositionSyncResult(category: topCategory.key, positionScore: topCategory.value * 100.0)

        // ステップ2: 判定済みポジション内で、スタッツ類似度50% + サード滞在比率50%でタイプを判定
        let typeResults = ProStyle.all
            .filter { $0.category == topCategory.key }
            .map { style -> StyleSyncResult in
                let sprintScore  = max(0.0, 1.0 - abs(userSprint  - style.sprintTarget)  * 2)
                let speedScore   = max(0.0, 1.0 - abs(userSpeed   - style.maxSpeedTarget) * 2)
                let statsSim     = (sprintScore + speedScore) / 2.0

                let defScore = max(0.0, 1.0 - abs(userThirds.defensive / 100.0 - style.defensiveThird) * 2)
                let midScore = max(0.0, 1.0 - abs(userThirds.middle    / 100.0 - style.middleThird)    * 2)
                let attScore = max(0.0, 1.0 - abs(userThirds.attacking / 100.0 - style.attackingThird) * 2)
                let thirdSim = (defScore + midScore + attScore) / 3.0

                let typeSim = statsSim * 0.5 + thirdSim * 0.5
                return StyleSyncResult(style: style, syncRate: typeSim * 100.0)
            }
            .sorted { $0.syncRate > $1.syncRate }

        return StyleSyncDiagnosis(position: position, typeResults: typeResults)
    }

    /// 診断のステップ1で選べるポジション。nil は全ポジション、空は診断しない（GK のスタイルがないため）。
    /// WB はヒートマップで SB・WG と見分けられないので、自動の WB ルールで WB になった場合も2つに絞る
    private static func styleSyncCandidates(
        position: PlayingPosition?,
        positionSource: PositionSource?
    ) -> Set<PlayingPosition>? {
        if position == .wb { return [.sb, .wg] }
        guard positionSource == .manual, let position else { return nil }
        return position == .gk ? [] : [position]
    }

    // MARK: - Position Estimation（docs/統計推移仕様書.md §5・§6）

    /// 推定・高さの計算に必要な、フィールド内にいた秒数（dwellCoordinates の点は1秒に1つ）
    static let minPointsForPositionAnalysis = 60

    /// ポジション推定専用テンプレート（§5.2）。既存の generateIdealHeatmap は守備・中盤・攻撃の
    /// 3ゾーン中心に分布を置く方式で「ゴール前だけに集中する」分布を表せないため、縦方向の中心を直接指定する。
    /// WB はヒートマップで SB・WG と見分けられないため作らない
    private struct PositionTemplate {
        let position: PlayingPosition
        let rowCenters: [(row: Double, weight: Double)]  // row=0: 自陣ゴールライン, 27: 敵陣ゴールライン
        let sigmaRow: Double
        let lateralBias: Double
        let sigmaCol: Double
    }

    private static let positionTemplates: [PositionTemplate] = [
        PositionTemplate(position: .gk, rowCenters: [(1.0, 1.0)], sigmaRow: 1.8, lateralBias: 0.0, sigmaCol: 4.0),
    ]

    /// ヒートマップの空間類似度からポジションを推定する（§5.1）。WB は返さない。
    /// フィールド内の点が足りなければ nil
    static func predictPosition(gpsData: GPSData, field: Field, orientation: CourtOrientation) -> PlayingPosition? {
        let coords = field.dwellCoordinates(of: gpsData.points, orientation: orientation)
        guard coords.count >= minPointsForPositionAnalysis else { return nil }

        let userGrid = computeHeatmapGrid(gpsData: gpsData, field: field, orientation: orientation)
        var scores: [PlayingPosition: Double] = [:]
        for style in ProStyle.all {
            let sim = spatialSimilarity(userGrid, style: style)
            scores[style.category] = max(scores[style.category] ?? 0, sim)
        }
        for template in positionTemplates {
            let sim = cosineSimilarity(userGrid, generateTemplateHeatmap(template))
            scores[template.position] = max(scores[template.position] ?? 0, sim)
        }
        return scores.max(by: { $0.value < $1.value })?.key
    }

    /// ポジションの高さ（§6）。0% = 自陣ゴールライン、100% = 敵陣ゴールライン。
    /// 長くいた場所ほど重く数える。フィールド内にいた時間が足りなければ nil
    static func computePositionHeights(gpsData: GPSData, field: Field, orientation: CourtOrientation) -> (avg: Double, front: Double, back: Double)? {
        let coords = field.dwellCoordinates(of: gpsData.points, orientation: orientation)
        guard coords.count >= minPointsForPositionAnalysis else { return nil }

        let heights = coords
            .map { $0.y / field.dimensions.length * 100 }
            .sorted()
        let avg = heights.reduce(0, +) / Double(heights.count)
        // 最大値・最小値だと GPS の誤差1点に引っ張られるため 95・5 パーセンタイル
        let frontIndex = Int((Double(heights.count - 1) * 0.95).rounded())
        let backIndex = Int((Double(heights.count - 1) * 0.05).rounded())
        return (avg, heights[frontIndex], heights[backIndex])
    }

    /// WB ルール（§5.3）を適用した position を返す。.manual のセッションはそのまま。
    /// estimatedPosition が SB・WG で、そのセッションより前の日時で最も新しい手動設定が WB なら WB にする
    static func applyingWingBackRule(to sessions: [TrainingSession]) -> [TrainingSession] {
        // 分割で置き換えられた元セッションは一覧に出ないため、手動設定の参照元にしない
        let manualSessions = sessions
            .filter { $0.positionSource == .manual && !$0.isSupersededBySplit }
            .sorted { $0.date < $1.date }

        return sessions.map { session in
            guard session.positionSource != .manual else { return session }
            var updated = session
            if session.estimatedPosition != nil { updated.positionSource = .auto }
            let latestManual = manualSessions.last(where: { $0.date < session.date })
            if let estimated = session.estimatedPosition,
               estimated == .sb || estimated == .wg,
               latestManual?.position == .wb {
                updated.position = .wb
            } else {
                updated.position = session.estimatedPosition
            }
            return updated
        }
    }

    /// GPSデータから28×40のヒートマップグリッドを生成（コサイン類似度計算用）
    private static func computeHeatmapGrid(
        gpsData: GPSData,
        field: Field,
        orientation: CourtOrientation
    ) -> [[Double]] {
        let gridRows = 28  // fy方向（守備→攻撃）
        let gridCols = 40  // fx方向（左→右）
        var grid = Array(repeating: Array(repeating: 0.0, count: gridCols), count: gridRows)
        let sigma: Double = 1.5
        let kernelRadius  = 4

        for coord in field.dwellCoordinates(of: gpsData.points, orientation: orientation) {
            let row = Int((coord.y / field.dimensions.length) * Double(gridRows)).clamped(to: 0..<gridRows)
            let col = Int((coord.x / field.dimensions.width)  * Double(gridCols)).clamped(to: 0..<gridCols)
            for dr in -kernelRadius...kernelRadius {
                for dc in -kernelRadius...kernelRadius {
                    let r = row + dr; let c = col + dc
                    guard r >= 0, r < gridRows, c >= 0, c < gridCols else { continue }
                    let d = sqrt(Double(dr * dr + dc * dc))
                    grid[r][c] += exp(-(d * d) / (2.0 * sigma * sigma))
                }
            }
        }
        return grid
    }

    /// 理想ヒートマップのアウトサイドの置き方
    private enum IdealHeatmapSide {
        case both   // 左右対称
        case left   // 左サイドだけ
        case right  // 右サイドだけ
    }

    /// MF の理想ヒートマップを左右にずらすマス数（フィールド幅の1割）
    private static let midfielderShiftCols = 4.0

    /// スタイルごとの理想ヒートマップ。計算結果は変わらないので一度だけ作る。
    /// 選手は片側のサイドでプレーするため、SB・WG は左右で別の絵にする（左右対称だと中央が濃くなる）。
    /// MF は左右どちらかに寄ってプレーする場合があるので、中央の絵に左右へずらした絵を加える
    private static let idealHeatmapsByStyleId: [String: [[[Double]]]] = Dictionary(
        uniqueKeysWithValues: ProStyle.all.map { style in
            let heatmaps: [[[Double]]]
            switch style.category {
            case .sb, .wg:
                heatmaps = [
                    generateIdealHeatmap(style: style, side: .left),
                    generateIdealHeatmap(style: style, side: .right)
                ]
            case .mf:
                heatmaps = [
                    generateIdealHeatmap(style: style),
                    generateIdealHeatmap(style: style, shiftCols: -midfielderShiftCols),
                    generateIdealHeatmap(style: style, shiftCols: midfielderShiftCols)
                ]
            default:
                heatmaps = [generateIdealHeatmap(style: style)]
            }
            return (style.id, heatmaps)
        }
    )

    /// スタイルの理想ヒートマップのうち、最も近いものとのコサイン類似度
    private static func spatialSimilarity(_ userGrid: [[Double]], style: ProStyle) -> Double {
        (idealHeatmapsByStyleId[style.id] ?? [])
            .map { cosineSimilarity(userGrid, $0) }
            .max() ?? 0
    }

    /// スタイル定義から理想ヒートマップを生成
    private static func generateIdealHeatmap(
        style: ProStyle,
        side: IdealHeatmapSide = .both,
        shiftCols: Double = 0
    ) -> [[Double]] {
        let gridRows = 28  // fy方向（row=0: 守備, row=27: 攻撃）
        let gridCols = 40  // fx方向（col=0: 左, col=39: 右）
        var grid = Array(repeating: Array(repeating: 0.0, count: gridCols), count: gridRows)

        // ゾーン中心（row方向、27を3分割）
        let defCenter = 4.5;  let midCenter = 13.5;  let attCenter = 22.5
        let sigmaRow = 2.0 + style.heatmapSpread * 6.0
        let sigmaCol = 3.0 + style.heatmapSpread * 8.0
        let centerCol = 19.5 + shiftCols  // フィールド横方向の中心
        let leftCol   = 5.0  + shiftCols
        let rightCol  = 34.0 + shiftCols
        let defensiveOutsideRatio = style.defensiveLateralBias ?? style.lateralBias

        for r in 0..<gridRows {
            for c in 0..<gridCols {
                let rD = Double(r); let cD = Double(c)
                // 縦方向: ゾーン比率でガウス重み。守備サードだけ横方向の比率が変わることがあるので分けて持つ
                let defW = style.defensiveThird * exp(-pow(rD - defCenter, 2) / (2 * sigmaRow * sigmaRow))
                let upperW = style.middleThird    * exp(-pow(rD - midCenter, 2) / (2 * sigmaRow * sigmaRow))
                           + style.attackingThird * exp(-pow(rD - attCenter, 2) / (2 * sigmaRow * sigmaRow))
                // 横方向: lateralBiasをそのまま「アウトサイド質量比率」として使用
                let ctrW  = exp(-pow(cD - centerCol, 2) / (2 * sigmaCol * sigmaCol))
                let leftW = exp(-pow(cD - leftCol,   2) / (2 * sigmaCol * sigmaCol))
                let rgtW  = exp(-pow(cD - rightCol,  2) / (2 * sigmaCol * sigmaCol))
                let outsideW: Double
                switch side {
                case .both:  outsideW = (leftW + rgtW) / 2.0
                case .left:  outsideW = leftW
                case .right: outsideW = rgtW
                }
                let defColW = (1.0 - defensiveOutsideRatio) * ctrW + defensiveOutsideRatio * outsideW
                let upperColW = (1.0 - style.lateralBias) * ctrW + style.lateralBias * outsideW
                grid[r][c] = defW * defColW + upperW * upperColW
            }
        }
        let mx = grid.flatMap { $0 }.max() ?? 1.0
        if mx > 0 { for r in 0..<gridRows { for c in 0..<gridCols { grid[r][c] /= mx } } }
        return grid
    }

    /// 推定専用テンプレートから理想ヒートマップを生成（横方向の重みは generateIdealHeatmap の左右対称と同じ式）
    private static func generateTemplateHeatmap(_ template: PositionTemplate) -> [[Double]] {
        let gridRows = 28
        let gridCols = 40
        var grid = Array(repeating: Array(repeating: 0.0, count: gridCols), count: gridRows)
        let centerCol = 19.5
        let sigmaRow = template.sigmaRow
        let sigmaCol = template.sigmaCol

        for r in 0..<gridRows {
            for c in 0..<gridCols {
                let rD = Double(r); let cD = Double(c)
                let rowW = template.rowCenters.reduce(0.0) { sum, center in
                    sum + center.weight * exp(-pow(rD - center.row, 2) / (2 * sigmaRow * sigmaRow))
                }
                let outsideRatio = template.lateralBias
                let ctrW  = exp(-pow(cD - centerCol, 2) / (2 * sigmaCol * sigmaCol))
                let leftW = exp(-pow(cD - 5.0,       2) / (2 * sigmaCol * sigmaCol))
                let rgtW  = exp(-pow(cD - 34.0,      2) / (2 * sigmaCol * sigmaCol))
                let colW = (1.0 - outsideRatio) * ctrW + outsideRatio * (leftW + rgtW) / 2.0
                grid[r][c] = rowW * colW
            }
        }
        let mx = grid.flatMap { $0 }.max() ?? 1.0
        if mx > 0 { for r in 0..<gridRows { for c in 0..<gridCols { grid[r][c] /= mx } } }
        return grid
    }

    /// 2Dグリッドのコサイン類似度 (0-1)
    private static func cosineSimilarity(_ a: [[Double]], _ b: [[Double]]) -> Double {
        let aFlat = a.flatMap { $0 }
        let bFlat = b.flatMap { $0 }
        guard aFlat.count == bFlat.count else { return 0 }
        let dot  = zip(aFlat, bFlat).reduce(0.0) { $0 + $1.0 * $1.1 }
        let magA = sqrt(aFlat.reduce(0.0) { $0 + $1 * $1 })
        let magB = sqrt(bFlat.reduce(0.0) { $0 + $1 * $1 })
        guard magA > 0, magB > 0 else { return 0 }
        return dot / (magA * magB)
    }

    // MARK: - Player Radar Analysis

    /// 4軸のレーダーチャートデータとプレイヤータイプを計算する（技術実装仕様書 §17.2、2026-11-08見直し）
    ///
    /// 値はすべて「45分あたり」に換算し、満点は世界トップの選手の最高値にする（プロと直接比べられるように）。
    /// 短い練習は1分あたりの値が高く出やすいが、それは構わない（ユーザー決定）。
    ///   走力      : 6,850m/45分（キミッヒ選手 1試合13.73km）
    ///   高速ランニング: 630m/45分（プレミアリーグのサイドハーフ 1試合 1,049±106m の平均＋2SD）
    ///   スプリント  : 33回/45分（Jリーグ 前田大然選手 1試合66回）
    ///   最高速度    : 37.4km/h（プレミアリーグ公式記録 ファン・デ・フェン選手 37.38km/h）
    static func computePlayerRadar(
        totalDistance: Double,
        duration: TimeInterval,
        highSpeedDistance: Double?,
        sprintCount: Int,
        maxSpeed: Double
    ) -> PlayerRadarData {
        let halves = max(duration / 60.0, 1.0) / 45.0
        let distancePer45  = totalDistance / halves
        let highSpeedPer45 = (highSpeedDistance ?? 0) / halves
        let sprintsPer45   = Double(sprintCount) / halves
        let topSpeedKmh    = maxSpeed * 3.6

        let scores: [Double] = [
            min(distancePer45 / RadarMax.distancePer45, 1.0),
            min(highSpeedPer45 / RadarMax.highSpeedPer45, 1.0),
            min(sprintsPer45 / RadarMax.sprintsPer45, 1.0),
            min(topSpeedKmh / RadarMax.topSpeedKmh, 1.0),
        ]
        let overall = scores.reduce(0, +) / Double(scores.count) * 100.0
        let types: [PlayerType] = [.longRunner, .hardWorker, .sprinter, .speedster]
        let maxIdx = scores.indices.max(by: { scores[$0] < scores[$1] }) ?? 0

        return PlayerRadarData(
            distance: scores[0],
            highSpeed: scores[1],
            sprint: scores[2],
            topSpeed: scores[3],
            distancePer45: distancePer45,
            highSpeedPer45: highSpeedPer45,
            sprintsPer45: sprintsPer45,
            topSpeedKmh: topSpeedKmh,
            playerType: types[maxIdx],
            overallScore: overall
        )
    }

    /// 保存済みのセッションの値からレーダーを計算する
    static func computePlayerRadar(for session: TrainingSession) -> PlayerRadarData {
        computePlayerRadar(
            totalDistance: session.totalDistance,
            duration: session.duration,
            highSpeedDistance: session.highSpeedDistance,
            sprintCount: session.sprintCount ?? 0,
            maxSpeed: session.maxSpeed
        )
    }

    /// レーダーの満点（世界トップの選手の最高値、45分あたり）。根拠は computePlayerRadar のコメントと §17.2
    enum RadarMax {
        static let distancePer45: Double = 6_850
        static let highSpeedPer45: Double = 630
        static let sprintsPer45: Double = 33
        static let topSpeedKmh: Double = 37.4
    }

    // MARK: - 高速ランニング（§13.4.A）

    /// 年齢・性別に応じた高速ランニングの基準（m/s）。16〜39歳は FIFA の区切り（男子 20km/h・女子 19km/h）。
    /// ほかの年代はスプリントの基準と同じ速さに高速ランニングの割合（男子 53.2%・女子 55.4%）を掛けた値
    static func highSpeedThreshold(age: Int?, gender: Gender?) -> Double {
        let kmh: Double
        switch (gender ?? .male, age ?? 25) {
        case (.female, ..<12):   kmh = 12.5
        case (.female, 12):      kmh = 14.5
        case (.female, 13..<16): kmh = 17.5
        case (.female, 16..<40): kmh = 19.0
        case (.female, 40..<50): kmh = 13.5
        case (.female, 50..<60): kmh = 13.0
        case (.female, 60..<70): kmh = 12.0
        case (.female, _):       kmh = 10.5

        case (_, ..<12):   kmh = 12.5
        case (_, 12):      kmh = 14.5
        case (_, 13):      kmh = 15.5
        case (_, 14..<16): kmh = 16.0
        case (_, 16..<40): kmh = 20.0
        case (_, 40..<50): kmh = 14.5
        case (_, 50..<60): kmh = 14.0
        case (_, 60..<70): kmh = 13.0
        case (_, _):       kmh = 12.0
        }
        return kmh / 3.6
    }

    /// 高速ランニングの基準以上の速さで走った距離（m）。速度は外れ値を除いた値（§1.8）、距離は位置から計算する
    static func computeHighSpeedDistance(_ rawPoints: [GPSPoint]) -> Double {
        let points = removingSpeedSpikes(rawPoints)
        guard points.count >= 2 else { return 0 }
        let threshold = highSpeedThreshold(
            age: UserProfileManager.shared.age,
            gender: UserProfileManager.shared.profile.gender
        )
        var distance = 0.0
        for i in 1..<points.count where points[i].speed >= threshold {
            let a = CLLocation(latitude: points[i - 1].latitude, longitude: points[i - 1].longitude)
            let b = CLLocation(latitude: points[i].latitude, longitude: points[i].longitude)
            distance += a.distance(from: b)
        }
        return distance
    }

    // MARK: - AI監督フィードバック（§20.2）

    /// AI監督フィードバック用のセッションサマリーテキストを生成する。
    /// GPS生データは渡さず、既に計算済みの統計値をテキストに整形するだけで、
    /// 新たな計算は行わない（§20.2）。
    static func buildFeedbackSummaryText(
        session: TrainingSession,
        thirdRatios: (defensive: Double, middle: Double, attacking: Double),
        staminaDropRate: Double?,
        radar: PlayerRadarData,
        sprintCount: Int,
        heartRate: HeartRateSummary?,
        heartRateHalves: (first: Double, second: Double)?
    ) -> String {
        let minutes = max(session.duration / 60.0, 1.0)

        var lines: [String] = []
        lines.append(String(format: "- 実施時間: %.0f分", minutes))
        lines.append(String(
            format: "- 総移動距離: %dm（1分あたり約%dm。実施時間が短いセッションもあるため、量的指標は必ずこの実施時間を基準に判断すること）",
            Int(session.totalDistance), Int(session.totalDistance / minutes)
        ))
        lines.append(String(format: "- 最高速度: %.1f m/s", session.maxSpeed))
        lines.append(String(format: "- 平均速度: %.1f m/s", session.avgSpeed))
        lines.append("- スプリント回数: \(sprintCount)回")
        lines.append(String(
            format: "- サード別滞在割合: 守備%.0f%% / 中盤%.0f%% / 攻撃%.0f%%",
            thirdRatios.defensive, thirdRatios.middle, thirdRatios.attacking
        ))
        if let staminaDropRate {
            lines.append(String(
                format: "- 後半の運動量: 前半比%.0f%%（後半平均/前半平均の走行距離比）",
                staminaDropRate * 100
            ))
        }
        // 心拍（技術実装仕様書 §25.8）
        if let heartRate {
            lines.append(String(format: "- 心拍: 平均%.0f bpm / 最大%.0f bpm", heartRate.averageBPM, heartRate.maxBPM))
            if heartRate.estimatedMaxHR != nil, heartRate.countedDuration > 0 {
                let zones = HeartRateZone.allCases.reversed().map { zone in
                    String(format: "%@ %.0f%%", zone.label, (heartRate.zoneDurations[zone] ?? 0) / heartRate.countedDuration * 100)
                }
                lines.append("- 心拍ゾーンの時間割合（推定最大心拍に対し、Z5=90%以上、Z4=80〜90%、Z3=70〜80%、Z2=60〜70%、Z1=50〜60%、安静=50%未満）: " + zones.joined(separator: " / "))
            }
        }
        if let heartRateHalves {
            lines.append(String(
                format: "- 平均心拍の前後半比較: 前半%.0f bpm / 後半%.0f bpm",
                heartRateHalves.first, heartRateHalves.second
            ))
        }
        lines.append("- プレイヤータイプ: \(radar.playerType.rawValue)（総合スコア\(Int(radar.overallScore))点）")
        return lines.joined(separator: "\n")
    }

    // MARK: - Heart Rate Intensity Analysis

    /// 年齢から最大心拍数を推定
    /// 49歳以下: 標準式 (220 - age)  /  50歳以上: Tanaka式 (208 - 0.7 × age)
    static func maxHeartRate(age: Int) -> Double {
        if age < 50 {
            return Double(220 - age)
        } else {
            return 208.0 - 0.7 * Double(age)
        }
    }

    /// 心拍の列から高強度割合・高強度スプリント回数を計算（技術実装仕様書 §25.3）。
    /// 高強度割合は点の数ではなく時間で数える（Z4＋Z5 の時間 ÷ 数えた時間）
    /// - Returns: (highIntensityRatio: 0–100%, highIntensitySprintCount)
    ///   心拍の記録がない、または時間で数えられる区間がない場合は nil を返す
    static func computeHeartRateIntensity(
        gpsPoints: [GPSPoint],
        heartRateSamples: [HeartRateSample]?,
        age: Int
    ) -> (highIntensityRatio: Double, highIntensitySprintCount: Int)? {
        let series = HeartRateAnalysis.series(heartRateSamples: heartRateSamples, points: gpsPoints)
        guard let ratio = HeartRateAnalysis.summarize(series, age: age)?.highIntensityRatio else { return nil }

        // 高強度スプリント回数：スプリント区間の時間内の心拍の平均が 80%maxHR 以上の区間を数える
        let threshold = maxHeartRate(age: age) * HeartRateZone.z4.lowerRatio
        let highIntensitySprints = computeSprintSegments(gpsPoints).filter { seg in
            guard let avgHR = HeartRateAnalysis.averageBPM(
                in: series,
                from: gpsPoints[seg.startIndex].timestamp,
                to: gpsPoints[seg.endIndex].timestamp
            ) else { return false }
            return avgHR >= threshold
        }.count

        return (highIntensityRatio: ratio, highIntensitySprintCount: highIntensitySprints)
    }

    /// GPS速度からスプリント区間を検出して返す（非永続化・毎回再計算）
    static func computeSprintSegments(_ rawPoints: [GPSPoint]) -> [SprintSegment] {
        // 点の数・順序は変わらないので、返すインデックスは元の点列にもそのまま使える
        let gpsPoints = removingSpeedSpikes(rawPoints)
        let threshold = sprintThreshold(
            age: UserProfileManager.shared.age,
            gender: UserProfileManager.shared.profile.gender
        )
        let endThreshold = threshold * 0.72
        let minDuration: TimeInterval = 1.0

        var segments: [SprintSegment] = []
        var sprintStart: Int? = nil

        for i in 0..<gpsPoints.count {
            let speed = gpsPoints[i].speed
            if sprintStart == nil && speed >= threshold {
                sprintStart = i
            } else if let start = sprintStart, speed < endThreshold {
                let duration = gpsPoints[i].timestamp.timeIntervalSince(gpsPoints[start].timestamp)
                if duration >= minDuration {
                    let maxSpeed = gpsPoints[start...i].map(\.speed).max() ?? 0
                    var dist = 0.0
                    for j in start..<i {
                        let a = gpsPoints[j], b = gpsPoints[j + 1]
                        let loc1 = CLLocation(latitude: a.latitude, longitude: a.longitude)
                        let loc2 = CLLocation(latitude: b.latitude, longitude: b.longitude)
                        dist += loc1.distance(from: loc2)
                    }
                    segments.append(SprintSegment(startIndex: start, endIndex: i,
                                                  maxSpeed: maxSpeed, distance: dist))
                }
                sprintStart = nil
            }
        }
        return segments
    }

    // MARK: - GPS点列の区間切り出し

    /// 経過秒（先頭点からの秒数）に対応する points 内インデックスを二分探索で返す
    static func gpsIndex(in points: [GPSPoint], atElapsed offset: TimeInterval) -> Int {
        guard let first = points.first else { return 0 }
        var lo = 0
        var hi = points.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if points[mid].timestamp.timeIntervalSince(first.timestamp) <= offset {
                lo = mid
            } else {
                hi = mid - 1
            }
        }
        return lo
    }

    /// from〜to（先頭点からの経過秒、[from, to]）の範囲でGPS点列を切り出す
    static func slicedPoints(_ points: [GPSPoint], from startOffset: TimeInterval, to endOffset: TimeInterval) -> [GPSPoint] {
        guard !points.isEmpty else { return [] }
        let startIndex = gpsIndex(in: points, atElapsed: startOffset)
        let endIndex = gpsIndex(in: points, atElapsed: endOffset)
        guard endIndex >= startIndex else { return [] }
        return Array(points[startIndex...endIndex])
    }

    /// GPS点列の部分区間から算出した全メトリクス（ドリルの自動分割・手動切り出しで共有）
    struct SegmentStats {
        let duration: TimeInterval
        let totalDistance: Double
        let maxSpeed: Double
        let avgSpeed: Double
        let sprintCount: Int
        let agilityTurnCount: Int
        let agilityScore: Int
        let staminaDrop: Double?
        let hrIntensityRatio: Double?
        let sprintSegments: [SprintSegment]
        let timeSeries: [TimeSeriesBucket]
        let hrIntensity: (highIntensityRatio: Double, highIntensitySprintCount: Int)?
    }

    /// points に対して全メトリクスを計算する。points.count < 2 なら nil（算出不可）。
    /// heartRateSamples は points と同じ時間の範囲に切り出したもの（HeartRateAnalysis.sliced）
    static func computeSegmentStats(points: [GPSPoint], heartRateSamples: [HeartRateSample]?) -> SegmentStats? {
        guard let first = points.first, let last = points.last, points.count >= 2 else { return nil }
        let duration = last.timestamp.timeIntervalSince(first.timestamp)
        let timeSeries = computeTimeSeries(gpsPoints: points)
        let totalDistance = timeSeries.map(\.distance).reduce(0, +)
        let maxSpeed = cleanedMaxSpeed(points)
        let avgSpeed = duration > 0 ? totalDistance / duration : 0
        let sprintSegments = computeSprintSegments(points)
        let staminaDrop = computeStaminaDropRate(buckets: timeSeries)
        let hrIntensity = UserProfileManager.shared.age.flatMap {
            computeHeartRateIntensity(gpsPoints: points, heartRateSamples: heartRateSamples, age: $0)
        }
        let agilityEvents = detectAgilityEventsFromGPS(points)
        let agilityScore: Int
        if agilityEvents.isEmpty {
            agilityScore = 0
        } else {
            let avgAngle = agilityEvents.map(\.magnitude).reduce(0, +) / Double(agilityEvents.count)
            agilityScore = max(0, min(100, Int((avgAngle - 60.0) / 120.0 * 100)))
        }

        return SegmentStats(
            duration: duration, totalDistance: totalDistance, maxSpeed: maxSpeed, avgSpeed: avgSpeed,
            sprintCount: sprintSegments.count, agilityTurnCount: agilityEvents.count, agilityScore: agilityScore,
            staminaDrop: staminaDrop, hrIntensityRatio: hrIntensity?.highIntensityRatio,
            sprintSegments: sprintSegments, timeSeries: timeSeries, hrIntensity: hrIntensity
        )
    }

    // MARK: - Drill Split (ドリル自動分割)

    /// セッションに対し、フィールド境界の外＋低速度の滞留からドリル休憩を自動検出する。
    /// セッションに既に fieldId が紐付いていればそのフィールドを優先的に使い、
    /// 未紐付けなら GPS 点列からの自動判定（`detectField`）にフォールバックする。
    /// フィールドが特定できない、または休憩が2区間未満（=分割不要）の場合は何もしない。
    ///
    /// Watch→iPhone転送直後だけでなく、フィールドが後から登録・更新された場合や
    /// セッションに手動でフィールドが紐付けられた場合にも再実行される（`reanalyzeSessionsForDrillSplits`,
    /// `updateFieldId` から呼ばれる）。転送時点でフィールド未登録だと最初の解析は何も検出できないため。
    func analyzeForDrillSplits(sessionId: String) {
        guard let session = sessions.first(where: { $0.id == sessionId }),
              let gpsData = getGPSData(for: sessionId) else { return }

        let field: Field?
        if let fieldId = session.fieldId {
            field = FieldManager.shared.getField(by: fieldId)
        } else {
            field = FieldManager.shared.detectField(for: gpsData.points)
        }
        guard let field else { return }

        let breaks = DrillSplitDetector.detectBreaks(points: gpsData.points, field: field)
        let ranges = DrillSplitDetector.segmentRanges(totalDuration: session.duration, breaks: breaks)
        guard ranges.count >= 2 else { return }

        setPendingSplitBreaks(for: sessionId, breaks: breaks)
        print("🏃 ドリル自動分割候補を検出: sessionId=\(sessionId) 検出本数=\(ranges.count)")
    }

    /// まだドリル分割を解析していない（=一度も検出されなかった、または対象フィールド未登録だった）
    /// セッションをまとめて再解析する。フィールドの新規登録・更新のたびに呼ばれる。
    func reanalyzeSessionsForDrillSplits() {
        for session in sessions where session.pendingSplitBreaks == nil && !session.isSupersededBySplit {
            analyzeForDrillSplits(sessionId: session.id)
        }
    }

    /// ドリル自動分割の検出結果を保存（コーチの確認待ち）
    func setPendingSplitBreaks(for sessionId: String, breaks: [DrillBreakInterval]) {
        guard let index = sessions.firstIndex(where: { $0.id == sessionId }) else { return }
        sessions[index].pendingSplitBreaks = breaks
        persistSessions()
    }

    /// 検出された分割候補を破棄し、1本のセッションのまま残す
    func dismissPendingSplit(for sessionId: String) {
        guard let index = sessions.firstIndex(where: { $0.id == sessionId }) else { return }
        sessions[index].pendingSplitBreaks = nil
        persistSessions()
    }

    /// 検出されたドリル分割を確定する（自動分割の確認画面から呼ばれる）
    func confirmDrillSplit(for sessionId: String) async {
        guard let original = sessions.first(where: { $0.id == sessionId }),
              let breaks = original.pendingSplitBreaks, !breaks.isEmpty else { return }

        let ranges = DrillSplitDetector.segmentRanges(totalDuration: original.duration, breaks: breaks)
        guard ranges.count >= 2 else {
            dismissPendingSplit(for: sessionId)
            return
        }

        await applyDrillSplit(for: sessionId, ranges: ranges)
    }

    /// ドリル区間ごとに生トレースを切り出し、それぞれを独立した TrainingSession として
    /// 保存・Supabaseアップロードする（自動分割と手動切り出しで共通）。元の結合セッションは削除せず
    /// supersededBySplit フラグでソフト除外する（分割ミスがあった場合に復旧可能にするため）。
    /// 1本だけの切り出しは元の記録の範囲を直しただけなので、名前は元のままにする
    func applyDrillSplit(for sessionId: String, ranges: [(start: TimeInterval, end: TimeInterval)]) async {
        guard let original = sessions.first(where: { $0.id == sessionId }),
              let rawGPS = getGPSData(for: sessionId),
              !ranges.isEmpty else { return }

        for (i, range) in ranges.enumerated() {
            let points = SessionDataManager.slicedPoints(rawGPS.points, from: range.start, to: range.end)
            let heartRateSamples = HeartRateAnalysis.sliced(rawGPS.heartRateSamples, toRangeOf: points)
            guard let stats = SessionDataManager.computeSegmentStats(
                points: points, heartRateSamples: heartRateSamples
            ) else { continue }

            // 入れ替えが範囲の外なら、そのドリルの向きに固定する
            let orientation = original.courtOrientation.clipped(
                from: points.first?.timestamp ?? original.date,
                to: points.last?.timestamp ?? original.date
            )

            // 平均心拍・最大心拍は saveSession が切り出した心拍の列から計算する（§25.4）。
            // 消費カロリーはセッション全体の累計値でしか記録されておらず、
            // ドリルごとに正確な値を算出できないため、意図的に設定しない

            let newSession = TrainingSession(
                userId: original.userId,
                teamId: original.teamId,
                fieldId: original.fieldId,
                name: ranges.count == 1 ? original.name : "\(original.name) - ドリル\(i + 1)",
                date: original.date.addingTimeInterval(range.start),
                duration: stats.duration,
                visibility: original.visibility,
                totalDistance: stats.totalDistance,
                maxSpeed: stats.maxSpeed,
                avgSpeed: stats.avgSpeed,
                isFlipped: orientation.isFlipped,
                courtSwitchDate: orientation.switchDate,
                staminaDrop: stats.staminaDrop,
                hrIntensityRatio: stats.hrIntensityRatio,
                splitFromSessionId: original.id,
                reflection: original.reflection
            )

            // saveSession が GPS データから sprintCount / agility を再計算して確定させる
            saveSession(
                newSession,
                gpsData: GPSData(sessionId: newSession.id, points: points, heartRateSamples: heartRateSamples)
            )

        }

        if let index = sessions.firstIndex(where: { $0.id == sessionId }) {
            sessions[index].supersededBySplit = true
            sessions[index].pendingSplitBreaks = nil
            persistSessions()
        }
        print("✅ ドリル分割確定完了: 元sessionId=\(sessionId) 分割数=\(ranges.count)")
    }

    /// ドリル分割を元に戻す。分割で作られたセッション（ドリルN）をすべて削除し、
    /// 元の結合セッションのsupersededBySplitを解除して一覧・平均計算に復帰させる
    func restoreSplit(originalSessionId: String) {
        // 先にsupersededBySplitを解除しておく。deleteSession側の「最後の1本を消したら元セッションも
        // 道連れで削除する」カスケードは isSupersededBySplit を条件にしているため、先に解除しておくことで
        // 以下のループで最後のドリルを削除した際に元セッションが誤って削除されるのを防ぐ
        if let index = sessions.firstIndex(where: { $0.id == originalSessionId }) {
            sessions[index].supersededBySplit = nil
            persistSessions()
        }

        let splitSessions = sessions.filter { $0.splitFromSessionId == originalSessionId }
        for splitSession in splitSessions {
            deleteSession(splitSession)
        }

        print("↩️ ドリル分割を元に戻しました: 元sessionId=\(originalSessionId) 削除したドリル数=\(splitSessions.count)")
    }

    /// このセッションを削除すると、分割グループの最後の1本のため元の結合セッションも
    /// 道連れで削除されることになるか（削除前の確認UIで使う）
    func deletingSessionWouldAlsoDeleteOriginal(_ session: TrainingSession) -> Bool {
        guard let splitFromSessionId = session.splitFromSessionId,
              let original = sessions.first(where: { $0.id == splitFromSessionId }),
              original.isSupersededBySplit else { return false }
        return !sessions.contains { $0.id != session.id && $0.splitFromSessionId == splitFromSessionId }
    }

    /// GPSデータを取得
    func getGPSData(for sessionId: String) -> GPSData? {
        if let cached = gpsDataCache[sessionId] {
            // キャッシュヒット: LRU 順を更新
            lruOrder.removeAll { $0 == sessionId }
            lruOrder.append(sessionId)
            return cached
        }

        // キャッシュミス: ファイルから読み込んでキャッシュに追加
        if let loaded = loadGPSData(sessionId: sessionId) {
            cacheGPSData(loaded, for: sessionId)
            return loaded
        }

        return nil
    }

    /// セッションを削除
    func deleteSession(_ session: TrainingSession) {
        let shouldCascadeDeleteOriginal = deletingSessionWouldAlsoDeleteOriginal(session)

        sessions.removeAll { $0.id == session.id }
        gpsDataCache.removeValue(forKey: session.id)
        lruOrder.removeAll { $0 == session.id }

        persistSessions()
        deleteGPSData(sessionId: session.id)
        deleteAgilityData(sessionId: session.id)

        print("🗑️ セッション削除: \(session.name)")

        // 分割グループの最後の1本だった場合、隠れて二度と復元できなくなる元セッションを
        // 残さないよう、元セッションもまとめて削除する
        if shouldCascadeDeleteOriginal, let splitFromSessionId = session.splitFromSessionId,
           let original = sessions.first(where: { $0.id == splitFromSessionId }) {
            deleteSession(original)
        }
    }

    // MARK: - iCloud Backup Setting

    /// iCloudバックアップの有効/無効を取得
    var isICloudBackupEnabled: Bool {
        UserDefaults.standard.bool(forKey: iCloudBackupEnabledKey)
    }

    /// iCloudバックアップの有効/無効を変更し、ディレクトリの設定を即時反映
    func setICloudBackupEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: iCloudBackupEnabledKey)
        updateBackupExclusion(excluded: !enabled)
    }

    // MARK: - Persistence (Sessions)

    private func persistSessions() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let encoded = try? encoder.encode(sessions) {
            UserDefaults.standard.set(encoded, forKey: sessionsKey)
        }
    }

    private func loadSessions() {
        guard let data = UserDefaults.standard.data(forKey: sessionsKey) else {
            print("📂 保存されたセッションなし")
            return
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let decoded = try? decoder.decode([TrainingSession].self, from: data) {
            sessions = decoded
            print("📂 \(sessions.count)件のセッションを読み込みました")
        }
    }

    // MARK: - Persistence (GPS Data — File System)

    private func persistGPSData(_ gpsData: GPSData) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(gpsData) else { return }
        let url = gpsFileURL(for: gpsData.sessionId)
        try? data.write(to: url, options: .atomic)
    }

    private func loadGPSData(sessionId: String) -> GPSData? {
        let url = gpsFileURL(for: sessionId)
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(GPSData.self, from: data)
    }

    private func deleteGPSData(sessionId: String) {
        // ファイルが存在しない場合は無視（エラーとして扱わない）
        try? FileManager.default.removeItem(at: gpsFileURL(for: sessionId))
    }

    // MARK: - Agility Data

    private var agilityDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport.appendingPathComponent("FootballGPS/agility", isDirectory: true)
    }

    private func agilityFileURL(for sessionId: String) -> URL {
        agilityDirectory.appendingPathComponent("agilitydata_\(sessionId).json")
    }

    private func ensureAgilityDirectoryExists() {
        let dir = agilityDirectory
        guard !FileManager.default.fileExists(atPath: dir.path) else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    private func saveAgilityData(_ data: AgilityData) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let encoded = try? encoder.encode(data) else { return }
        try? encoded.write(to: agilityFileURL(for: data.sessionId), options: .atomic)
    }

    func loadAgilityData(sessionId: String) -> AgilityData? {
        let url = agilityFileURL(for: sessionId)
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(AgilityData.self, from: data)
    }

    private func deleteAgilityData(sessionId: String) {
        try? FileManager.default.removeItem(at: agilityFileURL(for: sessionId))
    }

    /// Watch から受信した rawMotion JSON ファイルを受け取る
    /// アジリティ検出は GPS ベースに移行したため、ここでは受信ログのみ記録
    func processRawMotionFile(_ srcURL: URL, sessionId: String) {
        Task.detached(priority: .utility) {
            // srcURL は受信時に作った一時コピー。読み終わったら消す
            defer { try? FileManager.default.removeItem(at: srcURL) }
            guard let data = try? Data(contentsOf: srcURL),
                  let samples = try? JSONDecoder().decode([RawMotionSample].self, from: data) else {
                print("❌ rawMotion ファイル読み込み失敗: \(srcURL.lastPathComponent)")
                return
            }
            print("📳 rawMotion 受信: \(samples.count) サンプル (sessionId=\(sessionId)) ※アジリティはGPS判定済み")
        }
    }

    /// GPS 点列から方向転換イベントを検出
    ///
    /// 条件:
    ///   - 速度 ≥ 1.5 m/s（ジョギング以上）
    ///   - 方向変化角 ≥ 60°
    ///   - GPS精度 ≤ 20 m
    ///   - イベント間隔 ≥ 1.5 秒（連続誤検知防止）
    ///
    /// magnitude には方向変化角（度）を格納する。スコアは 60°=0, 180°=100 で線形換算。
    static func detectAgilityEventsFromGPS(_ points: [GPSPoint]) -> [AgilityEvent] {
        guard points.count >= 3 else { return [] }

        let minSpeed: Double        = 1.5   // m/s
        let minAngleDeg: Double     = 60.0  // 度
        let minEventInterval: TimeInterval = 1.5  // 秒
        let maxAccuracy: Double     = 20.0  // m
        let latToM: Double          = 111_000.0

        var events: [AgilityEvent] = []
        var lastEventTime: Date?   = nil

        for i in 1..<(points.count - 1) {
            let prev = points[i - 1]
            let curr = points[i]
            let next = points[i + 1]

            guard curr.horizontalAccuracy <= maxAccuracy else { continue }
            guard curr.speed >= minSpeed else { continue }
            if let last = lastEventTime,
               curr.timestamp.timeIntervalSince(last) < minEventInterval { continue }

            // 経度を実距離（m）に換算してから角度計算
            let lonToM = 111_000.0 * cos(curr.latitude * .pi / 180.0)
            let dx1 = (curr.longitude - prev.longitude) * lonToM
            let dy1 = (curr.latitude  - prev.latitude)  * latToM
            let dx2 = (next.longitude - curr.longitude) * lonToM
            let dy2 = (next.latitude  - curr.latitude)  * latToM

            let mag1 = sqrt(dx1 * dx1 + dy1 * dy1)
            let mag2 = sqrt(dx2 * dx2 + dy2 * dy2)
            guard mag1 > 0.1, mag2 > 0.1 else { continue }

            let cosAngle = min(max((dx1 * dx2 + dy1 * dy2) / (mag1 * mag2), -1.0), 1.0)
            let angleDeg = acos(cosAngle) * 180.0 / .pi

            guard angleDeg >= minAngleDeg else { continue }

            events.append(AgilityEvent(timestamp: curr.timestamp, magnitude: angleDeg))
            lastEventTime = curr.timestamp
        }

        print("📍 GPSアジリティ検出: \(events.count)回 (対象点数: \(points.count))")
        return events
    }

    /// B方式ヒステリシス検出: 開始閾値 2.5G / 終了閾値 0.5G が 0.5秒継続
    private static nonisolated func detectAgilityEventsFromRawMotion(_ samples: [RawMotionSample]) -> [AgilityEvent] {
        let startThreshold = 2.5
        let endThreshold = 0.5
        let quietDuration = 0.5

        var events: [AgilityEvent] = []
        var isInEvent = false
        var peakMagnitude = 0.0
        var peakTimestamp: TimeInterval = 0
        var quietStart: TimeInterval? = nil

        for sample in samples {
            let magnitude = sqrt(sample.x * sample.x + sample.y * sample.y + sample.z * sample.z)

            if isInEvent {
                if magnitude > peakMagnitude {
                    peakMagnitude = magnitude
                    peakTimestamp = sample.timestamp
                }
                if magnitude < endThreshold {
                    if let qs = quietStart {
                        if sample.timestamp - qs >= quietDuration {
                            events.append(AgilityEvent(
                                timestamp: Date(timeIntervalSince1970: peakTimestamp),
                                magnitude: peakMagnitude
                            ))
                            isInEvent = false
                            quietStart = nil
                            peakMagnitude = 0.0
                        }
                    } else {
                        quietStart = sample.timestamp
                    }
                } else {
                    quietStart = nil
                }
            } else {
                if magnitude > startThreshold {
                    isInEvent = true
                    peakMagnitude = magnitude
                    peakTimestamp = sample.timestamp
                    quietStart = nil
                }
            }
        }
        return events
    }

    // MARK: - GPS Directory

    private var gpsDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport.appendingPathComponent("FootballGPS/gps", isDirectory: true)
    }

    private func gpsFileURL(for sessionId: String) -> URL {
        gpsDirectory.appendingPathComponent("gpsdata_\(sessionId).json")
    }

    /// GPS ディレクトリを作成し、バックアップ除外設定を適用
    private func ensureGPSDirectoryExists() {
        let dir = gpsDirectory
        guard !FileManager.default.fileExists(atPath: dir.path) else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        updateBackupExclusion(excluded: !isICloudBackupEnabled)
    }

    /// iCloud バックアップ除外フラグを GPS ディレクトリに設定
    private func updateBackupExclusion(excluded: Bool) {
        var url = gpsDirectory
        var values = URLResourceValues()
        values.isExcludedFromBackup = excluded
        try? url.setResourceValues(values)
    }

    // MARK: - LRU Cache

    /// LRU キャッシュに GPS データを追加（最大3件を超えたら最古エントリを除去）
    private func cacheGPSData(_ gpsData: GPSData, for sessionId: String) {
        gpsDataCache[sessionId] = gpsData
        lruOrder.removeAll { $0 == sessionId }
        lruOrder.append(sessionId)

        while lruOrder.count > maxCacheSize {
            let evicted = lruOrder.removeFirst()
            gpsDataCache.removeValue(forKey: evicted)
        }
    }

    // MARK: - Migration (UserDefaults → File System)

    /// 旧 UserDefaults 形式の GPS データをファイルシステムへ移行
    private func migrateGPSDataIfNeeded() {
        guard !UserDefaults.standard.bool(forKey: migrationKey) else { return }

        let sessionIds = sessions.map { $0.id }

        // 移行すべき UserDefaults エントリが存在するか事前確認
        let idsToMigrate = sessionIds.filter {
            UserDefaults.standard.data(forKey: "gpsData_\($0)") != nil
        }

        guard !idsToMigrate.isEmpty else {
            // 移行対象なし（初回インストール等）: フラグだけ立てて完了
            UserDefaults.standard.set(true, forKey: migrationKey)
            return
        }

        isMigrating = true
        let gpsDir = gpsDirectory

        Task.detached(priority: .utility) { [idsToMigrate, gpsDir] in
            for sessionId in idsToMigrate {
                let udKey = "gpsData_\(sessionId)"
                // UserDefaults に保存された生 JSON データをそのままファイルへコピー
                guard let data = UserDefaults.standard.data(forKey: udKey) else { continue }

                let fileURL = gpsDir.appendingPathComponent("gpsdata_\(sessionId).json")
                guard (try? data.write(to: fileURL, options: .atomic)) != nil,
                      FileManager.default.fileExists(atPath: fileURL.path) else { continue }

                // 書き出し成功を確認してから UserDefaults を削除
                UserDefaults.standard.removeObject(forKey: udKey)
            }

            UserDefaults.standard.set(true, forKey: "gpsDataMigrationCompleted")

            await MainActor.run {
                SessionDataManager.shared.isMigrating = false
                print("✅ GPSデータのファイルシステム移行完了")
            }
        }
    }

    // MARK: - Utilities

    /// UserDefaultsから最新データを再読み込み（Pull-to-Refresh用）
    func reloadSessions() {
        loadSessions()
        print("🔄 セッション再読み込み完了: \(sessions.count)件")
    }

    /// セッションのフィールドIDを更新（ユーザーが手動選択したとき、または自動選択が成功したとき）
    func updateFieldId(for sessionId: String, fieldId: String) {
        guard let index = sessions.firstIndex(where: { $0.id == sessionId }) else { return }
        sessions[index].fieldId = fieldId
        persistSessions()
        print("✅ フィールド紐付け更新: sessionId=\(sessionId) -> fieldId=\(fieldId)")

        refreshPositionMetrics(for: sessionId)

        // フィールドが判明したことで、未解析だったドリル分割を再解析する
        if sessions[index].pendingSplitBreaks == nil && !sessions[index].isSupersededBySplit {
            analyzeForDrillSplits(sessionId: sessionId)
        }
    }

    /// fieldId未設定のセッションに対し、GPS点列から`FieldManager.detectField`で一致するフィールドを
    /// 探し、見つかれば`updateFieldId`で自動的に永続化する（ユーザーの手動選択を待たない）。
    /// `updateFieldId`が内部で`analyzeForDrillSplits`の再解析も連鎖して行うため、ここでは呼ばない
    /// （再帰防止: このメソッドは `analyzeForDrillSplits` / `updateFieldId` からは呼び出さない）
    @discardableResult
    func autoAssignFieldId(for sessionId: String) -> Bool {
        guard let session = sessions.first(where: { $0.id == sessionId }), session.fieldId == nil,
              let gpsData = getGPSData(for: sessionId),
              let field = FieldManager.shared.detectField(for: gpsData.points) else { return false }
        updateFieldId(for: sessionId, fieldId: field.id)
        print("📍 フィールド自動選択: sessionId=\(sessionId) -> fieldId=\(field.id)")
        return true
    }

    /// まだ fieldId が未確定のセッションをまとめて自動選択を試みる。
    /// フィールドの新規登録・境界編集のたびに呼ばれる
    func autoAssignFieldIdForUnresolvedSessions() {
        for session in sessions where session.fieldId == nil {
            autoAssignFieldId(for: session.id)
        }
    }

    /// セッションのコート入れ替えフラグを更新
    func updateIsFlipped(for sessionId: String, isFlipped: Bool) {
        guard let index = sessions.firstIndex(where: { $0.id == sessionId }) else { return }
        sessions[index].isFlipped = isFlipped
        persistSessions()
        // 向きが逆だと CB と FW を取り違えるため推定し直す
        refreshPositionMetrics(for: sessionId)
    }

    /// ユーザーが書いた振り返りを保存する。何も書かれていなければ消す
    func updateReflection(for sessionId: String, reflection: SessionReflection) {
        guard let index = sessions.firstIndex(where: { $0.id == sessionId }) else { return }
        sessions[index].reflection = reflection.normalized
        persistSessions()
    }

    /// 後半の入れ替えの時刻を更新する（nil で解除）。向きが変わるのは updateIsFlipped と同じ
    func updateCourtSwitchDate(for sessionId: String, date: Date?) {
        guard let index = sessions.firstIndex(where: { $0.id == sessionId }) else { return }
        sessions[index].courtSwitchDate = date
        persistSessions()
        refreshPositionMetrics(for: sessionId)
    }

    // MARK: - Position（docs/統計推移仕様書.md §4・§5）

    /// ポジションの推定結果と高さを、紐付いたフィールドとコートの向きから計算し直す（§5.5）。
    /// .manual のセッションの position は変えない（estimatedPosition だけ更新する）。
    /// GPS データが読めない場合は何もしない
    func refreshPositionMetrics(for sessionId: String, gpsData providedGPSData: GPSData? = nil) {
        guard let index = sessions.firstIndex(where: { $0.id == sessionId }),
              let gpsData = providedGPSData ?? getGPSData(for: sessionId) else { return }
        applyPositionMetrics(at: index, gpsData: gpsData)
        reapplyWingBackRule()
    }

    private func applyPositionMetrics(at index: Int, gpsData: GPSData) {
        let session = sessions[index]
        var estimated: PlayingPosition?
        var heights: (avg: Double, front: Double, back: Double)?
        if let fieldId = session.fieldId, let field = FieldManager.shared.getField(by: fieldId) {
            estimated = Self.predictPosition(gpsData: gpsData, field: field, orientation: session.courtOrientation)
            heights = Self.computePositionHeights(gpsData: gpsData, field: field, orientation: session.courtOrientation)
        }
        sessions[index].estimatedPosition = estimated
        sessions[index].avgPositionHeight = heights?.avg
        sessions[index].frontPositionHeight = heights?.front
        sessions[index].backPositionHeight = heights?.back
    }

    /// WB ルール（§5.3）を全セッションに適用し直して永続化する。GPS データは読み込まない
    func reapplyWingBackRule() {
        sessions = Self.applyingWingBackRule(to: sessions)
        persistSessions()
    }

    /// ユーザーがポジションを手動で設定する
    func setManualPosition(for sessionId: String, position: PlayingPosition) {
        guard let index = sessions.firstIndex(where: { $0.id == sessionId }) else { return }
        sessions[index].position = position
        sessions[index].positionSource = .manual
        // 手動の設定が変わると、後のセッションの WB ルールの結果が変わりうる
        reapplyWingBackRule()
    }

    /// 手動設定をやめて自動推定に戻す（その場で推定し直す）
    func resetPositionToAuto(for sessionId: String) {
        guard let index = sessions.firstIndex(where: { $0.id == sessionId }) else { return }
        sessions[index].positionSource = .auto
        sessions[index].position = nil
        persistSessions()
        refreshPositionMetrics(for: sessionId)
        // GPS データが読めず refresh が何もしなかった場合も、手動設定の変化を後のセッションに反映する
        reapplyWingBackRule()
    }

    /// フィールドの境界が変わったとき、そのフィールドに紐付いたセッションの推定と高さを計算し直す
    func refreshPositionMetricsForSessions(onField fieldId: String) async {
        let ids = sessions.filter { $0.fieldId == fieldId }.map(\.id)
        for id in ids {
            guard let index = sessions.firstIndex(where: { $0.id == id }),
                  let gpsData = gpsDataCache[id] ?? loadGPSData(sessionId: id) else { continue }
            applyPositionMetrics(at: index, gpsData: gpsData)
            persistSessions()
            await Task.yield()
        }
        reapplyWingBackRule()
    }

    // MARK: - Backfill（docs/統計推移仕様書.md §7）

    private var isBackfilling = false
    private let backfillSprintProfileKey = "backfillSprintProfileKey"
    private let backfillPositionEstimationVersionKey = "backfillPositionEstimationVersion"

    /// ポジション推定の版。理想ヒートマップの形か集計の基準を変えたら上げると、
    /// 次回起動時に全セッションの estimatedPosition と高さを計算し直す（手動設定の position は変わらない）
    private static let positionEstimationVersion = 2

    /// スタミナ低下率の計算ルールの版。ルールを変えたら上げると、次回起動時に全セッションの staminaDrop を計算し直す
    /// 2: 前半か後半が2分未満なら判定しない（2026-11-08）
    private let backfillStaminaRuleVersionKey = "backfillStaminaRuleVersion"
    private static let staminaRuleVersion = 2

    /// 速度の外れ値除去（技術実装仕様書 §1.8）のルールの版。ルールを変えたら上げると、
    /// 次回起動時に全セッションの最高速度・スプリント回数を計算し直す
    private static let speedCleaningVersion = 3

    /// スプリント閾値の表（`sprintThreshold(age:gender:)`）の版。表を変えたら上げると、
    /// 年齢・性別が変わっていない利用者でも次回起動時に全セッションのスプリント回数を計算し直す
    private static let sprintThresholdVersion = 3

    /// 全セッションを確認し直す条件のキー。スプリント閾値を決めるプロフィール（年齢・性別）か、
    /// 速度の外れ値除去のルールが前回の一括計算から変わったら、全セッションの sprintCount・maxSpeed を確認し直す
    private var currentSprintProfileKey: String {
        let age = UserProfileManager.shared.age.map(String.init) ?? "nil"
        let gender = UserProfileManager.shared.profile.gender?.rawValue ?? "nil"
        return "\(age)-\(gender)-speed\(Self.speedCleaningVersion)-threshold\(Self.sprintThresholdVersion)"
    }

    /// 推移グラフに必要な派生メトリクスが欠けているセッションを、起動時にまとめて計算する。
    /// 各項目は独立した条件で判定する（ある項目の計算済みフラグに他の項目を相乗りさせない）
    func backfillDerivedMetrics() async {
        guard !isBackfilling else { return }
        isBackfilling = true
        defer { isBackfilling = false }

        let age = UserProfileManager.shared.age
        let profileKey = currentSprintProfileKey
        // sprintCount・maxSpeed のズレは GPS データを読まないと分からないため、閾値のプロフィールか
        // 外れ値除去のルールが前回の一括計算から変わったときだけ全セッションを確認する
        let checkAllSprintCounts = UserDefaults.standard.string(forKey: backfillSprintProfileKey) != profileKey
        let reestimateAllPositions = UserDefaults.standard.integer(forKey: backfillPositionEstimationVersionKey) != Self.positionEstimationVersion
        let recomputeAllStamina = UserDefaults.standard.integer(forKey: backfillStaminaRuleVersionKey) != Self.staminaRuleVersion

        let ids = sessions.filter { !$0.isSupersededBySplit }.map(\.id)
        var processed = 0
        for id in ids {
            guard let session = sessions.first(where: { $0.id == id }) else { continue }
            let hasField = session.fieldId.flatMap { FieldManager.shared.getField(by: $0) } != nil
            let needsStamina = session.staminaDrop == nil || recomputeAllStamina
            let needsHR = session.hrIntensityRatio == nil && age != nil
            let needsHeights = hasField && (session.avgPositionHeight == nil || session.backPositionHeight == nil)
            let needsEstimate = hasField && (session.estimatedPosition == nil || reestimateAllPositions)
            let needsAccuracy = session.gpsAccuracyMedian == nil
            let needsHighSpeed = session.highSpeedDistance == nil
            guard checkAllSprintCounts || needsStamina || needsHR || needsHeights || needsEstimate || needsAccuracy || needsHighSpeed else { continue }

            // 12ヶ月分をまとめてメモリに載せないよう、LRU キャッシュには入れずに1件ずつ読む
            guard let gpsData = gpsDataCache[id] ?? loadGPSData(sessionId: id),
                  let index = sessions.firstIndex(where: { $0.id == id }) else { continue }

            if needsStamina {
                let drop = Self.computeStaminaDropRate(buckets: Self.computeTimeSeries(gpsPoints: gpsData.points))
                // ルールの版が変わったときは、判定しなくなった（nil になった）値も消す
                if drop != nil || recomputeAllStamina { sessions[index].staminaDrop = drop }
            }
            if needsHR, let age {
                let ratio = Self.computeHeartRateIntensity(
                    gpsPoints: gpsData.points, heartRateSamples: gpsData.heartRateSamples, age: age
                )?.highIntensityRatio
                if ratio != nil { sessions[index].hrIntensityRatio = ratio }
            }
            let sprintCount = Self.computeSprintSegments(gpsData.points).count
            if sessions[index].sprintCount != sprintCount {
                sessions[index].sprintCount = sprintCount
            }
            // 高速ランニングの基準もスプリントと同じく年齢・性別で決まるので、同じ条件で計算し直す
            let highSpeed = Self.computeHighSpeedDistance(gpsData.points)
            if sessions[index].highSpeedDistance.map({ abs($0 - highSpeed) > 0.01 }) ?? true {
                sessions[index].highSpeedDistance = highSpeed
            }
            let maxSpeed = Self.cleanedMaxSpeed(gpsData.points)
            if !gpsData.points.isEmpty, abs(sessions[index].maxSpeed - maxSpeed) > 0.001 {
                sessions[index].maxSpeed = maxSpeed
            }
            if needsHeights || needsEstimate {
                applyPositionMetrics(at: index, gpsData: gpsData)
            }
            if needsAccuracy {
                sessions[index].gpsAccuracyMedian = Self.medianAccuracy(gpsData.points)
            }
            persistSessions()

            processed += 1
            await Task.yield()
        }

        reapplyWingBackRule()
        UserDefaults.standard.set(profileKey, forKey: backfillSprintProfileKey)
        UserDefaults.standard.set(Self.positionEstimationVersion, forKey: backfillPositionEstimationVersionKey)
        UserDefaults.standard.set(Self.staminaRuleVersion, forKey: backfillStaminaRuleVersionKey)
        print("✅ 派生メトリクスの一括計算完了: \(processed)件")
    }

    /// セッション詳細閲覧時に算出した派生メトリクスを永続化
    func updateComputedMetrics(for sessionId: String, staminaDrop: Double?, hrIntensityRatio: Double?, sprintCount: Int? = nil) {
        guard let index = sessions.firstIndex(where: { $0.id == sessionId }) else { return }
        sessions[index].staminaDrop = staminaDrop
        sessions[index].hrIntensityRatio = hrIntensityRatio
        if let sprintCount {
            sessions[index].sprintCount = sprintCount
        }
        persistSessions()
    }

    /// 自己平均への採用フラグを更新
    func updateExcludeFromAverage(for sessionId: String, excluded: Bool) {
        guard let index = sessions.firstIndex(where: { $0.id == sessionId }) else { return }
        sessions[index].excludeFromAverage = excluded
        persistSessions()
    }

    /// すべてのデータをクリア（開発用）
    func clearAllData() {
        for session in sessions {
            deleteGPSData(sessionId: session.id)
        }
        sessions.removeAll()
        gpsDataCache.removeAll()
        lruOrder.removeAll()
        UserDefaults.standard.removeObject(forKey: sessionsKey)
        print("🗑️ すべてのデータをクリアしました")
    }

    // MARK: - Simulator Support

    #if targetEnvironment(simulator)
    /// シミュレーター用: Watch側から保存されたデータを読み込む
    private func loadPendingSessionsFromWatch() {
        guard let pendingIds = UserDefaults.standard.stringArray(forKey: "pendingSessionIds"),
              !pendingIds.isEmpty else { return }

        print("🔄 Watch側から保留中のセッションを読み込み中... (\(pendingIds.count)件)")

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var loadedCount = 0

        for sessionId in pendingIds {
            guard let sessionData = UserDefaults.standard.data(forKey: "pendingSession_\(sessionId)"),
                  let session = try? decoder.decode(TrainingSession.self, from: sessionData) else {
                print("⚠️ セッション読み込み失敗: \(sessionId)")
                continue
            }
            guard let gpsDataEncoded = UserDefaults.standard.data(forKey: "pendingGPS_\(sessionId)"),
                  let gpsData = try? decoder.decode(GPSData.self, from: gpsDataEncoded) else {
                print("⚠️ GPSデータ読み込み失敗: \(sessionId)")
                continue
            }

            saveSession(session, gpsData: gpsData)
            loadedCount += 1

            UserDefaults.standard.removeObject(forKey: "pendingSession_\(sessionId)")
            UserDefaults.standard.removeObject(forKey: "pendingGPS_\(sessionId)")
        }

        UserDefaults.standard.removeObject(forKey: "pendingSessionIds")
        UserDefaults.standard.synchronize()

        if loadedCount > 0 {
            print("✅ Watch側から\(loadedCount)件のセッションを読み込みました")
        }
    }
    #endif

    // MARK: - Calibration Data (Debug)

    #if DEBUG
    var calibrationDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport.appendingPathComponent("FootballGPS/calibration", isDirectory: true)
    }

    func clearCalibrationFiles() {
        let dir = calibrationDirectory
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
        ) else { return }
        for file in files {
            try? FileManager.default.removeItem(at: file)
        }
        print("🗑️ キャリブレーションCSV削除: \(files.count)件")
    }

    func saveCalibrationFile(from sourceURL: URL, filename: String) {
        let dir = calibrationDirectory
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let destURL = dir.appendingPathComponent(filename)
        do {
            if FileManager.default.fileExists(atPath: destURL.path) {
                try FileManager.default.removeItem(at: destURL)
            }
            try FileManager.default.copyItem(at: sourceURL, to: destURL)
            print("✅ キャリブレーションCSV保存: \(filename)")
        } catch {
            print("❌ キャリブレーションCSV保存失敗: \(error)")
        }
    }

    // MARK: - Agility Detection (Debug)

    /// キャリブレーション用アジリティイベント（peakMagnitude のみ）
    struct CalibrationAgilityEvent {
        let peakMagnitude: Double
    }

    /// アジリティメトリクス集計結果
    struct AgilityMetrics {
        let eventCount: Int
        let avgPeakMagnitude: Double
        let score: Double // 0.0 〜 1.0
    }

    /// B方式ヒステリシス検出: 8.0G超でイベント開始、0.5G未満が0.5秒継続でイベント終了
    static func detectAgilityEvents(from samples: [CalibrationSample]) -> [CalibrationAgilityEvent] {
        let startThreshold = 8.0
        let endThreshold = 0.5
        let quietDuration = 0.5

        var events: [CalibrationAgilityEvent] = []
        var isInEvent = false
        var peakMagnitude = 0.0
        var quietStart: TimeInterval? = nil

        for sample in samples {
            let magnitude = sqrt(sample.accX * sample.accX + sample.accY * sample.accY + sample.accZ * sample.accZ)

            if isInEvent {
                peakMagnitude = max(peakMagnitude, magnitude)
                if magnitude < endThreshold {
                    if let qs = quietStart {
                        if sample.timestamp - qs >= quietDuration {
                            events.append(CalibrationAgilityEvent(peakMagnitude: peakMagnitude))
                            isInEvent = false
                            quietStart = nil
                            peakMagnitude = 0.0
                        }
                    } else {
                        quietStart = sample.timestamp
                    }
                } else {
                    quietStart = nil
                }
            } else {
                if magnitude > startThreshold {
                    isInEvent = true
                    peakMagnitude = magnitude
                    quietStart = nil
                }
            }
        }

        return events
    }

    /// アジリティイベント群からスコアと統計を計算（8.0G基準）
    static func computeAgilityMetrics(from events: [CalibrationAgilityEvent]) -> AgilityMetrics {
        let lowerBound = 8.0
        let upperBound = 15.0

        guard !events.isEmpty else {
            return AgilityMetrics(eventCount: 0, avgPeakMagnitude: 0, score: 0)
        }

        let avgPeak = events.map { $0.peakMagnitude }.reduce(0, +) / Double(events.count)
        let score = max(0.0, min(1.0, (avgPeak - lowerBound) / (upperBound - lowerBound)))

        return AgilityMetrics(eventCount: events.count, avgPeakMagnitude: avgPeak, score: score)
    }
    #endif
}
