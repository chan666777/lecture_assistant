import 'dart:async';

/// 把 ASR 的“确定文本”切成适合翻译的句子。
///
/// 规则：遇到句末标点（。！？）立即切句；收到停顿信号时把剩余部分作为一句；
/// 太长且没有句号时在最后一个“、”处切开；一段时间没有新文本也会自动切句。
class Segmenter {
  Segmenter({
    required this.onSentence,
    this.idleFlush = const Duration(milliseconds: 2500),
    this.maxLength = 110,
  });

  final void Function(String sentence) onSentence;
  final Duration idleFlush;
  final int maxLength;

  static final _sentenceEnd = RegExp(r'[。！？!?]+[」』）)】]*');

  String _buffer = '';
  Timer? _idleTimer;

  /// 已确定但还未成句的文本。
  String get pending => _buffer;

  void addFinal(String text) {
    if (text.isEmpty) return;
    _buffer += text;
    _extract();
    _idleTimer?.cancel();
    if (_buffer.trim().isNotEmpty) _idleTimer = Timer(idleFlush, flush);
  }

  void endpoint() => flush();

  void flush() {
    _idleTimer?.cancel();
    final s = _buffer.trim();
    _buffer = '';
    if (s.isNotEmpty) onSentence(s);
  }

  void reset() {
    _idleTimer?.cancel();
    _buffer = '';
  }

  void dispose() => _idleTimer?.cancel();

  void _extract() {
    while (true) {
      final m = _sentenceEnd.firstMatch(_buffer);
      if (m == null) break;
      final s = _buffer.substring(0, m.end).trim();
      _buffer = _buffer.substring(m.end);
      if (s.isNotEmpty) onSentence(s);
    }
    while (_buffer.length > maxLength) {
      final comma = _buffer.lastIndexOf('、', maxLength);
      final cut = comma >= maxLength ~/ 3 ? comma + 1 : maxLength;
      final s = _buffer.substring(0, cut).trim();
      _buffer = _buffer.substring(cut);
      if (s.isNotEmpty) onSentence(s);
    }
  }
}

/// 解析术语表：每行“日语=中文”，也支持全角＝和 Tab；只写日语也可以。
Map<String, String> parseGlossary(String raw) {
  final map = <String, String>{};
  for (final line in raw.split(RegExp(r'\r?\n'))) {
    final l = line.trim();
    if (l.isEmpty || l.startsWith('#')) continue;
    final parts = l.split(RegExp(r'[=＝\t]'));
    final ja = parts.first.trim();
    if (ja.isEmpty) continue;
    map[ja] = parts.length > 1 ? parts.sublist(1).join('=').trim() : '';
  }
  return map;
}
