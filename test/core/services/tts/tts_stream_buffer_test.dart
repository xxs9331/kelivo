import 'package:Kelivo/core/services/tts/tts_stream_buffer.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'continuous speech emits stable clauses before the paragraph is finished',
    () {
      final buffer = TtsStreamBuffer();
      const first = '两个地方一起看，';
      expect(
        buffer.update('两个地方一起', boundary: TtsStreamBoundary.clause),
        isEmpty,
      );
      expect(buffer.update('$first主要看', boundary: TtsStreamBoundary.clause), [
        first,
      ]);
      const whole = '$first主要看明早温度和会不会下雨。';
      expect(buffer.update(whole, boundary: TtsStreamBoundary.clause), [whole]);
      expect(
        buffer.update(
          whole,
          boundary: TtsStreamBoundary.clause,
          complete: true,
        ),
        isEmpty,
      );
    },
  );

  test('short voice sentences are ready before completion on both engines', () {
    for (final boundary in [
      TtsStreamBoundary.sentence,
      TtsStreamBoundary.clause,
    ]) {
      final buffer = TtsStreamBuffer();
      expect(buffer.update('好的。价格是3.', boundary: boundary), ['好的。']);
      expect(buffer.update('好的。价格是3.5元。', boundary: boundary), ['好的。价格是3.5元。']);
      expect(
        buffer.update('好的。价格是3.5元。', boundary: boundary, complete: true),
        isEmpty,
      );
    }
  });
  test(
    'continuous speech still buffers Markdown and protects already sent words',
    () {
      final buffer = TtsStreamBuffer();
      const markdown = '[看看明早的天气。](https://example.com)';
      expect(
        buffer.update(markdown, boundary: TtsStreamBoundary.clause),
        isEmpty,
      );
      expect(
        buffer.update(
          markdown,
          boundary: TtsStreamBoundary.clause,
          complete: true,
        ),
        [markdown],
      );
      expect(
        () => buffer.update('换掉已经播的文字。', boundary: TtsStreamBoundary.clause),
        throwsStateError,
      );
    },
  );
  test('cumulative updates emit paragraphs once and flush the final tail', () {
    final buffer = TtsStreamBuffer();
    expect(buffer.update('第一'), isEmpty);
    expect(buffer.update('第一句。第二句！第三句；'), isEmpty);
    const first = '第一句。第二句！第三句；\n\n';
    expect(buffer.update('$first第二段'), [first]);
    expect(buffer.update('$first第二段'), isEmpty);
    const source = '$first第二段。\n\n末尾';
    expect(buffer.update(source), ['$first第二段。\n\n']);
    expect(buffer.update(source, complete: true), [source]);
    expect(buffer.update(source, complete: true), isEmpty);
  });

  test(
    'soft line breaks, punctuation, code and URLs stay in one paragraph',
    () {
      final buffer = TtsStreamBuffer();
      const source =
          'Value 1.25. Next `ignore!` [link](https://a.b/x?y=1) works.\nDone!';
      expect(buffer.update(source), isEmpty);
      expect(buffer.update('$source\n\nNext'), ['$source\n\n']);
    },
  );

  test('an unfinished Markdown link stays buffered', () {
    final buffer = TtsStreamBuffer();
    expect(buffer.update('[这是一句。'), isEmpty);
    expect(buffer.update('[这是一句。](https://x.test'), isEmpty);
    expect(buffer.update('[这是一句。](https://x.test)继续。'), isEmpty);
    expect(buffer.update('[这是一句。](https://x.test)继续。\n\n'), [
      '[这是一句。](https://x.test)继续。\n\n',
    ]);
  });

  test('blank lines inside protected Markdown do not finish a paragraph', () {
    for (final block in [
      '```dart\nprint("code");\n\nmore();\n```',
      '<details>\n<summary>More</summary>\n\ntext\n</details>',
      r'$$'
          '\nx=1\n\ny=2\n'
          r'$$',
    ]) {
      final buffer = TtsStreamBuffer();
      expect(buffer.update(block), isEmpty);
      expect(buffer.update('$block\n\nTail'), ['$block\n\n']);
    }
  });

  test('CRLF and whitespace-only blank lines finish paragraphs', () {
    final buffer = TtsStreamBuffer();
    expect(buffer.update('第一段。\r\n \t\r'), isEmpty);
    expect(buffer.update('第一段。\r\n \t\r\n尾段'), ['第一段。\r\n \t\r\n']);
  });

  test('rewriting a spoken prefix cannot repeat old audio', () {
    final buffer = TtsStreamBuffer();
    buffer.update('已经播过。\n\n');
    expect(() => buffer.update('修改后的内容。'), throwsStateError);
  });
}
