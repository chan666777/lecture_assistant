import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 语音识别服务商。
enum AsrProvider {
  demo('演示模式（无需 Key）', ''),
  windowsLiveCaptions('Windows 自带实时字幕（推荐・免模型）', ''),
  appleSpeech('苹果自带语音识别（推荐・离线免费）', ''),
  localSherpa('本地离线（SenseVoice）', 'sense-voice-int8'),
  soniox('Soniox', 'stt-rt-v6'),
  deepgram('Deepgram', 'nova-3'),
  openai('OpenAI 实时转写', 'gpt-4o-transcribe');

  const AsrProvider(this.label, this.defaultModel);
  final String label;
  final String defaultModel;

  bool get needsKey =>
      this != AsrProvider.demo &&
      this != AsrProvider.localSherpa &&
      this != AsrProvider.windowsLiveCaptions &&
      this != AsrProvider.appleSpeech;
  bool get isLocal => this == AsrProvider.localSherpa;
  bool get usesAppAudioCapture =>
      this != AsrProvider.demo &&
      this != AsrProvider.windowsLiveCaptions &&
      this != AsrProvider.appleSpeech;
}

/// 音频采集来源（Windows 支持系统音频直录）。
enum AudioSource {
  microphone('麦克风（线下教室）'),
  systemAudio('电脑系统音频（线上网课）');

  const AudioSource(this.label);
  final String label;
}

/// AI 课堂助教后端。
enum AgentBackend {
  llmApi('大模型 API（DeepSeek 等・三端通用・推荐）'),
  localCodex('本机 Codex CLI（仅电脑端）');

  const AgentBackend(this.label);
  final String label;
}

/// OpenAI 兼容接口的预设（翻译 / Agent 共用）。
class LlmPreset {
  const LlmPreset(this.name, this.baseUrl, this.model);
  final String name;
  final String baseUrl;
  final String model;
}

const llmPresets = <LlmPreset>[
  LlmPreset('OpenAI', 'https://api.openai.com/v1', 'gpt-4o-mini'),
  LlmPreset('Gemini', 'https://generativelanguage.googleapis.com/v1beta/openai',
      'gemini-2.5-flash-lite'),
  LlmPreset('DeepSeek', 'https://api.deepseek.com/v1', 'deepseek-chat'),
  LlmPreset('通义千问', 'https://dashscope.aliyuncs.com/compatible-mode/v1',
      'qwen-plus'),
];

/// 所有用户设置，持久化在本地 SharedPreferences。
class AppSettings extends ChangeNotifier {
  AppSettings._(this._prefs);

  final SharedPreferences _prefs;

  static Future<AppSettings> load() async =>
      AppSettings._(await SharedPreferences.getInstance());

  String _s(String key, String fallback) => _prefs.getString(key) ?? fallback;

  Future<void> _set(String key, String value) async {
    await _prefs.setString(key, value);
    notifyListeners();
  }

  // ---------- 语音识别 ----------
  AsrProvider get asrProvider {
    final fallback = (!kIsWeb && Platform.isIOS)
        ? AsrProvider.appleSpeech
        : AsrProvider.demo;
    final name = _s('asr.provider', fallback.name);
    return AsrProvider.values
        .firstWhere((e) => e.name == name, orElse: () => fallback);
  }

  set asrProvider(AsrProvider p) => _set('asr.provider', p.name);

  String asrKey(AsrProvider p) => _s('asr.${p.name}.key', '').trim();
  Future<void> setAsrKey(AsrProvider p, String v) => _set('asr.${p.name}.key', v);

  String asrModel(AsrProvider p) {
    final v = _s('asr.${p.name}.model', '').trim();
    return v.isEmpty ? p.defaultModel : v;
  }

  Future<void> setAsrModel(AsrProvider p, String v) =>
      _set('asr.${p.name}.model', v);

  /// 录音设备 id，空字符串表示系统默认。
  String get inputDeviceId => _s('audio.device', '');
  set inputDeviceId(String v) => _set('audio.device', v);

  /// 音频采集来源：麦克风或 Windows 系统音频（WASAPI loopback）。
  AudioSource get audioSource {
    final name = _s('audio.source', AudioSource.microphone.name);
    return AudioSource.values
        .firstWhere((e) => e.name == name, orElse: () => AudioSource.microphone);
  }

