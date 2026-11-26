import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:record/record.dart';

import '../asr/apple_speech_engine.dart';
import '../asr/model_manager.dart';
import '../asr/windows_live_captions_engine.dart';
import '../audio/system_audio.dart';
import '../core/app_logger.dart';
import '../core/app_settings.dart';
import '../llm/translator.dart';

class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key, required this.settings});

  final AppSettings settings;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  List<InputDevice> _devices = const [];
  int _llmFormVersion = 0;
  bool _testing = false;
  String? _testResult;
  bool _testOk = false;

  LocalModelFiles? _localModel;
  bool _checkingModel = true;
  bool _downloading = false;
  ModelDownloadProgress? _downloadProgress;
  String? _downloadError;

  AppSettings get s => widget.settings;

  @override
  void initState() {
    super.initState();
    _loadDevices();
    _checkLocalModel();
  }

  Future<void> _loadDevices() async {
    final rec = AudioRecorder();
    try {
      final list = await rec.listInputDevices();
      if (mounted) setState(() => _devices = list);
    } catch (_) {
      // 某些平台不支持枚举设备，忽略
    } finally {
      await rec.dispose();
    }
  }

  Future<void> _checkLocalModel() async {
    setState(() => _checkingModel = true);
    final resolved = await LocalModelManager.resolve(customDir: s.localModelDir);
    if (!mounted) return;
    setState(() {
      _localModel = resolved;
      _checkingModel = false;
    });
  }

  Future<void> _downloadModel() async {
    setState(() {
      _downloading = true;
      _downloadError = null;
      _downloadProgress = const ModelDownloadProgress('准备下载…', 0);
    });
    try {
      final files = await LocalModelManager.download(
        onProgress: (p) {
          if (mounted) setState(() => _downloadProgress = p);
        },
      );
      if (!mounted) return;
      setState(() {
        _localModel = files;
        _downloading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _downloadError = e.toString().replaceFirst('Exception: ', '');
        _downloading = false;
      });
    }
  }

  Future<void> _deleteModel() async {
    await LocalModelManager.deleteDefault();
    await _checkLocalModel();
  }

  Future<void> _showLogs() async {
    await showDialog<void>(
      context: context,
      builder: (ctx) {
        final content = AppLogger.dump();
        return AlertDialog(
          title: const Text('运行日志'),
          content: SizedBox(
            width: 640,
            height: 420,
            child: SingleChildScrollView(
              reverse: true,
              child: SelectableText(
                content.isEmpty ? '暂无日志记录' : content,
                style: const TextStyle(fontFamily: 'monospace', fontSize: 12, height: 1.4),
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () async {
                await AppLogger.clear();
                if (ctx.mounted) Navigator.pop(ctx);
              },
              child: const Text('清空'),
            ),
            TextButton(
              onPressed: () {
                Clipboard.setData(ClipboardData(text: AppLogger.dump()));
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(content: Text('已复制运行日志')),
                );
              },
              child: const Text('复制'),
            ),
            FilledButton(onPressed: () => Navigator.pop(ctx), child: const Text('关闭')),
          ],
        );
      },
    );
  }

  Future<void> _testTranslation() async {
    setState(() {
      _testing = true;
      _testResult = null;
    });
    final t = Translator(s);
    try {
      final buf = StringBuffer();
      await for (final chunk in t.translate(text: '本日は価格弾力性について説明します。レポートの締め切りは来週の金曜日です。')) {
        buf.write(chunk);
      }
      _testOk = true;
      _testResult = buf.toString().trim();
    } catch (e) {
      _testOk = false;
      _testResult = e.toString().replaceFirst('Exception: ', '');
    } finally {
      t.dispose();
      if (mounted) setState(() => _testing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: s,
      builder: (context, _) {
        final p = s.asrProvider;
        final cs = Theme.of(context).colorScheme;
        final hintStyle = Theme.of(context).textTheme.bodySmall?.copyWith(color: cs.outline);
        final deviceIds = _devices.map((d) => d.id).toSet();
        final deviceValue = deviceIds.contains(s.inputDeviceId) ? s.inputDeviceId : '';
        return Scaffold(
          appBar: AppBar(title: const Text('设置')),
          body: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 760),
              child: ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  const _Section('语音识别'),
                  DropdownButtonFormField<AsrProvider>(
                    key: ValueKey('provider-${p.name}'),
                    initialValue: p,
                    decoration: const InputDecoration(labelText: '识别服务', border: OutlineInputBorder()),
                    items: [
                      for (final e in AsrProvider.values)
                        if ((e != AsrProvider.windowsLiveCaptions || WindowsLiveCaptionsAsrEngine.isSupported) &&
                            (e != AsrProvider.appleSpeech || AppleSpeechAsrEngine.isSupported))
                          DropdownMenuItem(value: e, child: Text(e.label)),
                    ],
                    onChanged: (v) {
                      if (v != null) s.asrProvider = v;
                    },
                  ),
                  const SizedBox(height: 4),
                  Text(_providerHint(p), style: hintStyle),

                  if (p.isLocal) ...[
                    const SizedBox(height: 12),
                    _buildLocalModelCard(context, cs, hintStyle),
                  ],

                  if (p.needsKey) ...[
                    const SizedBox(height: 12),
                    _Field(
                      key: ValueKey('asr-key-${p.name}'),
                      label: '${p.label} API Key',
                      initial: s.asrKey(p),
                      obscure: true,
                      onChanged: (v) => s.setAsrKey(p, v),
                    ),
                    const SizedBox(height: 12),
                    _Field(
                      key: ValueKey('asr-model-${p.name}'),
                      label: '模型（留空使用默认 ${p.defaultModel}）',
                      initial: s.asrModel(p) == p.defaultModel ? '' : s.asrModel(p),
                      hint: p.defaultModel,
                      onChanged: (v) => s.setAsrModel(p, v),
                    ),
                  ],

                  if (p.usesAppAudioCapture) ...[
                    const SizedBox(height: 12),
                    if (SystemAudioCapture.isSupported) ...[
                      DropdownButtonFormField<AudioSource>(
                        key: ValueKey('source-${s.audioSource.name}'),
                        initialValue: s.audioSource,
                        decoration: const InputDecoration(labelText: '音频来源', border: OutlineInputBorder()),
                        items: [
                          for (final src in AudioSource.values)
                            DropdownMenuItem(value: src, child: Text(src.label)),
                        ],
                        onChanged: (v) {
                          if (v != null) s.audioSource = v;
                        },
                      ),
                      const SizedBox(height: 4),
                      Text(
                        s.audioSource == AudioSource.systemAudio
                            ? '使用 Windows WASAPI Loopback 直接抓取电脑播放的网课声音（Zoom / Teams / 浏览器），无需安装虚拟声卡。'
                            : '使用麦克风采集线下教室老师的声音。',
                        style: hintStyle,
                      ),
                      const SizedBox(height: 12),
                    ],
                    if (s.audioSource == AudioSource.microphone || !SystemAudioCapture.isSupported)
                      DropdownButtonFormField<String>(
                        key: ValueKey('device-$deviceValue-${_devices.length}'),
                        initialValue: deviceValue,
                        isExpanded: true,
                        decoration: const InputDecoration(labelText: '麦克风设备', border: OutlineInputBorder()),
                        items: [
                          const DropdownMenuItem(value: '', child: Text('系统默认麦克风')),
                          for (final d in _devices)
                            DropdownMenuItem(value: d.id, child: Text(d.label, overflow: TextOverflow.ellipsis)),
                        ],
                        onChanged: (v) => s.inputDeviceId = v ?? '',
                      ),
                  ],

                  const _Section('翻译模型（OpenAI 兼容接口）'),
                  Wrap(spacing: 8, runSpacing: 8, children: [
                    for (final preset in llmPresets)
                      ActionChip(
                        label: Text(preset.name),
                        avatar: s.llmBaseUrl == preset.baseUrl ? const Icon(Icons.check, size: 16) : null,
                        onPressed: () {
                          s.llmBaseUrl = preset.baseUrl;
                          s.llmModel = preset.model;
                          setState(() => _llmFormVersion++);
                        },
                      ),
                  ]),
                  const SizedBox(height: 12),
                  _Field(
                    key: ValueKey('llm-base-$_llmFormVersion'),
                    label: 'API 地址（Base URL）',
                    initial: s.llmBaseUrl,
                    onChanged: (v) => s.llmBaseUrl = v,
                  ),
                  const SizedBox(height: 12),
                  _Field(
                    key: const ValueKey('llm-key'),
                    label: 'API Key',
                    initial: s.llmKey,
                    obscure: true,
                    onChanged: (v) => s.llmKey = v,
                  ),
                  const SizedBox(height: 12),
                  _Field(
                    key: ValueKey('llm-model-$_llmFormVersion'),
                    label: '模型名称',
                    initial: s.llmModel,
                    onChanged: (v) => s.llmModel = v,
                  ),
                  const SizedBox(height: 12),
                  Row(children: [
                    FilledButton.tonalIcon(
                      onPressed: _testing || !s.llmConfigured ? null : _testTranslation,
                      icon: const Icon(Icons.translate),
                      label: const Text('测试翻译'),
                    ),
                    const SizedBox(width: 12),
                    if (_testing) const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)),
                  ]),
                  if (_testResult != null) ...[
                    const SizedBox(height: 8),
                    SelectableText(
                      _testOk ? '✅ $_testResult' : '❌ $_testResult',
                      style: TextStyle(color: _testOk ? null : cs.error),
                    ),
                  ],

                  const _Section('笔记保存位置'),
                  _Field(
                    key: const ValueKey('export-root'),
                    label: '课堂笔记根目录（留空使用默认：文档/课堂同传记录）',
                    initial: s.exportRoot,
                    hint: '例如：D:\\Notes\\日语课堂',
                    onChanged: (v) => s.exportRoot = v,
                  ),
                  const SizedBox(height: 4),
                  Text('你在首页创建的文件夹和课程会同步镜像到此目录下，每门课生成一份 课堂笔记.md。', style: hintStyle),

                  const _Section('全局术语表'),
                  _Field(
                    key: const ValueKey('glossary'),
                    label: '全局术语表（所有课程生效；文件夹和单门课程也可各自配置专属术语表）',
                    initial: s.glossary,
                    hint: '每行一条，格式：日语=中文\n価格弾力性=价格弹性\n需要曲線=需求曲线',
                    minLines: 4,
                    maxLines: 12,
                    onChanged: (v) => s.glossary = v,
                  ),
                  const SizedBox(height: 4),
                  Text('术语会同时提供给语音识别（提高识别率）和翻译（统一译法）。', style: hintStyle),

                  const _Section('诊断日志'),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      OutlinedButton.icon(
                        onPressed: _showLogs,
                        icon: const Icon(Icons.article_outlined),
                        label: const Text('查看运行日志'),
                      ),
                      OutlinedButton.icon(
                        onPressed: () {
                          Clipboard.setData(ClipboardData(text: AppLogger.dump()));
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(content: Text('已复制运行日志到剪贴板')),
                          );
                        },
                        icon: const Icon(Icons.copy_outlined),
                        label: const Text('复制日志'),
                      ),
                    ],
                  ),
                  if (AppLogger.logFilePath != null) ...[
                    const SizedBox(height: 4),
                    SelectableText('日志文件：${AppLogger.logFilePath}', style: hintStyle),
                  ],
                  const SizedBox(height: 24),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildLocalModelCard(BuildContext context, ColorScheme cs, TextStyle? hintStyle) {
    return Card(
      elevation: 0,
      color: cs.surfaceContainerHighest.withValues(alpha: 0.45),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: cs.outlineVariant),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  _localModel != null ? Icons.check_circle : Icons.download_for_offline_outlined,
                  color: _localModel != null ? Colors.green : cs.primary,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _checkingModel
                        ? '正在检查本地模型…'
                        : _localModel != null
                            ? '本地模型已就绪（Silero VAD + SenseVoice int8）'
                            : '尚未下载本地模型（约 158 MB，完全离线零费用）',
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                ),
              ],
            ),
            if (_localModel != null) ...[
              const SizedBox(height: 6),
              SelectableText('目录：${_localModel!.dir}', style: hintStyle),
            ],
            if (_downloading && _downloadProgress != null) ...[
              const SizedBox(height: 10),
              Text(_downloadProgress!.stage, style: Theme.of(context).textTheme.bodySmall),
              const SizedBox(height: 6),
              LinearProgressIndicator(value: _downloadProgress!.progress),
            ],
            if (_downloadError != null) ...[
              const SizedBox(height: 8),
              SelectableText('❌ $_downloadError', style: TextStyle(color: cs.error)),
            ],
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                if (_localModel == null)
                  FilledButton.icon(
                    onPressed: _downloading ? null : _downloadModel,
                    icon: const Icon(Icons.download),
                    label: const Text('一键下载模型（158 MB）'),
                  )
                else
                  OutlinedButton.icon(
                    onPressed: _downloading ? null : _deleteModel,
                    icon: const Icon(Icons.delete_outline),
                    label: const Text('删除已下载模型'),
                  ),
                OutlinedButton.icon(
                  onPressed: _downloading ? null : _checkLocalModel,
                  icon: const Icon(Icons.refresh),
                  label: const Text('重新检查'),
                ),
              ],
            ),
            const SizedBox(height: 12),
            _Field(
              key: const ValueKey('local-model-dir'),
              label: '自定义模型目录（可选，留空使用默认目录）',
              initial: s.localModelDir,
              hint: '目录中需包含 silero_vad.onnx、model.int8.onnx、tokens.txt',
              onChanged: (v) {
                s.localModelDir = v;
                _checkLocalModel();
              },
            ),
          ],
        ),
      ),
    );
  }

  String _providerHint(AsrProvider p) => switch (p) {
        AsrProvider.demo => '模拟老师讲一段经济学课，不需要麦克风和 Key，用来体验界面和翻译效果。',
        AsrProvider.windowsLiveCaptions =>
          '直接调用 Windows 11 自带「实时字幕」（Win+Ctrl+L）：完全离线免费、无需下载大模型，'
              '既能识别电脑网课声音也能识别麦克风（在系统实时字幕右上角齿轮中开启「包含麦克风音频」并选择日语）。',
        AsrProvider.appleSpeech =>
          '直接调用 iOS 系统自带的苹果日语语音识别（SFSpeechRecognizer）：优先本机离线识别、免费免下载模型，'
              '支持课程术语表增强，自动分段续听不受单次 1 分钟限制，遇到逗号或停顿 1 秒即提交翻译。',
        AsrProvider.localSherpa => '使用 sherpa-onnx 在本机离线识别日语（SenseVoice int8 + Silero VAD），无需联网、零费用。',
        AsrProvider.soniox => '日语识别准确、延迟低，适合课堂实时字幕（推荐）。soniox.com 注册获取 Key。',
        AsrProvider.deepgram => '延迟很低，日语使用 nova-3 模型。deepgram.com 注册获取 Key。',
        AsrProvider.openai => '使用 OpenAI 实时转写，按停顿分句，字幕会以“整句”为单位出现。',
      };
}

