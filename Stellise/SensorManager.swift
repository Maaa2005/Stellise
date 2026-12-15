import Foundation
import CoreMotion
import Combine

/// センサーのキューの中だけで使う状態（直前の加速度と向き）。
/// 以前は MainActor の lastMagnitude をバックグラウンドのキューから読み書きしていて、データ競合になっていた
private final class MotionState: @unchecked Sendable {
    var lastMagnitude: Double = 0.0
    var lastIsFaceDown: Bool? = nil
}

@MainActor
class SensorManager: ObservableObject {
    
    private let motionManager = CMMotionManager()
    
    // UI側で監視するためのプロパティ
    @Published var isDetecting: Bool = false
    @Published var isFaceDown: Bool = false // ★ これが省電力のトリガーになります
    
    // コールバック (AppStateへ通知用)
    var onMovementDetected: ((_ intensity: Double) -> Void)?
    
    // バックグラウンド処理用キュー
    private let queue = OperationQueue()
    
    init() {
        // 加速度センサーが使えるかチェック
        if !motionManager.isAccelerometerAvailable {
            debugLog("【SensorManager】エラー: 加速度センサーが利用できません。")
        }
        // 更新頻度 (0.5秒ごとにチェック)
        motionManager.accelerometerUpdateInterval = 0.5
        queue.maxConcurrentOperationCount = 1
    }
    
    /// 検知開始
    func startDetection(threshold: Double) {
        guard !isDetecting else { return }
        
        // フラグをオン
        self.isDetecting = true
        let state = MotionState() // このキューの中だけで触る
        
        debugLog("【SensorManager】センサー検知を開始しました。(閾値: \(threshold))")
        
        // 加速度データの取得開始
        motionManager.startAccelerometerUpdates(to: self.queue) { [weak self] (data, error) in
            guard let data = data else { return }
            
            // 1. 体動検知 (睡眠の深さ判定用)
            let x = data.acceleration.x
            let y = data.acceleration.y
            let z = data.acceleration.z
            
            let magnitude = sqrt(x*x + y*y + z*z)
            let intensity = (state.lastMagnitude == 0.0) ? 0.0 : abs(magnitude - state.lastMagnitude)
            state.lastMagnitude = magnitude
            
            // 2. うつ伏せ判定 (Z軸が正の方向＝画面が下)
            // 機種によって多少異なりますが、一般的に z > 0.9 でほぼ真下を向いています
            let currentIsFaceDown = (z > 0.85)
            let orientationChanged = state.lastIsFaceDown != currentIsFaceDown
            state.lastIsFaceDown = currentIsFaceDown
            let moved = intensity > threshold

            // 何も起きていなければメインスレッドを起こさない。
            // 以前は0.5秒ごとに必ず Task を作っていた（8時間で約5万7千回）
            guard moved || orientationChanged else { return }

            Task { @MainActor [weak self] in
                guard let self, self.isDetecting else { return }
                
                // 体動が閾値を超えたら通知
                if moved {
                    self.onMovementDetected?(intensity)
                }
                
                // うつ伏せ状態が変わったら通知 (省電力モード切替)
                if orientationChanged, self.isFaceDown != currentIsFaceDown {
                    self.isFaceDown = currentIsFaceDown
                    debugLog("📱 向き変更: \(currentIsFaceDown ? "うつ伏せ (省電力ON)" : "仰向け (通常)")")
                }
            }
        }
    }
    
    /// 検知停止
    func stopDetection() {
        guard isDetecting else { return }
        
        self.isDetecting = false
        self.motionManager.stopAccelerometerUpdates()
        debugLog("【SensorManager】センサー検知を停止しました。")
    }
}
