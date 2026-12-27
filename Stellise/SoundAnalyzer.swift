import Foundation
import AVFoundation
import Accelerate
import Combine
@preconcurrency import TensorFlowLite

/// 静かな区間で YAMNet の推論を飛ばす仕組み（Issue #17）。
///
/// 一晩の大半は静かで、そのとき YAMNet は「Silence」と答えるだけ。そこで約1秒ごとの推論を飛ばせば電池が持つ。
/// ただし小さないびきや寝言を「静か」と見なすと取りこぼすので、次のようにしている:
/// - 基準は固定しない。その部屋の静かなときの音量（ノイズフロア）を寝ながら測り、それ +4dB 未満だけを飛ばす
/// - 最初の30秒は必ず推論し、そのあいだにノイズフロアを測る
/// - 飛ばす区間でも10回に1回は必ず推論する（保険）
/// - まずは shadow（全部推論し、「飛ばしていたら取りこぼしたもの」だけ数える）で実機の夜を確かめ、
///   取りこぼしが0なのを見てから on にする
enum SoundGateMode: String, Sendable {
    case off      // 全部推論する（従来どおり）
    case shadow   // 全部推論し、飛ばしていたら取りこぼしたものを数える（確認用）
    case on       // 静かな区間は推論しない

    /// 今のビルドでの既定値。実機で取りこぼし0を確かめたら、Release も .on にする
    static var current: SoundGateMode {
        #if DEBUG
        if !AppMode.isDemo, let raw = UserDefaults.standard.string(forKey: "soundGateMode"), let mode = SoundGateMode(rawValue: raw) {
            return mode
        }
        return .shadow
        #else
        return .off
        #endif
    }
}

/// 一晩ぶんの集計（デバッグ欄で見る）
struct SoundGateStats: Codable, Sendable {
    var chunks = 0            // 約1秒の区間の数
    var skippable = 0         // 静かと判定した区間（on なら推論を飛ばした数）
    var missed = 0            // 静かと判定したのに、推論すると検出があった区間（取りこぼし）
    var missedLabels: [String] = []
    var noiseFloorDb: Float = 0

    var skippableRate: Double { chunks == 0 ? 0 : Double(skippable) / Double(chunks) }

    static let storageKey = "soundGateLastNight"
    static func loadLastNight() -> SoundGateStats? {
        guard !AppMode.isDemo, let data = UserDefaults.standard.data(forKey: storageKey) else { return nil }
        return try? JSONDecoder().decode(SoundGateStats.self, from: data)
    }
    func saveAsLastNight() {
        guard !AppMode.isDemo else { return }
        UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: Self.storageKey)
    }
}

/// ノイズフロアの追跡と、飛ばすかどうかの判定。SoundInferenceWorker のキューの中だけで使う
private struct SoundGate {
    static let marginDb: Float = 4        // ノイズフロアからこれ以上大きければ必ず推論（6dB だと小さないびきを飛ばした）
    static let calibrationChunks = 30     // 最初の約30秒は必ず推論して、ノイズフロアを測る
    static let safetyEvery = 10           // 静かな区間でも10回に1回は推論する

    private(set) var floorDb: Float = 0
    private var hasFloor = false
    private var quietStreak = 0

    /// この区間を「静か」として飛ばしてよいか。呼ぶたびにノイズフロアも更新する
    mutating func isSkippable(rmsDb: Float, index: Int) -> Bool {
        // 下がるときはすぐ追いつき、上がるときはゆっくり（いびきが続いても基準が持ち上がりすぎない）
        if !hasFloor {
            floorDb = rmsDb
            hasFloor = true
        } else if rmsDb < floorDb {
            floorDb = rmsDb
        } else {
            floorDb += (rmsDb - floorDb) * 0.005
        }
        guard index >= Self.calibrationChunks, rmsDb < floorDb + Self.marginDb else {
            quietStreak = 0
            return false
        }
        quietStreak += 1
        return quietStreak % Self.safetyEvery != 0
    }

    static func rmsDb(_ samples: [Float]) -> Float {
        var rms: Float = 0
        vDSP_rmsqv(samples, 1, &rms, vDSP_Length(samples.count))
        return 20 * log10(max(rms, 1e-7))
    }
}

