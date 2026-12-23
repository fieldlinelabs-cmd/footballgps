//
//  HeartRateAnalysisTests.swift
//  FootballGPSTests
//
//  心拍の推移とゾーンの計算（docs/技術実装仕様書.md §25.3）の確認
//

import Testing
import Foundation
@testable import FootballGPS

@MainActor
struct HeartRateAnalysisTests {

    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    /// (開始からの秒, bpm) の組から心拍の列を作る
    private func samples(_ pairs: [(TimeInterval, Double)]) -> [HeartRateSample] {
        pairs.map { HeartRateSample(timestamp: start.addingTimeInterval($0.0), bpm: $0.1) }
    }

    private func point(at seconds: TimeInterval, heartRate: Double? = nil) -> GPSPoint {
        GPSPoint(
            timestamp: start.addingTimeInterval(seconds),
            latitude: 35.68, longitude: 139.76, speed: 2, altitude: 0, horizontalAccuracy: 5,
            heartRate: heartRate
        )
    }

    @Test func 平均は時間の重み付きで数える() throws {
        // 100bpm が 10秒、200bpm が 30秒続いた（最後の記録は数えない）
        let series = samples([(0, 100), (10, 200), (40, 150)])
        let summary = try #require(HeartRateAnalysis.summarize(series, age: nil))
        #expect(summary.countedDuration == 40)
        #expect(abs(summary.averageBPM - 175) < 0.001)
        #expect(summary.maxBPM == 200)
    }

    @Test func 間が30秒を超える区間は数えない() throws {
        let series = samples([(0, 100), (10, 100), (100, 200), (110, 200)])
        let summary = try #require(HeartRateAnalysis.summarize(series, age: nil))
        #expect(summary.countedDuration == 20)
        #expect(abs(summary.averageBPM - 150) < 0.001)
    }

    @Test func ゾーンと高強度の割合は時間で数える() throws {
        // 20歳: 推定最大心拍 200。Z4 は 160〜180、Z2 は 120〜140
        let series = samples([(0, 170), (10, 130), (40, 130)])
        let summary = try #require(HeartRateAnalysis.summarize(series, age: 20))
        #expect(summary.zoneDurations[.z4] == 10)
        #expect(summary.zoneDurations[.z2] == 30)
        #expect(abs((summary.highIntensityRatio ?? 0) - 25) < 0.001)
    }

    @Test func 生年月日がなければゾーンを出さない() throws {
        let summary = try #require(HeartRateAnalysis.summarize(samples([(0, 170), (10, 130)]), age: nil))
        #expect(summary.zoneDurations.isEmpty)
        #expect(summary.highIntensityRatio == nil)
    }

    @Test func ゾーンの境目() {
        #expect(HeartRateZone.zone(for: 99, maxHR: 200) == .rest)
        #expect(HeartRateZone.zone(for: 100, maxHR: 200) == .z1)
        #expect(HeartRateZone.zone(for: 160, maxHR: 200) == .z4)
        #expect(HeartRateZone.zone(for: 180, maxHR: 200) == .z5)
        #expect(HeartRateZone.zone(for: 230, maxHR: 200) == .z5)
    }

    @Test func 別に記録した心拍がなければGPSの点の心拍を使う() {
        let points = [point(at: 0, heartRate: 120), point(at: 5), point(at: 10, heartRate: 140)]
        let fromPoints = HeartRateAnalysis.series(heartRateSamples: nil, points: points)
        #expect(fromPoints.map(\.bpm) == [120, 140])

        let separate = samples([(0, 90), (5, 95)])
        #expect(HeartRateAnalysis.series(heartRateSamples: separate, points: points).map(\.bpm) == [90, 95])
    }

    @Test func 切り出しはGPSの点の時間の範囲に合わせる() {
        let all = samples([(0, 100), (10, 110), (20, 120), (30, 130)])
        let points = [point(at: 10), point(at: 20)]
        let sliced = HeartRateAnalysis.sliced(all, toRangeOf: points)
        #expect(sliced?.map(\.bpm) == [110, 120])
    }

    private func bucket(_ index: Int, minutes: Int = 5) -> TimeSeriesBucket {
        TimeSeriesBucket(
            id: index, startMinute: index * 5, distance: 500, sprintCount: 0, maxSpeed: 5,
            durationSeconds: Double(minutes * 60)
        )
    }

