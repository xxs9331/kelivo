import 'package:markstream/markstream_core.dart' show MarkdownStructure;

enum TtsStreamBoundary { paragraph, sentence, clause }

/// Cumulative model updates become stable paragraph prefixes. Blank lines in
/// fenced code, details or display math do not split their surrounding block.
class TtsStreamBuffer {
  static final _punctuation = RegExp(
    r'([。！？!?]|(?<![0-9])\.(?=\s|$))|[；;，,：:]',
  );
  String _source = '';
  int _consumed = 0;
  bool get hasConsumedText => _consumed > 0;

  List<String> update(
    String content, {
    bool complete = false,
    TtsStreamBoundary boundary = TtsStreamBoundary.paragraph,
  }) {
    if (!content.startsWith(_source.substring(0, _consumed))) {
      throw StateError('Already spoken text was rewritten');
    }
    _source = content;
    final ends = <int>[];
    final structure = MarkdownStructure(content);
    var start = 0;
    while (start < content.length) {
      final newline = content.indexOf('\n', start);
      final end = newline < 0 ? content.length : newline;
      final line = content.substring(start, end);
      if (newline >= 0 &&
          line.trim().isEmpty &&
          !structure.protects(start) &&
          end + 1 > _consumed) {
        ends.add(end + 1);
      }
      start = end + 1;
    }
    // Calls can play completed sentences while the rest is still being written.
    // Continuous synthesis can also consume clauses on the same audio track.
    if (!complete &&
        boundary != TtsStreamBoundary.paragraph &&
        !content.contains(RegExp(r'[`\[\]<>$]|://'))) {
      var previous = _consumed;
      for (final mark in _punctuation.allMatches(content, _consumed)) {
        if (mark[1] == null &&
            (boundary != TtsStreamBoundary.clause || mark.end - previous < 8)) {
          continue;
        }
        if (boundary == TtsStreamBoundary.clause) ends.add(mark.end);
        previous = mark.end;
      }
      // Block-based engines synthesize one request for sentences arriving together.
      if (boundary == TtsStreamBoundary.sentence && previous > _consumed) {
        ends.add(previous);
      }
      ends.sort();
    }
    if (complete &&
        content.length > _consumed &&
        (ends.isEmpty || ends.last != content.length)) {
      ends.add(content.length);
    }
    final uniqueEnds = ends.toSet().toList();
    if (uniqueEnds.isNotEmpty) _consumed = uniqueEnds.last;
    return uniqueEnds.map((end) => content.substring(0, end)).toList();
  }
}
