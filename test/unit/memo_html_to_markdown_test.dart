import 'package:flutter_test/flutter_test.dart';
import 'package:focus_my_time/features/memos/services/memo_html_to_markdown.dart';

void main() {
  group('MemoHtmlToMarkdown.convert', () {
    test('空输入返回空', () {
      expect(MemoHtmlToMarkdown.convert(''), '');
      expect(MemoHtmlToMarkdown.convert('   '), '');
    });

    test('段落 + 粗体 + 斜体 + 删除线', () {
      final md = MemoHtmlToMarkdown.convert(
        '<p>Hello <b>world</b> and <i>space</i> and <s>gone</s></p>',
      );
      expect(md, 'Hello **world** and *space* and ~~gone~~');
    });

    test('标题层级', () {
      final md = MemoHtmlToMarkdown.convert(
        '<h1>一</h1><h2>二</h2><h3>三</h3><h4>忽略四级</h4>',
      );
      expect(md, '# 一\n\n## 二\n\n### 三\n\n忽略四级');
    });

    test('链接与图片', () {
      final md = MemoHtmlToMarkdown.convert(
        '<p><a href="https://example.com/a?b=1">示例</a></p>'
        '<img src="https://example.com/x.png" alt="图">',
      );
      expect(md, contains('[示例](https://example.com/a?b=1)'));
      expect(md, contains('![图](https://example.com/x.png)'));
    });

    test('memo-attachment 链接原样保留', () {
      final md = MemoHtmlToMarkdown.convert(
        '<img src="memo-attachment://42" alt="附件">',
      );
      expect(md, '![附件](memo-attachment://42)');
    });

    test('无序列表与有序列表', () {
      final md = MemoHtmlToMarkdown.convert(
        '<ul><li>甲</li><li>乙</li></ul><ol><li>一</li><li>二</li></ol>',
      );
      expect(md, '- 甲\n- 乙\n\n1. 一\n2. 二');
    });

    test('任务列表：勾选与未勾选', () {
      final md = MemoHtmlToMarkdown.convert(
        '<ul>'
        '<li><input type="checkbox" checked>已完成</li>'
        '<li><input type="checkbox">未完成</li>'
        '</ul>',
      );
      expect(md, '- [x] 已完成\n- [ ] 未完成');
    });

    test('GFM 表格 2×2', () {
      final md = MemoHtmlToMarkdown.convert(
        '<table><thead><tr><th>名称</th><th>值</th></tr></thead>'
        '<tbody><tr><td>a</td><td>1</td></tr>'
        '<tr><td>b</td><td>2</td></tr></tbody></table>',
      );
      expect(
        md,
        '| 名称 | 值 |\n| --- | --- |\n| a | 1 |\n| b | 2 |',
      );
    });

    test('script/style/事件属性/内联样式被丢弃', () {
      final md = MemoHtmlToMarkdown.convert(
        '<script>alert(1)</script>'
        '<style>p{color:red}</style>'
        '<p style="color:blue" onclick="evil()">安全文本</p>',
      );
      expect(md, '安全文本');
      expect(md, isNot(contains('alert')));
      expect(md, isNot(contains('color')));
    });

    test('未知标签只保留子节点文本', () {
      final md = MemoHtmlToMarkdown.convert(
        '<div><section><span>嵌套</span>文本</section></div>',
      );
      expect(md, '嵌套文本');
    });

    test('pre 代码块保留换行并识别语言', () {
      final md = MemoHtmlToMarkdown.convert(
        '<pre><code class="language-java">int a = 1;\nint b = 2;</code></pre>',
      );
      expect(md, '```java\nint a = 1;\nint b = 2;\n```');
    });

    test('blockquote 渲染引用前缀', () {
      final md = MemoHtmlToMarkdown.convert(
        '<blockquote><p>第一行</p><p>第二行</p></blockquote>',
      );
      expect(md, '> 第一行\n>\n> 第二行');
    });

    test('HTML-only 片段（几乎无纯文本）转出非空 Markdown', () {
      final md = MemoHtmlToMarkdown.convert(
        '<div><img src="memo-attachment://1"><ul><li><b>仅标记</b></li></ul></div>',
      );
      expect(md, isNotEmpty);
      expect(md, contains('![', ));
      expect(md, contains('- **仅标记**'));
    });

    test('hr 与 br', () {
      // p 内遇到 hr 会按 HTML 规则关闭 p，「下」「行」成为 body 直接子节点。
      final md = MemoHtmlToMarkdown.convert('<p>上</p><hr><p>一<br>二</p>');
      expect(md, contains('---'));
      expect(md, contains('上'));
      expect(md, contains('一\n二'));
    });
  });
}
