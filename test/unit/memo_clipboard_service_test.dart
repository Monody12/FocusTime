import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:focus_my_time/features/memos/services/memo_clipboard_service.dart';

void main() {
  group('MemoClipboardService 去重锁', () {
    test('300ms 内两次相同文本只放行一次', () {
      final service = MemoClipboardService();
      expect(service.shouldAcceptText('AAA'), isTrue);
      expect(service.shouldAcceptText('AAA'), isFalse);
    });

    test('300ms 内两次相同图片字节只放行一次', () {
      final service = MemoClipboardService();
      final bytes = Uint8List.fromList(List<int>.generate(256, (i) => i));
      expect(service.shouldAcceptImage(bytes), isTrue);
      expect(
        service.shouldAcceptImage(Uint8List.fromList(bytes)),
        isFalse,
      );
    });

    test('不同内容不受去重影响', () {
      final service = MemoClipboardService();
      expect(service.shouldAcceptText('第一条'), isTrue);
      expect(service.shouldAcceptText('第二条'), isTrue);
      expect(service.shouldAcceptImage(Uint8List.fromList([1, 2, 3])), isTrue);
    });

    test('时间窗过期后相同指纹再次放行', () async {
      final service = MemoClipboardService(
        deduplicationWindow: const Duration(milliseconds: 20),
      );
      expect(service.shouldAcceptText('AAA'), isTrue);
      expect(service.shouldAcceptText('AAA'), isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 25));
      expect(service.shouldAcceptText('AAA'), isTrue);
    });
  });

  group('MemoClipboardService.insertTextAtSelection 选区替换', () {
    test('选中 abc 中的 b，插入 X 得到 aXc', () {
      final controller = TextEditingController(text: 'abc');
      addTearDown(controller.dispose);
      controller.selection = const TextSelection(
        baseOffset: 1,
        extentOffset: 2,
      );
      MemoClipboardService.insertTextAtSelection(controller, 'X');
      expect(controller.text, 'aXc');
      expect(controller.selection.isCollapsed, isTrue);
      expect(controller.selection.baseOffset, 2);
    });

    test('反向选区（base > extent）同样替换', () {
      final controller = TextEditingController(text: 'abc');
      addTearDown(controller.dispose);
      controller.selection = const TextSelection(
        baseOffset: 2,
        extentOffset: 1,
      );
      MemoClipboardService.insertTextAtSelection(controller, 'X');
      expect(controller.text, 'aXc');
    });

    test('光标折叠时在光标处插入，不删除任何字符', () {
      final controller = TextEditingController(text: 'abc');
      addTearDown(controller.dispose);
      controller.selection = const TextSelection.collapsed(offset: 1);
      MemoClipboardService.insertTextAtSelection(controller, 'X');
      expect(controller.text, 'aXbc');
    });

    test('选区无效时插入到末尾', () {
      final controller = TextEditingController(text: 'abc');
      addTearDown(controller.dispose);
      controller.value = const TextEditingValue(text: 'abc');
      MemoClipboardService.insertTextAtSelection(controller, 'X');
      expect(controller.text, 'abcX');
    });

    test('block 模式用空行包裹且整段替换选区', () {
      final controller = TextEditingController(text: 'ab');
      addTearDown(controller.dispose);
      controller.selection = const TextSelection(
        baseOffset: 0,
        extentOffset: 2,
      );
      MemoClipboardService.insertTextAtSelection(
        controller,
        '![i](memo-attachment://1)',
        block: true,
      );
      expect(controller.text, '![i](memo-attachment://1)\n\n');
      expect(controller.selection.baseOffset, '![i](memo-attachment://1)\n\n'.length);
    });

    test('block 模式在已有内容后补前置空行', () {
      final controller = TextEditingController(text: '段落一');
      addTearDown(controller.dispose);
      controller.selection = const TextSelection.collapsed(
        offset: 3,
      );
      MemoClipboardService.insertTextAtSelection(
        controller,
        '![i](memo-attachment://1)',
        block: true,
      );
      expect(controller.text, '段落一\n\n![i](memo-attachment://1)\n\n');
    });
  });
}
