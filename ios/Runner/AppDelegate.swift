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

/// 原生调用苹果 SFSpeechRecognizer（优先端侧离线识别，自动分段续听突破 1 分钟限制）。
final class AppleSpeechPlugin: NSObject, FlutterPlugin, FlutterStreamHandler {
  private var eventSink: FlutterEventSink?
  private let audioEngine = AVAudioEngine()
  private var speechRecognizer: SFSpeechRecognizer?
  private let requestLock = NSLock()
  private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
  private var recognitionTask: SFSpeechRecognitionTask?
  private var restartTimer: Timer?

  private var isRunning = false
  private var tapInstalled = false
  private var taskGeneration = 0
  private var consecutiveErrors = 0
  private var localeId = "ja-JP"
  private var contextualTerms: [String] = []
  private var lastText = ""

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
    startRecognitionTask()
    emit("ready", recognizer.supportsOnDeviceRecognition ? "on_device" : "online")
  }

  private func startRecognitionTask() {
    guard isRunning, let recognizer = speechRecognizer else { return }

    restartTimer?.invalidate()
    restartTimer = nil

    taskGeneration += 1
    let gen = taskGeneration
    lastText = ""

    let request = SFSpeechAudioBufferRecognitionRequest()
    request.shouldReportPartialResults = true
    request.taskHint = .dictation
    if #available(iOS 16.0, *) {
      request.addsPunctuation = true
    }
    if recognizer.supportsOnDeviceRecognition {
      request.requiresOnDeviceRecognition = true
    }
    if !contextualTerms.isEmpty {
      request.contextualStrings = Array(contextualTerms.prefix(100))
    }

    requestLock.lock()
    recognitionRequest?.endAudio()
    recognitionRequest = request
    requestLock.unlock()

    recognitionTask?.cancel()
    recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
      guard let self = self else { return }
      DispatchQueue.main.async {
        guard self.isRunning, self.taskGeneration == gen else { return }

        if let result = result {
          self.consecutiveErrors = 0
          let text = result.bestTranscription.formattedString
          self.lastText = text
          self.emit("text", text)
          if result.isFinal {
            self.emit("segment_end", text)
            self.startRecognitionTask()
            return
          }
        }

        if let error = error {
          if !self.lastText.isEmpty {
            self.emit("segment_end", self.lastText)
            self.lastText = ""
          }
          self.consecutiveErrors += 1
          // 静音超时或单次任务结束时自动无缝重启；仅连续多次立即失败才报错
          if self.consecutiveErrors <= 5 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
              guard let self = self, self.isRunning, self.taskGeneration == gen else { return }
              self.startRecognitionTask()
            }
          } else {
            self.emit("error", "苹果语音识别中断：\(error.localizedDescription)")
            self.stopSession()
          }
        }
      }
    }

    // 每 50 秒主动平滑轮换一次任务，避免长时间听课触发系统单次任务上限
    restartTimer = Timer.scheduledTimer(withTimeInterval: 50.0, repeats: false) { [weak self] _ in
      guard let self = self, self.isRunning, self.taskGeneration == gen else { return }
      if !self.lastText.isEmpty {
        self.emit("segment_end", self.lastText)
        self.lastText = ""
      }
      self.startRecognitionTask()
    }
  }

  private func stopSession() {
    isRunning = false
    taskGeneration += 1
    restartTimer?.invalidate()
    restartTimer = nil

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
