//
//  WatchConnectivityService.swift
//  FootballGPS Watch App
//
//  Created on 2025/01/08.
//

import Foundation
import WatchConnectivity
import Combine

/// Watch側のWatchConnectivityサービス
/// iPhoneへセッションデータを送信する
///
/// 送信の仕組み（技術実装仕様書 §5）:
/// - 送るファイルは、まず「送信待ちフォルダ」（Application Support/FootballGPS/outbox）に書き出す
/// - 通信の準備ができていれば、すぐに transferFile でOSの送信待ちの列に入れる
/// - 送信に成功した時だけファイルを消す。失敗したファイルや、列に入れそびれたファイルは
///   アプリの起動時・準備が終わった時・前面に戻った時に送り直す
/// - 送信待ちフォルダに残っているセッションの数を、未送信の件数として画面に出す
class WatchConnectivityService: NSObject, ObservableObject {

    static let shared = WatchConnectivityService()

    @Published var isReachable = false
    @Published var activationState: WCSessionActivationState = .notActivated
    /// iPhoneへ送れていない計測の件数（送信待ちフォルダに残っているセッションファイルの数）
    @Published private(set) var pendingSessionCount = 0
    /// 送信待ちフォルダに残っている計測の一覧（未送信の一覧画面で使う。新しい順）。
    /// 書き出し中のものは含まない（書き終わるまで削除させないため）
    @Published private(set) var pendingSessions: [PendingSessionInfo] = []
    // Watch側では isPaired と isWatchAppInstalled は使用不可

    /// 送信待ちフォルダへ書き出している最中のセッション。書き出しは裏で行うため、
    /// その間も未送信に数えないと、計測直後の画面に一瞬「送信済み」と出てしまう
    @Published private var writingSessionIds: Set<String> = []

    /// このアプリが動いている間に、送信に成功した・ユーザーが削除した・保存に失敗したセッション。
    /// サマリー画面で「今終えた計測がどうなったか」を出すためだけに使う。
    /// サマリー画面は計測の直後にしか出ないため、アプリを終了したら忘れてよい
    @Published private var sentSessionIds: Set<String> = []
    @Published private var deletedSessionIds: Set<String> = []
    @Published private var saveFailedSessionIds: Set<String> = []

    private static let sessionFilePrefix = "session_"
    private static let rawMotionFilePrefix = "rawmotion_"
    /// 一覧に出す日時・距離だけを書いた小さなファイル。セッションファイルは長時間の計測だと
    /// 大きくなるため、一覧のたびに読まずに済むよう別に置く。iPhoneへは送らない
    private static let summaryFilePrefix = "summary_"

    private override init() {
        super.init()

        print("🔄 WatchConnectivityService初期化開始")
        refreshPendingCount()

        if WCSession.isSupported() {
            let session = WCSession.default
            session.delegate = self
            session.activate()
            print("📡 WCSession.activate()呼び出し完了")
        } else {
            print("⚠️ WatchConnectivity not supported")
        }
    }

    // MARK: - 送信待ちフォルダ

