import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../core/app_settings.dart';
import 'apple_speech_engine.dart';
import 'asr_engine.dart';
import 'local_sherpa_engine.dart';
import 'windows_live_captions_engine.dart';

AsrEngine createAsrEngine(AppSettings s, {List<String> hintTerms = const []}) {
  final p = s.asrProvider;
  final key = s.asrKey(p);
  final model = s.asrModel(p);
  switch (p) {
    case AsrProvider.demo:
      return DemoAsrEngine();
    case AsrProvider.windowsLiveCaptions:
      return WindowsLiveCaptionsAsrEngine();
    case AsrProvider.appleSpeech:
      return AppleSpeechAsrEngine(terms: hintTerms);
    case AsrProvider.localSherpa:
      return LocalSherpaAsrEngine(customModelDir: s.localModelDir);
    case AsrProvider.soniox:
      return SonioxAsrEngine(apiKey: key, model: model, terms: hintTerms);
    case AsrProvider.deepgram:
      return DeepgramAsrEngine(apiKey: key, model: model);
    case AsrProvider.openai:
      return OpenAiAsrEngine(apiKey: key, model: model, terms: hintTerms);
  }
}

// ---------------------------------------------------------------------------
// Soniox：token 流，is_final 的 token 不会再变；"<end>" 表示一句话结束。
// ---------------------------------------------------------------------------
class SonioxAsrEngine extends WsAsrEngine {
  SonioxAsrEngine({required this.apiKey, required this.model, this.terms = const []});

  final String apiKey;
  final String model;
  final List<String> terms;

  @override
  Uri get uri => Uri.parse('wss://stt-rt.soniox.com/transcribe-websocket');

  @override
  void onOpen() {
    sendText(jsonEncode({
      'api_key': apiKey,
      'model': model,
      'audio_format': 'pcm_s16le',
      'sample_rate': sampleRate,
      'num_channels': 1,
      'language_hints': ['ja'],
      'enable_endpoint_detection': true,
      if (terms.isNotEmpty) 'context': {'terms': terms},
    }));
  }

  @override
  void onMessage(dynamic message) {
    if (message is! String) return;
    final j = jsonDecode(message) as Map<String, dynamic>;
    if (j['error_code'] != null || j['error_message'] != null) {
      emit(AsrError('Soniox 错误 ${j['error_code'] ?? ''}：${j['error_message'] ?? ''}'));
      return;
    }
    final tokens = (j['tokens'] as List?) ?? const [];
    final finalBuf = StringBuffer();
    final partialBuf = StringBuffer();
    var endpoint = false;
    for (final t in tokens) {
      final text = (t['text'] as String?) ?? '';
      if (text == '<end>') {
        endpoint = true;
        continue;
      }
      if (text == '<fin>') continue;
      if (t['is_final'] == true) {
        finalBuf.write(text);
      } else {
        partialBuf.write(text);
      }
    }
    if (finalBuf.isNotEmpty) emit(AsrFinal(tidyCjk(finalBuf.toString())));
    if (endpoint) emit(const AsrEndpoint());
    emit(AsrPartial(tidyCjk(partialBuf.toString())));
  }

  @override
  void sendAudio(Uint8List pcm) => sendBytes(pcm);

  // 发送空帧表示音频结束，服务端会返回剩余结果后断开。
  @override
  void sendFinish() => sendText('');
}

// ---------------------------------------------------------------------------
// Deepgram：Results 消息，is_final 表示该段确定；speech_final / UtteranceEnd 表示停顿。
// ---------------------------------------------------------------------------
class DeepgramAsrEngine extends WsAsrEngine {
  DeepgramAsrEngine({required this.apiKey, required this.model});

  final String apiKey;
  final String model;

  @override
  Uri get uri => Uri.https('api.deepgram.com', '/v1/listen', {
        'model': model,
        'language': 'ja',
        'encoding': 'linear16',
        'sample_rate': '$sampleRate',
        'channels': '1',
        'interim_results': 'true',
        'punctuate': 'true',
        'smart_format': 'true',
        'endpointing': '400',
        'utterance_end_ms': '1200',
      }).replace(scheme: 'wss');

  @override
  Map<String, dynamic> get headers => {'Authorization': 'Token $apiKey'};

  @override
  void onOpen() {}

  @override
  void onMessage(dynamic message) {
    if (message is! String) return;
    final j = jsonDecode(message) as Map<String, dynamic>;
    switch (j['type']) {
      case 'Results':
        final alts = (j['channel']?['alternatives'] as List?) ?? const [];
        final text = alts.isEmpty ? '' : tidyCjk((alts.first['transcript'] as String?) ?? '');
        if (j['is_final'] == true) {
          if (text.isNotEmpty) emit(AsrFinal(text));
          emit(const AsrPartial(''));
          if (j['speech_final'] == true) emit(const AsrEndpoint());
        } else {
          emit(AsrPartial(text));
        }
      case 'UtteranceEnd':
        emit(const AsrEndpoint());
      case 'Error':
        emit(AsrError('Deepgram 错误：${j['description'] ?? j['message'] ?? message}'));
    }
  }