/// TensorFlow Liteの状態を専用キューへ閉じ込める。
/// InterpreterはSendableではないため、読み込み完了後の操作を専用キューに直列化する。
private final class SoundInferenceWorker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.stellise.TFLiteAnalysisQueue")
    private let interpreter: Interpreter
    private let classNames: [String]
    private let requiredSampleCount = 15_600
    /// 推論が遅れても溜めすぎない上限（約3秒）。超えたら古い音から捨てる
    private let maxBufferedSamples = 48_000
    private var audioBuffer: [Float] = []
    private let mode = SoundGateMode.current
    private var gate = SoundGate()
    private(set) var stats = SoundGateStats()

    private init(interpreter: Interpreter, classNames: [String]) {
        self.interpreter = interpreter
        self.classNames = classNames
    }

    static func load() async throws -> SoundInferenceWorker {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue(label: "com.stellise.TFLiteLoader", qos: .userInitiated).async {
                do {
                    guard let modelPath = Bundle.main.path(forResource: "yamnet", ofType: "tflite") else {
                        throw NSError(domain: "SoundAnalyzer", code: 1, userInfo: [NSLocalizedDescriptionKey: "yamnet.tflite が見つかりません。"])
                    }
                    guard let labelsPath = Bundle.main.path(forResource: "yamnet", ofType: "txt") else {
                        throw NSError(domain: "SoundAnalyzer", code: 2, userInfo: [NSLocalizedDescriptionKey: "yamnet.txt が見つかりません。"])
                    }

                    let interpreter = try Interpreter(modelPath: modelPath)
                    try interpreter.allocateTensors()
                    let labels = try parseLabels(at: labelsPath)
                    continuation.resume(returning: SoundInferenceWorker(interpreter: interpreter, classNames: labels))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func append(_ samples: [Float], onDetection: @escaping @Sendable (String, Float) -> Void) {
        queue.async { [self] in
            audioBuffer.append(contentsOf: samples)
            if audioBuffer.count > maxBufferedSamples {
                audioBuffer.removeFirst(audioBuffer.count - maxBufferedSamples)
            }
            while audioBuffer.count >= requiredSampleCount {
                let chunk = Array(audioBuffer.prefix(requiredSampleCount))
                audioBuffer.removeFirst(requiredSampleCount)
                if let detection = process(chunk) {
                    onDetection(detection.label, detection.score)
                }
            }
        }
    }

    /// 1区間（約1秒）を、モードに応じて推論するか飛ばすかして処理する
    private func process(_ chunk: [Float]) -> (label: String, score: Float)? {
        let index = stats.chunks
        stats.chunks += 1
        guard mode != .off else { return analyze(chunk) }

        let skippable = gate.isSkippable(rmsDb: SoundGate.rmsDb(chunk), index: index)
        stats.noiseFloorDb = gate.floorDb
        if skippable {
            stats.skippable += 1
            if mode == .on { return nil }
        }
        let detection = analyze(chunk)
        if skippable, let detection {
            // 飛ばしていたら取りこぼしていた。shadow のうちにこれが0であることを確かめる
            stats.missed += 1
            stats.missedLabels = Array((stats.missedLabels + [detection.label]).suffix(20))
            debugLog("⚠️ 音の判定: 静かと見なした区間で \(detection.label) を検出（ノイズフロア \(Int(gate.floorDb))dB）")
        }
        return detection
    }

    /// 一晩の集計を返し、次の夜のために初期化する
    func finish(_ completion: @escaping @Sendable (SoundGateStats) -> Void) {
        queue.async { [self] in
            let result = stats
            stats = SoundGateStats()
            gate = SoundGate()
            audioBuffer.removeAll(keepingCapacity: true)
            completion(result)
        }
    }

    func reset() {
        queue.async { [self] in audioBuffer.removeAll(keepingCapacity: true) }
    }

    private func analyze(_ audioData: [Float]) -> (label: String, score: Float)? {
        do {
            let tensorData = audioData.withUnsafeBufferPointer { Data(buffer: $0) }
            try interpreter.copy(tensorData, toInputAt: 0)
            try interpreter.invoke()

            let output = try interpreter.output(at: 0)
            let scores = output.data.withUnsafeBytes {
                Array(UnsafeBufferPointer<Float32>(
                    start: $0.baseAddress?.assumingMemoryBound(to: Float32.self),
                    count: classNames.count
                ))
            }
            guard let (index, score) = scores.enumerated().max(by: { $0.1 < $1.1 }),
                  index < classNames.count,
                  score > 0.4 else { return nil }

            let label = classNames[index]
            guard ["Snoring", "Cough", "Speech", "Gasp"].contains(label) else { return nil }
            return (label, score)
        } catch {
            debugLog("❌ TFLite 推論エラー: \(error.localizedDescription)")
            return nil
        }
    }

    private static func parseLabels(at path: String) throws -> [String] {
        let content = try String(contentsOfFile: path, encoding: .utf8)
        return content.split(whereSeparator: \.isNewline).dropFirst().compactMap { line in
            var columns: [String] = []
            var current = ""
            var inQuotes = false
            for character in line {
                if character == "\"" {
                    inQuotes.toggle()
                } else if character == "," && !inQuotes {
                    columns.append(current)
                    current = ""
                } else {
                    current.append(character)
                }
            }
            columns.append(current)
            guard columns.count > 2 else { return nil }
            return columns[2].trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        }
    }
}

/// 変換先の PCM バッファを使い回す。足りないときだけ作り直す
private final class ReusableBuffer: @unchecked Sendable {
    private let format: AVAudioFormat
    private var current: AVAudioPCMBuffer?

    init(format: AVAudioFormat) {
        self.format = format
    }

    func buffer(capacity: AVAudioFrameCount) -> AVAudioPCMBuffer? {
        if let current, current.frameCapacity >= capacity {
            current.frameLength = 0
            return current
        }
        current = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: max(capacity, 4096))
        return current
    }
}

private final class ConverterInputState: @unchecked Sendable {
    private let lock = NSLock()
    private var delivered = false

    func shouldProvideInput() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !delivered else { return false }
        delivered = true
        return true
    }
}

