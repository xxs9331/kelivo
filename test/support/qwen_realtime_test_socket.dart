import 'dart:async';
import 'dart:convert';
import 'dart:io';

class QwenRealtimeTestSocket extends Stream<dynamic> implements WebSocket {
  final incoming = StreamController<dynamic>();
  final sent = <Map<String, dynamic>>[];
  bool autoFinish = true;
  String responseFormat = 'pcm';
  bool closed = false;
  Completer<void>? closeGate;

  void emit(Map<String, dynamic> event) => incoming.add(jsonEncode(event));

  @override
  void add(dynamic data) {
    final event = jsonDecode(data as String) as Map<String, dynamic>;
    sent.add(event);
    if (event['type'] == 'session.update') {
      emit({
        'type': 'session.updated',
        'session': {'response_format': responseFormat, 'sample_rate': 24000},
      });
    } else if (event['type'] == 'session.finish' && autoFinish) {
      emit({'type': 'session.finished'});
    }
  }

  @override
  Future<void> close([int? code, String? reason]) async {
    if (closed) return;
    closed = true;
    await closeGate?.future;
    await incoming.close();
  }

  @override
  StreamSubscription<dynamic> listen(
    void Function(dynamic)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => incoming.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