  @override
  void sendAudio(Uint8List pcm) => sendBytes(pcm);

  @override
  void sendFinish() => sendText(jsonEncode({'type': 'CloseStream'}));
}

// ---------------------------------------------------------------------------
// OpenAI Realtime（仅转写模式）：服务端 VAD 切句，delta 增量 + completed 确定。
// ---------------------------------------------------------------------------
class OpenAiAsrEngine extends WsAsrEngine {
  OpenAiAsrEngine({required this.apiKey, required this.model, this.terms = const []});

  final String apiKey;
  final String model;
  final List<String> terms;

  /// item_id -> 正在识别的文本（保持插入顺序）
  final _pending = <String, String>{};

  @override
  int get sampleRate => 24000;

  @override
  Uri get uri => Uri.parse('wss://api.openai.com/v1/realtime?intent=transcription');

  @override
  Map<String, dynamic> get headers => {'Authorization': 'Bearer $apiKey'};

  @override
  void onOpen() {
    sendText(jsonEncode({
      'type': 'session.update',
      'session': {
        'type': 'transcription',
        'audio': {
          'input': {
            'format': {'type': 'audio/pcm', 'rate': sampleRate},
            'noise_reduction': {'type': 'far_field'},
            'transcription': {
              'model': model,
              'language': 'ja',
              if (terms.isNotEmpty) 'prompt': '大学の講義。専門用語：${terms.join('、')}',
            },
            'turn_detection': {
              'type': 'server_vad',
              'threshold': 0.5,
              'prefix_padding_ms': 300,
              'silence_duration_ms': 500,
            },
          },
        },
      },
    }));
  }

  void _emitPartial() => emit(AsrPartial(_pending.values.join()));

  @override
  void onMessage(dynamic message) {
    if (message is! String) return;
    final j = jsonDecode(message) as Map<String, dynamic>;
    final type = j['type'] as String? ?? '';
    final id = j['item_id'] as String? ?? '';
    switch (type) {
      case 'input_audio_buffer.committed':
        _pending.putIfAbsent(id, () => '');
      case 'conversation.item.input_audio_transcription.delta':
        _pending[id] = (_pending[id] ?? '') + ((j['delta'] as String?) ?? '');
        _emitPartial();
      case 'conversation.item.input_audio_transcription.completed':
        _pending.remove(id);
        final text = tidyCjk(((j['transcript'] as String?) ?? '').trim());
        if (text.isNotEmpty) emit(AsrFinal(text));
        emit(const AsrEndpoint());
        _emitPartial();
      case 'conversation.item.input_audio_transcription.failed':
        _pending.remove(id);
        _emitPartial();
      case 'error':
        if (isClosing) return; // 收尾时 buffer 为空的报错忽略
        final err = j['error'];
        emit(AsrError('OpenAI 错误：${err is Map ? err['message'] : err}'));
    }
  }

  @override
  void sendAudio(Uint8List pcm) => sendText(jsonEncode({
        'type': 'input_audio_buffer.append',
        'audio': base64Encode(pcm),
      }));

  @override
  void sendFinish() => sendText(jsonEncode({'type': 'input_audio_buffer.commit'}));
}

// ---------------------------------------------------------------------------
// 演示模式：不需要麦克风和 Key，模拟老师讲课，用于体验界面和翻译。
// ---------------------------------------------------------------------------
class DemoAsrEngine extends AsrEngine {
  DemoAsrEngine({this.charInterval = const Duration(milliseconds: 90)});

  final Duration charInterval;
  Timer? _timer;
  int _sentence = 0;
  int _char = 0;
  int _pause = 0;

  static const script = <String>[
    'それでは、今日の授業を始めます。',
    '前回は需要と供給の基本的な考え方について説明しましたね。',
    '今日はその続きとして、価格弾力性という概念を扱います。',
    '価格弾力性とは、価格が一パーセント変化したときに、需要量が何パーセント変化するかを表す指標です。',
    'たとえば、お米のような生活必需品は、値段が上がってもあまり買う量が減りません。',
    'こういう場合、需要は非弾力的だと言います。',
    '逆に、旅行や外食のような贅沢品は、値段が上がると需要が大きく減ります。',
    'ここまでで何か質問はありますか。',
    'では、来週までにテキストの第三章を読んでおいてください。',
    'レポートの締め切りは十二月十日です。',
  ];

  @override
  bool get needsAudio => false;

  @override
  Future<void> connect() async {
    _timer = Timer.periodic(charInterval, (_) => _tick());
  }

  void _tick() {
    if (_pause > 0) {
      _pause--;
      return;
    }
    final s = script[_sentence % script.length];
    _char++;
    if (_char >= s.length) {
      emit(AsrFinal(s));
      emit(const AsrPartial(''));
      emit(const AsrEndpoint());
      _sentence++;
      _char = 0;
      _pause = 8;
    } else {
      emit(AsrPartial(s.substring(0, _char)));
    }
  }

  @override
  void sendAudio(Uint8List pcm) {}

  @override
  Future<void> close() async {
    _timer?.cancel();
    await disposeEvents();
  }
}