class _Section extends StatelessWidget {
  const _Section(this.title);

  final String title;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 20, bottom: 12),
        child: Text(title,
            style: Theme.of(context).textTheme.titleMedium?.copyWith(
                  color: Theme.of(context).colorScheme.primary,
                  fontWeight: FontWeight.w600,
                )),
      );
}

class _Field extends StatefulWidget {
  const _Field({
    super.key,
    required this.label,
    required this.initial,
    required this.onChanged,
    this.hint,
    this.obscure = false,
    this.minLines,
    this.maxLines = 1,
  });

  final String label;
  final String initial;
  final String? hint;
  final bool obscure;
  final int? minLines;
  final int maxLines;
  final ValueChanged<String> onChanged;

  @override
  State<_Field> createState() => _FieldState();
}

class _FieldState extends State<_Field> {
  late final _ctrl = TextEditingController(text: widget.initial);
  late bool _hidden = widget.obscure;

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => TextField(
        controller: _ctrl,
        obscureText: _hidden,
        minLines: widget.minLines,
        maxLines: _hidden ? 1 : widget.maxLines,
        decoration: InputDecoration(
          labelText: widget.label,
          hintText: widget.hint,
          alignLabelWithHint: widget.maxLines > 1,
          border: const OutlineInputBorder(),
          suffixIcon: widget.obscure
              ? IconButton(
                  icon: Icon(_hidden ? Icons.visibility_outlined : Icons.visibility_off_outlined),
                  onPressed: () => setState(() => _hidden = !_hidden),
                )
              : null,
        ),
        onChanged: widget.onChanged,
      );
}
