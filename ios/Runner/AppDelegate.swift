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

/// 原生调用苹果 SFSpeechRecognizer（优先端侧离线识别，停顿感知平滑轮换 + 详细诊断日志）。
final class AppleSpeechPlugin: NSObject, FlutterPlugin, FlutterStreamHandler {
  private var eventSink: FlutterEventSink?
  private let audioEngine = AVAudioEngine()
  private var speechRecognizer: SFSpeechRecognizer?
  private let requestLock = NSLock()
  private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
  private var recognitionTask: SFSpeechRecognitionTask?
  private var watchdogTimer: Timer?

  private var isRunning = false
  private var tapInstalled = false
  private var isOnDevice = false
  private var taskGeneration = 0
  private var consecutiveErrors = 0
  private var localeId = "ja-JP"
  private var contextualTerms: [String] = []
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
      let rec = SFSpeechRecognizer(locale: Locale(identifier: "ja-JP"))
      result(rec != nil)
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
    SFSpeechRecognizer.requestAuthorization { [weak self] authStatus in
      guard let self = self else { return }
      guard authStatus == .authorized else {
        DispatchQueue.main.async {
          result(FlutterError(
            code: "SPEECH_DENIED",
            message: "没有语音识别权限，请在 iPhone「设置 → 隐私与安全性 → 语音识别」中允许本应用。",
            details: nil
          ))
        }
        return
      }
      self.requestMicPermission { granted in
        DispatchQueue.main.async {
          guard granted else {
            result(FlutterError(
              code: "MIC_DENIED",
              message: "没有麦克风权限，请在 iPhone「设置 → 隐私与安全性 → 麦克风」中允许本应用。",
              details: nil
            ))
            return
          }
          do {
            try self.startSession()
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
  }

  private func requestMicPermission(_ completion: @escaping (Bool) -> Void) {
    if #available(iOS 17.0, *) {
      AVAudioApplication.requestRecordPermission(completionHandler: completion)
    } else {
      AVAudioSession.sharedInstance().requestRecordPermission(completion)
    }
  }

  private func startSession() throws {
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
    consecutiveErrors = 0
    emit("ready", isOnDevice ? "on_device" : "online")
    emit("log", "AVAudioEngine 已启动 (\(Int(format.sampleRate))Hz)，onDevice=\(isOnDevice)")
    startRecognitionTask(reason: "initial")

    // 每 2 秒检查一次：只在合适停顿或接近系统上限时轮换，避免在老师说话中间强行切断
    watchdogTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
      self?.checkRotation()
    }
  }

  private func checkRotation() {
    guard isRunning else { return }
    let now = Date()
    let age = now.timeIntervalSince(taskStartedAt)
    let idle = now.timeIntervalSince(lastResultAt)

    // 离线模式上限放宽（软轮换 90s 等停顿，硬轮换 150s）；在线模式软轮换 45s，硬轮换 55s
    let softLimit: TimeInterval = isOnDevice ? 90.0 : 45.0
    let hardLimit: TimeInterval = isOnDevice ? 150.0 : 55.0

    if (age >= softLimit && idle >= 0.8) || age >= hardLimit {
      let reason = age >= hardLimit ? "hard_limit(\(Int(age))s)" : "pause_rotate(\(Int(age))s)"
      if !lastText.isEmpty {
        emit("segment_end", lastText)
        lastText = ""
      }
      startRecognitionTask(reason: reason)
    }
  }

  private func startRecognitionTask(reason: String) {
    guard isRunning, let recognizer = speechRecognizer else { return }

    taskGeneration += 1
    let gen = taskGeneration
    lastText = ""
    taskStartedAt = Date()
    lastResultAt = Date()
    receivedAnyResultInTask = false
    emit("log", "启动识别任务 #\(gen) (reason=\(reason))")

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

    // 先把新 request 挂到音频 tap 上，再结束旧 task，尽量减少切换瞬间的音频丢失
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
        guard self.isRunning, self.taskGeneration == gen else { return }

        if let result = result {
          self.consecutiveErrors = 0
          self.receivedAnyResultInTask = true
          self.lastResultAt = Date()
          let text = result.bestTranscription.formattedString
          self.lastText = text
          self.emit("text", text)
          if result.isFinal {
            self.emit("log", "任务 #\(gen) 返回 isFinal (len=\(text.count))")
            self.emit("segment_end", text)
            self.lastText = ""
            self.startRecognitionTask(reason: "is_final")
            return
          }
        }

        if let error = error {
          let nsErr = error as NSError
          self.emit("log", "任务 #\(gen) 结束/错误：domain=\(nsErr.domain) code=\(nsErr.code) msg=\(nsErr.localizedDescription)")
          if !self.lastText.isEmpty {
            self.emit("segment_end", self.lastText)
            self.lastText = ""
          }
          // 若任务已经正常运行过或只是静音超时（1110 / 203），不算连续启动失败
          if self.receivedAnyResultInTask || nsErr.code == 1110 || nsErr.code == 203 {
            self.consecutiveErrors = 0
          } else {
            self.consecutiveErrors += 1
          }
          if self.consecutiveErrors <= 5 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
              guard let self = self, self.isRunning, self.taskGeneration == gen else { return }
              self.startRecognitionTask(reason: "recover_\(nsErr.code)")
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