@MainActor
final class SoundAnalyzer: NSObject, ObservableObject {
    @Published var lastDetectedSound: String?
    @Published private(set) var isAnalyzing = false

    private var audioEngine: AVAudioEngine?
    private var worker: SoundInferenceWorker?
    private var lifecycleID = UUID()
    private let sampleRate = 16_000.0

    override init() {
        super.init()
        debugLog("SoundAnalyzerが初期化されました。")
    }

    func startAnalyzing() async {
        guard !AppMode.isDemo, !isAnalyzing else { return }
        let runID = UUID()
        lifecycleID = runID

        let permission = AVAudioApplication.shared.recordPermission
        if permission == .undetermined {
            await withCheckedContinuation { continuation in
                AVAudioApplication.requestRecordPermission { _ in continuation.resume() }
            }
        }
        guard lifecycleID == runID,
              AVAudioApplication.shared.recordPermission == .granted else {
            debugLog("❌ マイクの許可がないか、開始処理がキャンセルされました。")
            return
        }

        do {
            debugLog("TFLite: モデルとラベルの非同期ロードを開始します...")
            let loadedWorker = try await SoundInferenceWorker.load()
            guard lifecycleID == runID else { return }
            worker = loadedWorker

            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothHFP])
            try session.setActive(true)

            let engine = AVAudioEngine()
            let inputNode = engine.inputNode
            let inputFormat = inputNode.outputFormat(forBus: 0)
            guard let targetFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                channels: 1,
                interleaved: false
            ), let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
                throw NSError(domain: "SoundAnalyzer", code: 3, userInfo: [NSLocalizedDescriptionKey: "音声フォーマットを変換できません。"])
            }

            inputNode.removeTap(onBus: 0)
            // 変換先のバッファは毎回作らず使い回す（夜通し1秒に数回確保していた）。
            // タップのコールバックは1本のスレッドで順に呼ばれるので、共有しても競合しない
            let reusable = ReusableBuffer(format: targetFormat)
            inputNode.installTap(onBus: 0, bufferSize: 8192, format: inputFormat) { [weak self, loadedWorker] buffer, _ in
                let capacity = AVAudioFrameCount(Double(buffer.frameLength) * (16_000.0 / inputFormat.sampleRate)) + 1
                guard let converted = reusable.buffer(capacity: capacity) else { return }
                let state = ConverterInputState()
                var conversionError: NSError?
                converter.convert(to: converted, error: &conversionError) { _, status in
                    guard state.shouldProvideInput() else {
                        status.pointee = .noDataNow
                        return nil
                    }
                    status.pointee = .haveData
                    return buffer
                }
                guard conversionError == nil, let channel = converted.floatChannelData?[0] else { return }
                let samples = Array(UnsafeBufferPointer(start: channel, count: Int(converted.frameLength)))
                loadedWorker.append(samples) { label, score in
                    Task { @MainActor [weak self] in
                        guard let self, self.lifecycleID == runID else { return }
                        debugLog("⚠️ TFLite イベント検出: \(label) (信頼度: \(score * 100)%)")
                        self.lastDetectedSound = label
                    }
                }
            }

            audioEngine = engine
            engine.prepare()
            try engine.start()
            guard lifecycleID == runID else {
                stopAnalyzing()
                return
            }
            isAnalyzing = true
            debugLog("🎙 音声分析(YAMNet)をバックグラウンドで開始しました")
        } catch {
            guard lifecycleID == runID else { return }
            stopAnalyzing()
            debugLog("❌ 音声分析の開始に失敗: \(error.localizedDescription)")
        }
    }

    func stopAnalyzing(saveStats: Bool = true) {
        lifecycleID = UUID()
        isAnalyzing = false
        if let engine = audioEngine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }
        audioEngine = nil
        // 一晩の集計を「昨夜の分」として残す（設定のデバッグ欄で、取りこぼしがないかを見る）
        worker?.finish { stats in
            guard saveStats, stats.chunks > 0 else { return }
            stats.saveAsLastNight()
            debugLog("🎙 音の判定の集計: \(stats.chunks)区間 / 静か \(Int(stats.skippableRate * 100))% / 取りこぼし \(stats.missed)")
        }
        worker = nil
        debugLog("⏸️ 音声分析 (TFLite) を停止しました。")
    }
}
