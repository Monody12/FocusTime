import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:image/image.dart' as img;
import 'package:super_clipboard/super_clipboard.dart';

import 'package:focus_my_time/features/memos/services/memo_html_to_markdown.dart';

/// 一次粘贴读出的内容：图片字节（可选）+ 待插入 Markdown（可选）。
///
/// 两者同时存在表示「图 + 文」，调用方先插图再追加文本。
class MemoClipboardContent {
  const MemoClipboardContent({
    this.imageBytes,
    this.imageFilename = '',
    this.markdown,
  });

  /// 图片字节（已统一为 saveImportedImage 支持的格式）。
  final Uint8List? imageBytes;

  /// 图片文件名：clipboard.png / clipboard.jpg / clipboard.gif / clipboard.webp。
  final String imageFilename;

  /// HTML 转换后的 Markdown 或纯文本；null 表示没有可插入文本。
  final String? markdown;
}

/// 备忘录剪贴板服务：粘贴去重锁 + 选区替换插入 + 多格式内容读取。
///
/// 正文粘贴的唯一管道是 `_pasteIntoBody`，但同一份剪贴板内容可能触发两次
/// 插入（桌面端 `PasteTextIntent` 与右键菜单、Web 端 paste 事件与快捷键意图
/// 双投）。[shouldAcceptText] / [shouldAcceptImage] 用「指纹 + 时间窗」把
/// 300ms 内的重复粘贴丢弃，保证内容只落地一次。
class MemoClipboardService {
  MemoClipboardService({
    this.deduplicationWindow = const Duration(milliseconds: 300),
  });

  /// 同指纹内去重的时间窗。
  final Duration deduplicationWindow;

  String? _lastFingerprint;
  DateTime _lastAcceptedAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// 文本粘贴是否放行；300ms 内相同文本返回 false。
  bool shouldAcceptText(String text) =>
      _accept('t:${text.length}:${text.hashCode}');

  /// 图片粘贴是否放行；300ms 内相同字节返回 false。
  bool shouldAcceptImage(Uint8List bytes) =>
      _accept('i:${bytes.length}:${Object.hashAll(bytes)}');

  bool _accept(String fingerprint) {
    final now = DateTime.now();
    if (fingerprint == _lastFingerprint &&
        now.difference(_lastAcceptedAt) < deduplicationWindow) {
      return false;
    }
    _lastFingerprint = fingerprint;
    _lastAcceptedAt = now;
    return true;
  }

  /// 从剪贴板 reader 按优先级读出内容：
  ///
  /// 1. 图片：png → jpeg → gif → webp → bmp（bmp 解码为 PNG 保存）。
  /// 2. 有图时同时读文本（HTML 转换优先，其次纯文本），供图下追加。
  /// 3. 无图时 HTML → Markdown，转换结果非空才采用。
  /// 4. 无 HTML 时纯文本原样采用（Typora 复制的 Markdown 走这条）。
  /// 5. 都空：返回空 [MemoClipboardContent]，调用方提示「剪贴板为空」。
  static Future<MemoClipboardContent> readFromReader(
    ClipboardReader reader,
  ) async {
    // 1. 多格式图片
    const imageCandidates = [
      (Formats.png, 'clipboard.png'),
      (Formats.jpeg, 'clipboard.jpg'),
      (Formats.gif, 'clipboard.gif'),
      (Formats.webp, 'clipboard.webp'),
    ];
    for (final (format, filename) in imageCandidates) {
      final bytes = await _readFileBytes(reader, format);
      if (bytes != null) {
        return MemoClipboardContent(
          imageBytes: bytes,
          imageFilename: filename,
          markdown: await _readTextMarkdown(reader),
        );
      }
    }
    final bmp = await _readFileBytes(reader, Formats.bmp);
    if (bmp != null) {
      final png = _bmpToPng(bmp);
      if (png != null) {
        return MemoClipboardContent(
          imageBytes: png,
          imageFilename: 'clipboard.png',
          markdown: await _readTextMarkdown(reader),
        );
      }
    }
    // 2/3/4. HTML 优先、纯文本兜底
    return MemoClipboardContent(markdown: await _readTextMarkdown(reader));
  }

  /// HTML → Markdown 优先，其次纯文本。
  static Future<String?> _readTextMarkdown(ClipboardReader reader) async {
    if (reader.canProvide(Formats.htmlText)) {
      final html = await reader.readValue(Formats.htmlText);
      if (html != null && html.isNotEmpty) {
        final markdown = MemoHtmlToMarkdown.convert(html);
        if (markdown.isNotEmpty) return markdown;
      }
    }
    if (reader.canProvide(Formats.plainText)) {
      final text = await reader.readValue(Formats.plainText);
      if (text != null && text.isNotEmpty) return text;
    }
    return null;
  }

  static Future<Uint8List?> _readFileBytes(
    ClipboardReader reader,
    FileFormat format,
  ) async {
    if (!reader.canProvide(format)) return null;
    final completer = Completer<Uint8List?>();
    final progress = reader.getFile(
      format,
      (file) async {
        try {
          if (!completer.isCompleted) completer.complete(await file.readAll());
        } catch (error, stackTrace) {
          if (!completer.isCompleted) {
            completer.completeError(error, stackTrace);
          }
        }
      },
      onError: (error) {
        if (!completer.isCompleted) completer.completeError(error);
      },
    );
    return progress == null ? null : completer.future;
  }

  /// saveImportedImage 不认 bmp：解码成 PNG 再以 clipboard.png 保存。
  static Uint8List? _bmpToPng(Uint8List bytes) {
    try {
      final decoded = img.decodeBmp(bytes);
      if (decoded == null) return null;
      return Uint8List.fromList(img.encodePng(decoded));
    } catch (_) {
      return null;
    }
  }

  /// 在 [controller] 当前选区处插入 [value]：先删除选中的文本再插入
  /// （`base`/`extent` 排序后替换），选区收拢到插入内容末尾。
  ///
  /// 光标折叠时退化为普通插入；选区无效时插入到末尾。[block] 为 true 时
  /// 用空行包裹（图片 Markdown 独立成段）。
  static void insertTextAtSelection(
    TextEditingController controller,
    String value, {
    bool block = false,
  }) {
    final selection = controller.value.selection;
    final text = controller.text;
    var start = selection.baseOffset;
    var end = selection.extentOffset;
    if (!selection.isValid || start < 0 || end < 0) {
      start = end = text.length;
    } else {
      if (start > end) {
        final tmp = start;
        start = end;
        end = tmp;
      }
      if (start > text.length) start = text.length;
      if (end > text.length) end = text.length;
    }
    final leading =
        block && start > 0 && !text.substring(0, start).endsWith('\n')
            ? '\n\n'
            : '';
    final trailing = block ? '\n\n' : '';
    final inserted = '$leading$value$trailing';
    controller.value = TextEditingValue(
      text: '${text.substring(0, start)}$inserted${text.substring(end)}',
      selection: TextSelection.collapsed(offset: start + inserted.length),
    );
  }
}
