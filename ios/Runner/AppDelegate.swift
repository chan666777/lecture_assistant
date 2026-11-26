import AVFoundation
import Flutter
import Speech
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "AppleSpeechPlugin") {
      AppleSpeechPlugin.register(with: registrar)
    }
  }
}

/// 苹果系统语音识别插件：
/// - iOS 26+ 自动使用新一代 `SpeechAnalyzer` + `SpeechTranscriber`（与 iOS 实时字幕/备忘录同源的端侧神经网络引擎，
///   无 1 分钟上限、原生区分 volatile 预览与 isFinal 确定句、日语准确率远高于旧版）；
/// - iOS 15~25 自动回退到 `SFSpeechRecognizer`。
final class AppleSpeechPlugin: NSObject, FlutterPlugin, FlutterStreamHandler {
  private var eventSink: FlutterEventSink?
  private let audioEngine = AVAudioEngine()
  private var isRunning = false
  private var tapInstalled = false
  private var localeId = "ja-JP"
  private var contextualTerms: [String] = []

  // ---- iOS 26+ SpeechAnalyzer 状态 ----
  private var modernActive = false
  private var modernResultsTask: Task<Void, Never>?
  private var modernAnalyzerTask: Task<Void, Never>?
  private var modernInputFinish: (() -> Void)?
  private var modernFinalize: (() async -> Void)?

  // ---- iOS < 26 旧版 SFSpeechRecognizer 回退状态 ----
  private var speechRecognizer: SFSpeechRecognizer?
  private let requestLock = NSLock()
  private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
  private var recognitionTask: SFSpeechRecognitionTask?
  private var watchdogTimer: Timer?
  private var isOnDevice = false
  private var taskGeneration = 0
  private var consecutiveErrors = 0
  private var lastText = ""
  private var taskStartedAt = Date()
  private var lastResultAt = Date()
  private var receivedAnyResultInTask = false

  static func register(with registrar: FlutterPluginRegistrar) {
    let instance = AppleSpeechPlugin()
    let method = FlutterMethodChannel(
      name: "lecture_assistant/apple_speech",
      binaryMessenger: registrar.messenger()
    )
    let events = FlutterEventChannel(
      name: "lecture_assistant/apple_speech_events",
      binaryMessenger: registrar.messenger()
    )
    registrar.addMethodCallDelegate(instance, channel: method)
    events.setStreamHandler(instance)
  }

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    self.eventSink = events
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    self.eventSink = nil
    return nil
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "isSupported":
      result(true)
    case "start":
      let args = call.arguments as? [String: Any]
      localeId = (args?["locale"] as? String) ?? "ja-JP"
      contextualTerms = (args?["terms"] as? [String]) ?? []
      requestPermissionsAndStart(result: result)
    case "stop":
      stopSession()
      result(true)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func emit(_ type: String, _ value: String = "") {
    DispatchQueue.main.async { [weak self] in
      self?.eventSink?(["type": type, "value": value])
    }
  }

