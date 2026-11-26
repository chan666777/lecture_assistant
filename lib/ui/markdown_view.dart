import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:material_ui/material_ui.dart';

import '../main.dart' show zhTextStyle;

/// 统一的 Markdown 渲染组件（支持标题、列表、加粗、引用、表格、代码块和文字选中复制）。
class MarkdownView extends StatelessWidget {
  const MarkdownView({
    super.key,
    required this.data,
    this.textColor,
    this.fontSize = 14,
  });

  final String data;
  final Color? textColor;
  final double fontSize;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final fg = textColor ?? cs.onSurface;
    final base = zhTextStyle(TextStyle(fontSize: fontSize, height: 1.55, color: fg));

    final sheet = MarkdownStyleSheet(
      a: base.copyWith(color: cs.primary, decoration: TextDecoration.underline),
      p: base,
      pPadding: const EdgeInsets.only(bottom: 6),
      listBullet: base,
      listIndent: 20,
      h1: base.copyWith(fontSize: fontSize + 6, fontWeight: FontWeight.bold, height: 1.35),
      h1Padding: const EdgeInsets.only(top: 10, bottom: 4),
      h2: base.copyWith(fontSize: fontSize + 4, fontWeight: FontWeight.bold, height: 1.4),
      h2Padding: const EdgeInsets.only(top: 8, bottom: 4),
      h3: base.copyWith(fontSize: fontSize + 2, fontWeight: FontWeight.w600, height: 1.4),
      h3Padding: const EdgeInsets.only(top: 6, bottom: 2),
      h4: base.copyWith(fontSize: fontSize + 1, fontWeight: FontWeight.w600),
      h5: base.copyWith(fontWeight: FontWeight.w600),
      h6: base.copyWith(fontWeight: FontWeight.w600, color: cs.onSurfaceVariant),
      em: base.copyWith(fontStyle: FontStyle.italic),
      strong: base.copyWith(fontWeight: FontWeight.bold),
      del: base.copyWith(decoration: TextDecoration.lineThrough),
      blockquote: base.copyWith(color: cs.onSurfaceVariant),
      blockquoteDecoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.45),
        border: Border(left: BorderSide(color: cs.primary, width: 3)),
        borderRadius: BorderRadius.circular(4),
      ),
      blockquotePadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      code: TextStyle(
        fontFamily: 'monospace',
        fontSize: fontSize - 1,
        color: cs.primary,
        backgroundColor: cs.surfaceContainerHighest.withValues(alpha: 0.65),
      ),
      codeblockDecoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.65),
        borderRadius: BorderRadius.circular(8),
      ),
      codeblockPadding: const EdgeInsets.all(10),
      tableBorder: TableBorder.all(color: cs.outlineVariant, width: 1),
      tableHead: base.copyWith(fontWeight: FontWeight.w600),
      tableBody: base,
      tableCellsPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      horizontalRuleDecoration: BoxDecoration(
        border: Border(top: BorderSide(color: cs.outlineVariant, width: 1)),
      ),
    );

    return MarkdownBody(
      data: data,
      selectable: true,
      styleSheet: sheet,
      softLineBreak: true,
    );
  }
}
