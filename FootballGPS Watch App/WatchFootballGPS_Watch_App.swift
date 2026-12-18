//
//  FootballGPS_Watch_App.swift
//  FootballGPS Watch App
//
//  Created by 木下美樹 on 2025/12/10.
//

import SwiftUI

@main
struct FootballGPS_Watch_App: App {
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // WatchConnectivityサービスを初期化（同期的に実行）
        Task { @MainActor in
            _ = WatchConnectivityService.shared
            print("🔄 WatchConnectivityService初期化開始")
        }
    }
    
    var body: some Scene {
        WindowGroup {
            WorkoutView()
        }
        .onChange(of: scenePhase) { _, phase in
            // 文字盤から戻った時など、アプリが生きたまま前面に戻った時にも、
            // 送りそびれたファイルを送り直し、未送信の件数を数え直す
            if phase == .active {
                WatchConnectivityService.shared.resendPendingFiles()
            }
        }
    }
}
