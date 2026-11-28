import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;

/// HTML → GFM 白名单转换。
///
/// 只保留 h1-h3、p、br、strong/b、em/i、del/s、code、pre、ul/ol/li、
/// blockquote、a[href]、img[src]（外链与 memo-attachment:// 原样）、
/// table 系列、hr；li 内 checkbox 转任务列表。
/// script/style/注释/事件属性/内联样式一律丢弃，未知标签只保留子节点内容。
/// 纯函数：只解析，不执行任何 HTML。
class MemoHtmlToMarkdown {
  const MemoHtmlToMarkdown._();

  /// 块级标签：出现时终止行内聚合，进入块渲染。
  static const _blockTags = {
    'h1', 'h2', 'h3', 'p', 'pre', 'ul', 'ol', 'blockquote', 'table', 'hr',
    'div', 'section', 'article', 'header', 'footer', 'main', 'aside', 'nav',
    'figure', 'figcaption', 'form', 'address', 'dl', 'dt', 'dd',
  };

  static String convert(String html) {
    if (html.trim().isEmpty) return '';
    final document = html_parser.parse(html);
    final body = document.body;
    if (body == null) return '';
    // 直接遍历 body 子节点；对 body 自身 switch 会落进 default 分支，
    // 把整篇内容当行内文本退化。
    final blocks = <String>[];
    for (final child in body.nodes) {
      _collectBlocks(child, blocks);
    }
    return blocks.where((b) => b.trim().isNotEmpty).join('\n\n').trim();
  }