  set audioSource(AudioSource v) => _set('audio.source', v.name);

  /// 自定义本地模型目录（留空则使用默认下载目录）。
  String get localModelDir => _s('asr.local.dir', '').trim();
  set localModelDir(String v) => _set('asr.local.dir', v);

  /// 课堂笔记导出根目录（留空 = 文档/课堂同传记录）。
  String get exportRoot => _s('library.exportRoot', '').trim();
  set exportRoot(String v) => _set('library.exportRoot', v);

  // ---------- AI 课堂助教 ----------
  AgentBackend get agentBackend {
    final name = _s('agent.backend', AgentBackend.llmApi.name);
    return AgentBackend.values
        .firstWhere((e) => e.name == name, orElse: () => AgentBackend.llmApi);
  }

  set agentBackend(AgentBackend v) => _set('agent.backend', v.name);

  String get codexExecutable => _s('agent.codex.exe', '').trim();
  set codexExecutable(String v) => _set('agent.codex.exe', v);

  String get codexModel => _s('agent.codex.model', '').trim();
  set codexModel(String v) => _set('agent.codex.model', v);

  /// 默认忽略 ~/.codex/config.toml 中可能失效的旧模型配置，直接用 Codex 默认模型。
  bool get codexIgnoreUserConfig => _prefs.getBool('agent.codex.ignoreUserConfig') ?? true;
  set codexIgnoreUserConfig(bool v) {
    _prefs.setBool('agent.codex.ignoreUserConfig', v);
    notifyListeners();
  }

  // ---------- 翻译大模型 ----------
  String get llmBaseUrl => _s('llm.baseUrl', llmPresets.first.baseUrl).trim();
  set llmBaseUrl(String v) => _set('llm.baseUrl', v);

  String get llmKey => _s('llm.key', '').trim();
  set llmKey(String v) => _set('llm.key', v);

  String get llmModel => _s('llm.model', llmPresets.first.model).trim();
  set llmModel(String v) => _set('llm.model', v);

  bool get llmConfigured => llmKey.isNotEmpty && llmBaseUrl.isNotEmpty;

  // ---------- 翻译与总结策略 ----------
  /// 每累积多少句打包翻译一次（默认 10 句，设为 1 即逐句翻译）。
  int get translateBatchSize => (_prefs.getInt('translate.batchSize') ?? 10).clamp(1, 30);
  set translateBatchSize(int v) {
    _prefs.setInt('translate.batchSize', v.clamp(1, 30));
    notifyListeners();
  }

  /// 批量翻译时额外附带的前文句数（默认 4 句）。
  int get translateContextCount => (_prefs.getInt('translate.contextCount') ?? 4).clamp(0, 15);
  set translateContextCount(int v) {
    _prefs.setInt('translate.contextCount', v.clamp(0, 15));
    notifyListeners();
  }

  /// 听课期间自动总结与分小节的间隔分钟数（默认 5 分钟，0 表示仅手动总结）。
  int get autoSummaryMinutes => (_prefs.getInt('summary.intervalMin') ?? 5).clamp(0, 30);
  set autoSummaryMinutes(int v) {
    _prefs.setInt('summary.intervalMin', v.clamp(0, 30));
    notifyListeners();
  }

  /// Agent 上下文自动总结压缩阈值（单位：k tokens，默认 700 表示 700k tokens）。
  int get agentCompactThresholdK =>
      (_prefs.getInt('agent.compactThresholdK') ?? 700).clamp(8, 2000);
  set agentCompactThresholdK(int v) {
    _prefs.setInt('agent.compactThresholdK', v.clamp(8, 2000));
    notifyListeners();
  }

  // ---------- 术语 ----------
  /// 全局术语表，每行一条：日语=中文
  String get glossary => _s('course.glossary', '');
  set glossary(String v) => _set('course.glossary', v);

  // ---------- 显示 ----------
  double get fontScale => _prefs.getDouble('ui.fontScale') ?? 1.0;
  set fontScale(double v) {
    _prefs.setDouble('ui.fontScale', v.clamp(0.7, 2.5));
    notifyListeners();
  }
}
