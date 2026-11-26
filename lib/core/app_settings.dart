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

  // ---------- 翻译大模型 ----------
  String get llmBaseUrl => _s('llm.baseUrl', llmPresets.first.baseUrl).trim();
  set llmBaseUrl(String v) => _set('llm.baseUrl', v);

  String get llmKey => _s('llm.key', '').trim();
  set llmKey(String v) => _set('llm.key', v);

  String get llmModel => _s('llm.model', llmPresets.first.model).trim();
  set llmModel(String v) => _set('llm.model', v);

  bool get llmConfigured => llmKey.isNotEmpty && llmBaseUrl.isNotEmpty;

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