  private func requestPermissionsAndStart(result: @escaping FlutterResult) {
    requestMicPermission { [weak self] granted in
      guard let self = self else { return }
      guard granted else {
        DispatchQueue.main.async {
          result(FlutterError(
            code: "MIC_DENIED",
            message: "没有麦克风权限，请在 iPhone「设置 → 隐私与安全性 → 麦克风」中允许本应用。",
            details: nil
          ))
        }
        return
      }

      #if compiler(>=6.2)
      if #available(iOS 26.0, *) {
        Task { @MainActor in
          do {
            try await self.startModernSpeechAnalyzer()
            result(true)
          } catch {
            self.emit("log", "SpeechAnalyzer 启动失败，自动回退旧版 SFSpeechRecognizer：\(error.localizedDescription)")
            self.stopSession()
            self.requestLegacyAuthAndStart(result: result)
          }
        }
        return
      }
      #endif

      self.requestLegacyAuthAndStart(result: result)
    }
  }

  private func requestMicPermission(_ completion: @escaping (Bool) -> Void) {
    if #available(iOS 17.0, *) {
      AVAudioApplication.requestRecordPermission(completionHandler: completion)
    } else {
      AVAudioSession.sharedInstance().requestRecordPermission(completion)
    }
  }

  // ============================================================================
  // iOS 26+ 新一代 SpeechAnalyzer + SpeechTranscriber（与 iOS 实时字幕同源引擎）
  // ============================================================================
  #if compiler(>=6.2)
  @available(iOS 26.0, *)
  @MainActor
  private func startModernSpeechAnalyzer() async throws {
    stopSession()

    let requestedLocale = Locale(identifier: localeId)
    guard let supportedLocale = await SpeechTranscriber.supportedLocale(equivalentTo: requestedLocale) else {
      throw NSError(domain: "AppleSpeech", code: 10, userInfo: [
        NSLocalizedDescriptionKey: "SpeechTranscriber 暂不支持语言：\(localeId)"
      ])
    }

    let transcriber = SpeechTranscriber(
      locale: supportedLocale,
      transcriptionOptions: [],
      reportingOptions: [.volatileResults],
      attributeOptions: []
    )

    // 检查并自动下载系统级日语离线语音模型（如果系统实时字幕已下载过则会秒过）
    let assetStatus = await AssetInventory.status(forModules: [transcriber])
    emit("log", "SpeechTranscriber(\(supportedLocale.identifier)) 模型状态：\(assetStatus)")
    if assetStatus != .installed {
      emit("partial", "正在准备苹果新版日语端侧语音模型（首次可能需要数秒）…")
      if let installReq = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
        try await installReq.downloadAndInstall()
      }
      emit("partial", "")
    }

    guard let targetFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
      throw NSError(domain: "AppleSpeech", code: 11, userInfo: [
        NSLocalizedDescriptionKey: "未找到兼容 SpeechAnalyzer 的音频格式"
      ])
    }

    let audioSession = AVAudioSession.sharedInstance()
    try audioSession.setCategory(.record, mode: .measurement, options: [.duckOthers])
    try audioSession.setActive(true, options: .notifyOthersOnDeactivation)

    let inputNode = audioEngine.inputNode
    let inputFormat = inputNode.outputFormat(forBus: 0)
    guard let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
      throw NSError(domain: "AppleSpeech", code: 12, userInfo: [
        NSLocalizedDescriptionKey: "无法创建音频格式转换器"
      ])
    }

    let (inputStream, inputContinuation) = AsyncStream.makeStream(of: AnalyzerInput.self)
    let analyzer = SpeechAnalyzer(modules: [transcriber])

    let ratio = targetFormat.sampleRate / max(1.0, inputFormat.sampleRate)
    inputNode.installTap(onBus: 0, bufferSize: 2048, format: inputFormat) { buffer, _ in
      let frameCap = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 32
      guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: max(frameCap, 64)) else {
        return
      }
      var consumed = false
      var convErr: NSError?
      let status = converter.convert(to: outBuf, error: &convErr) { _, outStatus in
        if consumed {
          outStatus.pointee = .noDataNow
          return nil
        }
        consumed = true
        outStatus.pointee = .haveData
        return buffer
      }
      if convErr == nil && status != .error && outBuf.frameLength > 0 {
        inputContinuation.yield(AnalyzerInput(buffer: outBuf))
      }
    }
    tapInstalled = true

    audioEngine.prepare()
    try audioEngine.start()

    isRunning = true
    modernActive = true
    modernInputFinish = { inputContinuation.finish() }
    modernFinalize = {
      try? await analyzer.finalizeAndFinishThroughEndOfInput()
    }

    emit("ready", "speech_analyzer_ios26")
    emit("log", "SpeechAnalyzer 已启动：输入 \(Int(inputFormat.sampleRate))Hz → 目标 \(Int(targetFormat.sampleRate))Hz")

    modernResultsTask = Task { [weak self] in
      do {
        for try await result in transcriber.results {
          guard let self = self, self.isRunning else { break }
          let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
          if result.isFinal {
            if !text.isEmpty {
              self.emit("final", text)
            }
          } else {
            self.emit("partial", text)
          }
        }
      } catch {
        guard let self = self, self.isRunning else { return }
        self.emit("log", "SpeechTranscriber results 错误：\(error.localizedDescription)")
        self.emit("error", "苹果新版语音识别中断：\(error.localizedDescription)")
      }
    }

    modernAnalyzerTask = Task { [weak self] in
      do {
        try await analyzer.start(inputSequence: inputStream)
      } catch {
        guard let self = self, self.isRunning else { return }
        self.emit("log", "SpeechAnalyzer 运行错误：\(error.localizedDescription)")
        self.emit("error", "苹果新版语音分析器错误：\(error.localizedDescription)")
      }
    }
  }
  #endif

  // ============================================================================
  // iOS 15~25 回退：旧版 SFSpeechRecognizer
  // ============================================================================
  private func requestLegacyAuthAndStart(result: @escaping FlutterResult) {
    SFSpeechRecognizer.requestAuthorization { [weak self] authStatus in
      guard let self = self else { return }
      DispatchQueue.main.async {
        guard authStatus == .authorized else {
          result(FlutterError(
            code: "SPEECH_DENIED",
            message: "没有语音识别权限，请在 iPhone「设置 → 隐私与安全性 → 语音识别」中允许本应用。",
            details: nil
          ))
          return
        }
        do {
          try self.startLegacySession()
          result(true)
        } catch {
          self.stopSession()
          result(FlutterError(
            code: "START_FAILED",
            message: "启动苹果语音识别失败：\(error.localizedDescription)",
            details: nil
          ))
        }
      }
    }
  }

  private func startLegacySession() throws {
    stopSession()

    guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeId)) else {
      throw NSError(domain: "AppleSpeech", code: 1, userInfo: [
        NSLocalizedDescriptionKey: "当前设备不支持日语语音识别（\(localeId)）。"
      ])
    }
    guard recognizer.isAvailable else {
      throw NSError(domain: "AppleSpeech", code: 2, userInfo: [
        NSLocalizedDescriptionKey: "苹果语音识别暂时不可用，请检查网络或在系统「键盘 → 听写」中开启日语听写。"
      ])
    }
    speechRecognizer = recognizer
    isOnDevice = recognizer.supportsOnDeviceRecognition

    let audioSession = AVAudioSession.sharedInstance()
    try audioSession.setCategory(.record, mode: .measurement, options: [.duckOthers])
    try audioSession.setActive(true, options: .notifyOthersOnDeactivation)

    let inputNode = audioEngine.inputNode
    let format = inputNode.outputFormat(forBus: 0)
    inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
      guard let self = self else { return }
      self.requestLock.lock()
      let req = self.recognitionRequest
      self.requestLock.unlock()
      req?.append(buffer)
    }
    tapInstalled = true

    audioEngine.prepare()
    try audioEngine.start()

    isRunning = true
    modernActive = false
    consecutiveErrors = 0
    emit("ready", isOnDevice ? "legacy_on_device" : "legacy_online")
    emit("log", "旧版 SFSpeechRecognizer 已启动 (\(Int(format.sampleRate))Hz)，onDevice=\(isOnDevice)")
    startLegacyRecognitionTask(reason: "initial")

    watchdogTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
      self?.checkLegacyRotation()
    }
  }

  private func checkLegacyRotation() {
    guard isRunning, !modernActive else { return }
    let now = Date()
    let age = now.timeIntervalSince(taskStartedAt)
    let idle = now.timeIntervalSince(lastResultAt)
    let softLimit: TimeInterval = isOnDevice ? 90.0 : 45.0
    let hardLimit: TimeInterval = isOnDevice ? 150.0 : 55.0

    if (age >= softLimit && idle >= 0.8) || age >= hardLimit {
      let reason = age >= hardLimit ? "hard_limit(\(Int(age))s)" : "pause_rotate(\(Int(age))s)"
      if !lastText.isEmpty {
        emit("segment_end", lastText)
        lastText = ""
      }
      startLegacyRecognitionTask(reason: reason)
    }
  }

  private func startLegacyRecognitionTask(reason: String) {
    guard isRunning, !modernActive, let recognizer = speechRecognizer else { return }

    taskGeneration += 1
    let gen = taskGeneration
    lastText = ""
    taskStartedAt = Date()
    lastResultAt = Date()
    receivedAnyResultInTask = false
    emit("log", "启动旧版识别任务 #\(gen) (reason=\(reason))")

    let request = SFSpeechAudioBufferRecognitionRequest()
    request.shouldReportPartialResults = true
    request.taskHint = .dictation
    if #available(iOS 16.0, *) {
      request.addsPunctuation = true
    }
    if isOnDevice {
      request.requiresOnDeviceRecognition = true
    }
    if !contextualTerms.isEmpty {
      request.contextualStrings = Array(contextualTerms.prefix(100))
    }

    let oldRequest = recognitionRequest
    let oldTask = recognitionTask
    requestLock.lock()
    recognitionRequest = request
    requestLock.unlock()

    oldRequest?.endAudio()
    oldTask?.cancel()

    recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
      guard let self = self else { return }
      DispatchQueue.main.async {
        guard self.isRunning, !self.modernActive, self.taskGeneration == gen else { return }

        if let result = result {
          self.consecutiveErrors = 0
          self.receivedAnyResultInTask = true
          self.lastResultAt = Date()
          let text = result.bestTranscription.formattedString
          self.lastText = text
          self.emit("text", text)
          if result.isFinal {
            self.emit("segment_end", text)
            self.lastText = ""
            self.startLegacyRecognitionTask(reason: "is_final")
            return
          }
        }

        if let error = error {
          let nsErr = error as NSError
          self.emit("log", "旧版任务 #\(gen) 错误：domain=\(nsErr.domain) code=\(nsErr.code)")
          if !self.lastText.isEmpty {
            self.emit("segment_end", self.lastText)
            self.lastText = ""
          }
          if self.receivedAnyResultInTask || nsErr.code == 1110 || nsErr.code == 203 {
            self.consecutiveErrors = 0
          } else {
            self.consecutiveErrors += 1
          }
          if self.consecutiveErrors <= 5 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
              guard let self = self, self.isRunning, !self.modernActive, self.taskGeneration == gen else { return }
              self.startLegacyRecognitionTask(reason: "recover_\(nsErr.code)")
            }
          } else {
            self.emit("error", "苹果语音识别中断：\(error.localizedDescription)")
            self.stopSession()
          }
        }
      }
    }
  }

  private func stopSession() {
    isRunning = false
    taskGeneration += 1

    // 停止新版 SpeechAnalyzer
    let finishInput = modernInputFinish
    let finalizeAnalyzer = modernFinalize
    modernInputFinish = nil
    modernFinalize = nil
    finishInput?()
    if let finalizeAnalyzer = finalizeAnalyzer {
      Task { await finalizeAnalyzer() }
    }
    modernResultsTask?.cancel()
    modernResultsTask = nil
    modernAnalyzerTask?.cancel()
    modernAnalyzerTask = nil
    modernActive = false

    // 停止旧版 SFSpeechRecognizer
    watchdogTimer?.invalidate()
    watchdogTimer = nil
    requestLock.lock()
    recognitionRequest?.endAudio()
    recognitionRequest = nil
    requestLock.unlock()
    recognitionTask?.cancel()
    recognitionTask = nil

    if tapInstalled {
      audioEngine.inputNode.removeTap(onBus: 0)
      tapInstalled = false
    }
    if audioEngine.isRunning {
      audioEngine.stop()
    }
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }
}