  static void _collectBlocks(dom.Node node, List<String> out) {
    if (node is dom.Text) {
      final text = _foldWhitespace(node.text);
      if (text.isNotEmpty) out.add(text);
      return;
    }
    if (node is! dom.Element) return;
    switch (node.localName) {
      case 'h1' || 'h2' || 'h3':
        final level = node.localName!.substring(1);
        out.add('${'#' * int.parse(level)} ${_inline(node)}'.trim());
      case 'p':
        out.add(_inline(node).trim());
      case 'pre':
        out.add(_fence(node));
      case 'ul' || 'ol':
        final lines = <String>[];
        _listItems(node, ordered: node.localName == 'ol', depth: 0, out: lines);
        final list = lines.where((l) => l.isNotEmpty).join('\n');
        if (list.isNotEmpty) out.add(list);
      case 'blockquote':
        final inner = <String>[];
        for (final child in node.nodes) {
          _collectBlocks(child, inner);
        }
        out.add(
          inner
              .where((b) => b.isNotEmpty)
              .join('\n\n')
              .split('\n')
              .map((line) => '> $line'.trimRight())
              .join('\n'),
        );
      case 'table':
        final table = _table(node);
        if (table.isNotEmpty) out.add(table);
      case 'hr':
        out.add('---');
      case 'br' || 'script' || 'style':
        break;
      default:
        // 行内元素（img/span/a…）直接出现在块级上下文：作为独立段落聚合。
        if (_blockTags.contains(node.localName)) {
          _collectMixed(node, out);
        } else {
          final text = _inline(node).trim();
          if (text.isNotEmpty) out.add(text);
        }
    }
  }

  static void _collectMixed(dom.Element node, List<String> out) {
    final buffer = StringBuffer();
    void flush() {
      final text = buffer.toString().trim();
      if (text.isNotEmpty) out.add(text);
      buffer.clear();
    }

    for (final child in node.nodes) {
      if (child is dom.Element && _blockTags.contains(child.localName)) {
        flush();
        _collectBlocks(child, out);
      } else if (child is dom.Element && child.localName == 'br') {
        buffer.write('\n');
      } else {
        buffer.write(_inline(child));
      }
    }
    flush();
  }

  static void _listItems(
    dom.Element list, {
    required bool ordered,
    required int depth,
    required List<String> out,
  }) {
    var index = 1;
    for (final li in list.nodes.whereType<dom.Element>()) {
      if (li.localName != 'li') continue;
      final checkbox = _checkbox(li);
      final marker = ordered ? '${index++}.' : '-';
      final bullet = checkbox == null ? '$marker ' : '$marker [$checkbox] ';
      final content = StringBuffer();
      final nestedLists = <dom.Element>[];
      for (final child in li.nodes) {
        if (child is dom.Element &&
            (child.localName == 'ul' || child.localName == 'ol')) {
          nestedLists.add(child);
        } else {
          content.write(_inline(child));
        }
      }
      out.add('${'  ' * depth}$bullet${content.toString().trim()}'.trimRight());
      for (final sub in nestedLists) {
        _listItems(
          sub,
          ordered: sub.localName == 'ol',
          depth: depth + 1,
          out: out,
        );
      }
    }
  }

  /// li 的任务列表状态：checked → 'x'，未勾选 → ' '，无 checkbox → null。
  static String? _checkbox(dom.Element li) {
    for (final el in li.nodes.whereType<dom.Element>()) {
      if (el.localName == 'input' &&
          (el.attributes['type'] ?? '').toLowerCase() == 'checkbox') {
        return el.attributes.containsKey('checked') ? 'x' : ' ';
      }
    }
    return null;
  }

  static String _fence(dom.Element pre) {
    var code = pre.text;
    var lang = '';
    final codeEl = pre.nodes
        .whereType<dom.Element>()
        .where((e) => e.localName == 'code')
        .firstOrNull;
    if (codeEl != null) {
      code = codeEl.text;
      final match = RegExp(
        r'(?:language|lang)-([\w+-]+)',
      ).firstMatch(codeEl.attributes['class'] ?? '');
      if (match != null) lang = match.group(1)!;
    }
    code = code.trim();
    final fence = code.contains('```') ? '````' : '```';
    return '$fence$lang\n$code\n$fence';
  }

  static String _table(dom.Element table) {
    final rows = <List<String>>[];
    void addRow(dom.Element tr) {
      final cells = tr.nodes
          .whereType<dom.Element>()
          .where((e) => e.localName == 'td' || e.localName == 'th')
          .map(
            (cell) => _inline(cell)
                .replaceAll('\n', ' ')
                .replaceAll('|', '\\|')
                .trim(),
          )
          .toList();
      if (cells.isNotEmpty) rows.add(cells);
    }

    for (final el in table.nodes.whereType<dom.Element>()) {
      switch (el.localName) {
        case 'tr':
          addRow(el);
        case 'thead' || 'tbody' || 'tfoot':
          for (final tr in el.nodes.whereType<dom.Element>()) {
            if (tr.localName == 'tr') addRow(tr);
          }
      }
    }
    if (rows.isEmpty) return '';
    final width = rows.map((r) => r.length).reduce((a, b) => a > b ? a : b);
    String pad(List<String> cells) {
      final padded = List<String>.of(cells);
      while (padded.length < width) {
        padded.add('');
      }
      return '| ${padded.join(' | ')} |';
    }

    final buffer = StringBuffer(pad(rows.first))
      ..write('\n| ${List.filled(width, '---').join(' | ')} |');
    for (final row in rows.skip(1)) {
      buffer.write('\n${pad(row)}');
    }
    return buffer.toString();
  }

  static String _inline(dom.Node node) {
    if (node is dom.Text) return _foldWhitespace(node.text);
    if (node is! dom.Element) return '';
    switch (node.localName) {
      case 'strong' || 'b':
        return _wrapped(_children(node), '**');
      case 'em' || 'i':
        return _wrapped(_children(node), '*');
      case 'del' || 's' || 'strike':
        return _wrapped(_children(node), '~~');
      case 'code':
        final code = _rawText(node).replaceAll('\n', ' ').trim();
        return code.isEmpty ? '' : '`$code`';
      case 'a':
        final inner = _children(node).trim();
        if (inner.isEmpty) return '';
        final href = (node.attributes['href'] ?? '').trim();
        return href.isEmpty ? inner : '[$inner]($href)';
      case 'img':
        final src = (node.attributes['src'] ?? '').trim();
        if (src.isEmpty) return '';
        return '![${(node.attributes['alt'] ?? '').trim()}]($src)';
      case 'br':
        return '\n';
      case 'script' || 'style':
        return '';
      default:
        // 未知行内标签（span/u/sub/sup…）：丢样式，保留子节点内容。
        return _children(node);
    }
  }

  static String _wrapped(String inner, String marker) {
    final trimmed = inner.trim();
    return trimmed.isEmpty ? '' : '$marker$trimmed$marker';
  }

  static String _children(dom.Element node) =>
      node.nodes.map(_inline).join();

  /// pre/code 内的原始文本（保留换行，br 转 \n）。
  static String _rawText(dom.Element node) {
    final buffer = StringBuffer();
    void walk(dom.Node n) {
      if (n is dom.Text) {
        buffer.write(n.text);
        return;
      }
      if (n is dom.Element) {
        if (n.localName == 'br') {
          buffer.write('\n');
          return;
        }
        for (final child in n.nodes) {
          walk(child);
        }
      }
    }

    for (final child in node.nodes) {
      walk(child);
    }
    return buffer.toString();
  }

  /// HTML 行内空白语义折叠：连续空白（含 nbsp）折叠为单个空格。
  static String _foldWhitespace(String text) =>
      text.replaceAll('\u00a0', ' ').replaceAll(RegExp(r'\s+'), ' ');
}
