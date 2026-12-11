import 'dart:io';

import 'package:flutter/services.dart';

/// PCM is appended to one AudioTrack; no files/decoders are restarted mid-reply.
class RealtimePcmPlayer {
  static const _channel = MethodChannel('app.tts_pcm');
  VoidCallback? onInterrupted;
  VoidCallback? onCallInterrupted;
  bool get supported => Platform.isAndroid;

  Future<void> start(
    int session, {
    required int sampleRate,
    required double speed,
  }) async {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'interrupted') onInterrupted?.call();
      if (call.method == 'callInterrupted') onCallInterrupted?.call();
    });
    await _channel.invokeMethod('start', {
      'session': session,
      'sampleRate': sampleRate,
      'speed': speed,
    });
  }

  Future<void> write(int session, Uint8List bytes) =>
      _channel.invokeMethod('write', {'session': session, 'bytes': bytes});
  Future<void> finish(int session) =>
      _channel.invokeMethod('finish', {'session': session});
  Future<void> stop() => _channel.invokeMethod('stop');
  Future<void> setVoiceConversation(bool enabled) async {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'interrupted') onInterrupted?.call();
      if (call.method == 'callInterrupted') onCallInterrupted?.call();
    });
    await _channel.invokeMethod('voiceConversation', {'enabled': enabled});
  }

  Future<void> pause() => _channel.invokeMethod('pause');
  Future<void> startVoiceConversationBackground() =>
      _channel.invokeMethod('voiceConversationBackground');
  Future<void> resume() => _channel.invokeMethod('resume');
  Future<void> setSpeed(double speed) =>
      _channel.invokeMethod('speed', {'speed': speed});
  Future<Duration> position() async =>
      Duration(milliseconds: await _channel.invokeMethod<int>('position') ?? 0);
}