    /// 送信に成功するまでファイルを置いておくフォルダ。
    /// temporaryDirectory はOSに消されることがあるため、消されない Application Support に置く
    nonisolated static var outboxDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("FootballGPS/outbox", isDirectory: true)
    }

    nonisolated static func sessionFileURL(sessionId: String) -> URL {
        outboxDirectory.appendingPathComponent("\(sessionFilePrefix)\(sessionId).json")
    }

    nonisolated static func rawMotionFileURL(sessionId: String) -> URL {
        outboxDirectory.appendingPathComponent("\(rawMotionFilePrefix)\(sessionId).json")
    }

    nonisolated static func summaryFileURL(sessionId: String) -> URL {
        outboxDirectory.appendingPathComponent("\(summaryFilePrefix)\(sessionId).json")
    }

    nonisolated private static func readSummary(sessionId: String) -> PendingSessionInfo {
        if let data = try? Data(contentsOf: summaryFileURL(sessionId: sessionId)),
           let info = try? JSONDecoder().decode(PendingSessionInfo.self, from: data) {
            return info
        }
        // 旧バージョンから移したファイルなど、要約が無いものは日時不明として出す
        return PendingSessionInfo(id: sessionId, date: nil, duration: nil, distance: nil)
    }

    /// ファイル名から iPhone 側に渡すメタデータを作り直す（送り直しの時に使う）
    nonisolated private static func metadata(forFileName name: String) -> [String: Any]? {
        guard name.hasSuffix(".json") else { return nil }
        let base = String(name.dropLast(".json".count))
        if base.hasPrefix(sessionFilePrefix) {
            return ["type": "trainingSession", "sessionId": String(base.dropFirst(sessionFilePrefix.count))]
        }
        if base.hasPrefix(rawMotionFilePrefix) {
            return ["type": "rawMotion", "sessionId": String(base.dropFirst(rawMotionFilePrefix.count))]
        }
        return nil
    }

    nonisolated private static func outboxFiles() -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: outboxDirectory, includingPropertiesForKeys: nil)) ?? []
    }

    nonisolated private static func isInOutbox(_ url: URL) -> Bool {
        url.deletingLastPathComponent().standardizedFileURL.path
            == outboxDirectory.standardizedFileURL.path
    }

    /// データをJSONファイルとして送信待ちフォルダに書き出す（失敗したら false）
    nonisolated private static func writeToOutbox(_ data: Data, url: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(at: outboxDirectory, withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            print("❌ 送信待ちファイル書き込みエラー: \(url.lastPathComponent) - \(error)")
            return false
        }
    }

    // MARK: - 送信

    /// セッションデータをiPhoneに送信（ファイル転送）。
    /// sendMessage/transferUserInfoはペイロードサイズに実務上の上限があり、長時間セッション
    /// （GPS点数が多い）で転送に失敗する事例が確認されたため、rawMotionと同じくJSONファイルに
    /// 書き出してtransferFileで送る方式に統一した（reachability に関わらずバックグラウンドで届く）。
    /// 通信の準備ができていなくても、ファイルは送信待ちフォルダに残り、準備が終わった時に送られる
    func sendSession(_ session: TrainingSession, gpsData: GPSData) {
        let payload = SessionTransferPayload(session: session, gpsData: gpsData)
        let sessionId = session.id
        let url = Self.sessionFileURL(sessionId: sessionId)

        writingSessionIds.insert(sessionId)
        refreshPendingCount()

        Task.detached {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            var written = false
            if let data = try? encoder.encode(payload) {
                written = Self.writeToOutbox(data, url: url)
                if written {
                    print("💾 セッションファイル書き込み完了: \(url.lastPathComponent) (\(data.count) bytes, \(gpsData.points.count)点)")
                    // 一覧用の要約は、セッションファイルの後に書く（要約だけ残る状態を作らないため）
                    let summary = PendingSessionInfo(
                        id: sessionId,
                        date: session.date,
                        duration: session.duration,
                        distance: session.totalDistance
                    )
                    if let summaryData = try? JSONEncoder().encode(summary) {
                        _ = Self.writeToOutbox(summaryData, url: Self.summaryFileURL(sessionId: sessionId))
                    }
                }
            } else {
                print("❌ セッションのエンコードに失敗: \(sessionId)")
            }
            let didWrite = written
            await MainActor.run {
                let service = WatchConnectivityService.shared
                service.writingSessionIds.remove(sessionId)
                if didWrite {
                    service.resendPendingFiles()
                } else {
                    service.saveFailedSessionIds.insert(sessionId)
                    service.refreshPendingCount()
                }
            }
        }
    }

    /// rawMotion を送信待ちフォルダに書き出して iPhone へ転送
    func sendRawMotion(sessionId: String, data: Data) {
        let url = Self.rawMotionFileURL(sessionId: sessionId)
        Task.detached {
            guard Self.writeToOutbox(data, url: url) else { return }
            print("💾 rawMotion ファイル書き込み完了: \(url.lastPathComponent)")
            await MainActor.run {
                WatchConnectivityService.shared.resendPendingFiles()
            }
        }
    }

    /// 送信待ちフォルダにあるのに、OSの送信待ちの列に入っていないファイルを transferFile に渡す。
    /// 列に入っているものは渡さないので、何度呼んでも二重には送られない。
    /// 呼ぶタイミング: ファイルを書き出した時・準備が終わった時・アプリが前面に戻った時
    func resendPendingFiles() {
        defer { refreshPendingCount() }
        let session = WCSession.default
        guard WCSession.isSupported(), session.activationState == .activated else {
            print("⏳ WatchConnectivity未準備 - 送信待ちフォルダのファイルは準備ができた時に送る")
            return
        }
        let queued = Set(session.outstandingFileTransfers.map { $0.file.fileURL.standardizedFileURL.path })
        for file in Self.outboxFiles() where !queued.contains(file.standardizedFileURL.path) {
            guard let metadata = Self.metadata(forFileName: file.lastPathComponent) else { continue }
            session.transferFile(file, metadata: metadata)
            print("📤 ファイル転送キュー追加: \(file.lastPathComponent)")
        }
    }

    /// 未送信の件数と一覧を作り直す（計測1回につき1件。rawMotionファイルは数えない）
    func refreshPendingCount() {
        var savedIds: [String] = []
        for file in Self.outboxFiles() {
            let metadata = Self.metadata(forFileName: file.lastPathComponent)
            if metadata?["type"] as? String == "trainingSession",
               let sessionId = metadata?["sessionId"] as? String {
                savedIds.append(sessionId)
            }
        }
        let count = writingSessionIds.union(savedIds).count
        if pendingSessionCount != count {
            pendingSessionCount = count
        }

        let sessions = savedIds
            .filter { !writingSessionIds.contains($0) }
            .map { Self.readSummary(sessionId: $0) }
            .sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
        if pendingSessions != sessions {
            pendingSessions = sessions
        }
    }

    /// 未送信の計測をユーザーの操作で削除する（元に戻せない）。
    /// OSの送信待ちの列に入っているものは取り消してから、セッション・加速度・要約のファイルを消す
    func deletePendingSession(sessionId: String) {
        let urls = [
            Self.sessionFileURL(sessionId: sessionId),
            Self.rawMotionFileURL(sessionId: sessionId),
            Self.summaryFileURL(sessionId: sessionId)
        ]
        if WCSession.isSupported(), WCSession.default.activationState == .activated {
            let paths = Set(urls.map { $0.standardizedFileURL.path })
            for transfer in WCSession.default.outstandingFileTransfers
            where paths.contains(transfer.file.fileURL.standardizedFileURL.path) {
                transfer.cancel()
            }
        }
        for url in urls {
            try? FileManager.default.removeItem(at: url)
        }
        print("🗑️ 未送信の計測を削除: \(sessionId)")
        deletedSessionIds.insert(sessionId)
        refreshPendingCount()
    }

    /// 1回の計測の送信状態（サマリー画面で使う）
    func transferStatus(sessionId: String) -> SessionTransferStatus {
        if writingSessionIds.contains(sessionId) || pendingSessions.contains(where: { $0.id == sessionId }) {
            return .pending
        }
        if deletedSessionIds.contains(sessionId) { return .deleted }
        if saveFailedSessionIds.contains(sessionId) { return .saveFailed }
        if sentSessionIds.contains(sessionId) { return .sent }
        // 送信の処理に入っていない（シミュレーターや、記録が無かった時など）
        return .unknown
    }

    /// セッションファイルが無くなった（送信済み・削除済み）のに残っている要約ファイルを消す
    nonisolated private static func removeOrphanedSummaries() {
        for file in outboxFiles() {
            let name = file.lastPathComponent
            guard name.hasPrefix(summaryFilePrefix), name.hasSuffix(".json") else { continue }
            let sessionId = String(name.dropFirst(summaryFilePrefix.count).dropLast(".json".count))
            if !FileManager.default.fileExists(atPath: sessionFileURL(sessionId: sessionId).path) {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    /// 旧バージョンが送信待ちフォルダ以外の場所に書き出したファイルのうち、
    /// OSの送信待ちの列にもう入っていないもの（＝二度と使われないもの）を消す。
    /// 列に入っているものは、送信が終わった時に didFinish で後始末する
    nonisolated static func cleanUpLegacyTransferFiles(session: WCSession) {
        let activePaths = Set(session.outstandingFileTransfers.map { $0.file.fileURL.standardizedFileURL.path })

        let appSupportDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        let legacySessionDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FootballGPS/sessionTransfer", isDirectory: true)

        var removedCount = 0
        for dir in [appSupportDir, legacySessionDir].compactMap({ $0 }) {
            guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
            for file in files {
                let name = file.lastPathComponent
                guard name.hasPrefix(rawMotionFilePrefix) || name.hasPrefix(sessionFilePrefix) else { continue }
                guard !activePaths.contains(file.standardizedFileURL.path) else { continue }
                if (try? FileManager.default.removeItem(at: file)) != nil {
                    removedCount += 1
                }
            }
        }
        if removedCount > 0 {
            print("🧹 旧バージョンの転送用一時ファイルを削除: \(removedCount)件")
        }
    }

}

/// 1回の計測の送信状態
enum SessionTransferStatus {
    /// 送信待ちフォルダにある（書き出し中を含む）
    case pending
    /// iPhoneに届いた
    case sent
    /// ユーザーが未送信の一覧から削除した（iPhoneには送られていない）
    case deleted
    /// 送信待ちフォルダへの保存に失敗した
    case saveFailed
    /// 送信の処理に入っていない
    case unknown
}

/// 未送信の一覧に出す、計測1回分の要約
struct PendingSessionInfo: Codable, Identifiable, Equatable {
    let id: String
    let date: Date?
    let duration: TimeInterval?
    let distance: Double?
}

// MARK: - WCSessionDelegate

extension WatchConnectivityService: WCSessionDelegate {

    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        if let error = error {
            print("❌ WatchConnectivity初期化エラー: \(error.localizedDescription)")
        } else {
            print("✅ WatchConnectivity初期化完了: \(activationState.rawValue)")
        }

        // 旧バージョン（sendMessage/transferUserInfo方式）でキューイングされたまま残っている可能性のある
        // 未送信データを破棄する。iPhone側は受信処理(didReceiveUserInfo)を廃止済みのため、放置すると
        // 二度と届かないままシステムのキューに残り続けてしまう
        let staleTransfers = session.outstandingUserInfoTransfers
        if !staleTransfers.isEmpty {
            print("🧹 旧方式(transferUserInfo)の未送信キューを破棄: \(staleTransfers.count)件")
            staleTransfers.forEach { $0.cancel() }
        }

        Self.cleanUpLegacyTransferFiles(session: session)
        Self.removeOrphanedSummaries()

        // 接続状態を更新し、送りそびれたファイルを送り直す
        DispatchQueue.main.async { [weak self] in
            self?.isReachable = session.isReachable
            self?.activationState = session.activationState
            self?.resendPendingFiles()

            print("📊 接続状態:")
            print("  - activationState: \(session.activationState.rawValue)")
            print("  - isReachable: \(session.isReachable)")
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        print("📡 接続状態変更: isReachable = \(session.isReachable)")

        DispatchQueue.main.async { [weak self] in
            self?.isReachable = session.isReachable

            print("📊 接続状態:")
            print("  - activationState: \(session.activationState.rawValue)")
            print("  - isReachable: \(session.isReachable)")
        }
    }

    nonisolated func session(
        _ session: WCSession,
        didFinish fileTransfer: WCSessionFileTransfer,
        error: Error?
    ) {
        let fileURL = fileTransfer.file.fileURL
        let name = fileURL.lastPathComponent
        let type = fileTransfer.file.metadata?["type"] as? String ?? "unknown"

        if let error {
            print("❌ ファイル転送失敗 (\(type)): \(name) - \(error.localizedDescription)")
            // 失敗したファイルは消さずに送信待ちフォルダに残し、次の起動時・前面に戻った時に送り直す。
            // ここですぐ送り直さないのは、iPhoneのアプリが入っていない時などに失敗を延々と繰り返さないため。
            // 旧バージョンが別の場所に書き出したファイルは、送信待ちフォルダへ移して送り直しの対象にする
            if !Self.isInOutbox(fileURL), Self.metadata(forFileName: name) != nil {
                let dest = Self.outboxDirectory.appendingPathComponent(name)
                try? FileManager.default.createDirectory(at: Self.outboxDirectory, withIntermediateDirectories: true)
                try? FileManager.default.removeItem(at: dest)
                try? FileManager.default.moveItem(at: fileURL, to: dest)
            }
        } else {
            print("✅ ファイル転送完了 (\(type)): \(name)")
            // 送信に成功した時だけ消す。セッションなら一覧用の要約も消す
            try? FileManager.default.removeItem(at: fileURL)
            if type == "trainingSession", let sessionId = fileTransfer.file.metadata?["sessionId"] as? String {
                try? FileManager.default.removeItem(at: Self.summaryFileURL(sessionId: sessionId))
            }
        }

        let sentSessionId = (error == nil && type == "trainingSession")
            ? fileTransfer.file.metadata?["sessionId"] as? String
            : nil
        DispatchQueue.main.async { [weak self] in
            if let sentSessionId {
                self?.sentSessionIds.insert(sentSessionId)
            }
            self?.refreshPendingCount()
        }
    }
}