    @Test func 区間ごとの平均心拍() {
        let series = samples([(0, 120), (60, 120), (300, 160), (360, 160)])
        let averages = HeartRateAnalysis.bucketAverages(series, start: start, buckets: [bucket(0), bucket(1), bucket(2)])
        #expect(averages[0] == 120)
        #expect(averages[1] == 160)
        #expect(averages[2] == nil)
    }

    @Test func 前半と後半の平均心拍は区間の数の半分で区切る() throws {
        // 4区間（20分）: 前半は0〜10分、後半は10〜20分
        let series = samples([(0, 130), (60, 130), (600, 170), (660, 170)])
        let halves = try #require(HeartRateAnalysis.halfAverages(
            series, start: start, buckets: [bucket(0), bucket(1), bucket(2), bucket(3)]
        ))
        #expect(halves.first == 130)
        #expect(halves.second == 170)
    }

    @Test func 後半が2分に満たなければ前後半の心拍を比べない() {
        // 5分5秒の記録: 前半は0〜5分、後半は最後の5秒だけ
        let series = samples([(0, 150), (60, 150), (301, 140)])
        let short = TimeSeriesBucket(id: 1, startMinute: 5, distance: 6, sprintCount: 0, maxSpeed: 1.5, durationSeconds: 5)
        #expect(HeartRateAnalysis.halfAverages(series, start: start, buckets: [bucket(0), short]) == nil)
    }

    @Test func 前半か後半が2分に満たなければスタミナを判定しない() {
        let short = TimeSeriesBucket(id: 1, startMinute: 5, distance: 6, sprintCount: 0, maxSpeed: 1.5, durationSeconds: 5)
        #expect(SessionDataManager.computeStaminaDropRate(buckets: [bucket(0), short]) == nil)
        // 12分16秒（前半5分、後半7分16秒）は判定する。後半の短い区間も時間で割るので、同じペースなら1.0
        let last = TimeSeriesBucket(id: 2, startMinute: 10, distance: 500.0 * 136 / 300, sprintCount: 0, maxSpeed: 5, durationSeconds: 136)
        let drop = SessionDataManager.computeStaminaDropRate(buckets: [bucket(0), bucket(1), last])
        #expect(drop.map { abs($0 - 1.0) < 0.0001 } == true)
    }

    @Test func 走行量と心拍の変化の組み合わせで一言を変える() {
        #expect(HeartRateAnalysis.halfComment(staminaDrop: 0.7, firstBPM: 150, secondBPM: 152).contains("疲れ"))
        #expect(HeartRateAnalysis.halfComment(staminaDrop: 0.7, firstBPM: 150, secondBPM: 140).contains("ペースを落とした"))
        #expect(HeartRateAnalysis.halfComment(staminaDrop: 0.9, firstBPM: 150, secondBPM: 158).contains("負荷が高まって"))
        #expect(HeartRateAnalysis.halfComment(staminaDrop: 0.9, firstBPM: 150, secondBPM: 152).contains("保てました"))
    }

    @Test func 一言の判定は画面に出す四捨五入した心拍で行う() {
        // 丸める前の差は −4.6 だが、画面は「131 → 126」で5下がって見えるので、下がった側の一言にする
        #expect(HeartRateAnalysis.halfComment(staminaDrop: 0.82, firstBPM: 130.6, secondBPM: 126.0).contains("ペースを落とした"))
        // 少し下がっただけ（131 → 127）なら「あまり下がらない」側
        #expect(HeartRateAnalysis.halfComment(staminaDrop: 0.82, firstBPM: 131, secondBPM: 127).contains("あまり下がらない"))
        // 上がる側も、丸めた値で5上がって見えれば「上がっています」
        #expect(HeartRateAnalysis.halfComment(staminaDrop: 0.9, firstBPM: 150.4, secondBPM: 154.6).contains("負荷が高まって"))
    }

    @Test func 区間内に記録がなければ直前30秒以内の記録を使う() {
        let series = samples([(0, 150), (50, 170)])
        let near = HeartRateAnalysis.averageBPM(in: series, from: start.addingTimeInterval(20), to: start.addingTimeInterval(25))
        #expect(near == 150)
        let far = HeartRateAnalysis.averageBPM(in: series, from: start.addingTimeInterval(40), to: start.addingTimeInterval(45))
        #expect(far == nil)
    }
}
