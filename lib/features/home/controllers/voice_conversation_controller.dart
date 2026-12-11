import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../../core/models/chat_input_data.dart';
import '../../../core/providers/asr_provider.dart';
import '../../../core/providers/tts_provider.dart';
import '../../../core/services/asr/asr_service_options.dart';
import '../../../core/services/screen_wakelock.dart';
import 'voice_barge_in_gate.dart';
import '../services/voice_call_runtime.dart';

enum VoiceConversationPhase {
  idle,
  connecting,
  ready,
  listening,
  sending,
  replying,
  interrupting,
  error,
}

/// Calls promote the same microphone recording on barge-in.
class VoiceConversationController extends ChangeNotifier {
  VoiceConversationController({
    required this.asr,
    required this.tts,
    required this.selectedRecognizer,
    required this.submit,
    required this.generating,
    required this.interruptGeneration,
    this.handsFree = false,
    this.autoSubmitPause,
    this.runtime,
    this.conversationId,
    this.backendFailure = '',
    this.deliveryFailure = '',
  }) {
    runtime?.failureText = backendFailure;
    asr.addListener(_onAsr);
    tts.addListener(_onTts);
    runtime?.addListener(_onRuntime);
  }

  final AsrProvider asr;
  final String deliveryFailure;
  final TtsProvider tts;
  final AsrServiceOptions? Function() selectedRecognizer;
  final Future<ChatInputSubmissionResult> Function(String) submit;
  final bool Function() generating;
  final VoidCallback interruptGeneration;
  final Duration Function()? autoSubmitPause;
  static const _continuationGrace = Duration(milliseconds: 400);
  static final _continuationMark = RegExp(r'(?:[,，、:：…]|\.\.\.)\s*$');
  Duration get _pause =>
      autoSubmitPause?.call() ?? const Duration(milliseconds: 800);
  final VoiceCallRuntime? runtime;
  final String? Function()? conversationId;
  final String backendFailure;
  bool get backendPending => (runtime?.pendingCount ?? 0) > 0;
  bool _deliveringBackend = false;
  int _turn = 0;
  VoiceConversationPhase _phase = VoiceConversationPhase.idle;
  VoiceConversationPhase get phase => _phase;
  bool get active =>
      _phase != VoiceConversationPhase.idle &&
      _phase != VoiceConversationPhase.error;
  bool handsFree;
  bool get automaticInterrupt => handsFree && tts.supportsVoiceBargeIn;
  bool get holdingToTalk => _holdingToTalk;
  String? error;
  String get transcript => asr.transcript;
  Timer? _sampling;
  Timer? _resume;
  final Stopwatch _callClock = Stopwatch()..start();
  final VoiceBargeInGate _bargeGate = VoiceBargeInGate();
  bool _holdingToTalk = false;
  bool _changingMode = false;
  Future<void>? _pressStart;
  final Stopwatch _clock = Stopwatch();
  Duration? _lastVoice;
  Duration _speechTime = Duration.zero;
  String _lastTranscript = '';
  String _echoTranscript = '';
  String _bargeTranscript = '';
  Duration? _bargeTranscriptStarted;
  Duration? _bargeTranscriptUpdated;
  int _epoch = 0;
  int? _startingEpoch;
  bool _disposed = false;

  Future<void> start() async {
    if (active || _disposed) return;
    if (!tts.isAvailable || asr.isActive) {
      throw StateError('Voice services are not ready');
    }
    error = null;
    final id = conversationId?.call();
    if (id != null) runtime?.begin(id);
    final epoch = ++_epoch;
    _phase = VoiceConversationPhase.connecting;
    ScreenWakelock.setVoiceConversation(true);
    tts.voiceConversationActive = true;
    notifyListeners();
    try {
      await tts.stop();
      if (_disposed || epoch != _epoch) return;
      await tts.setVoiceConversation(true);
      if (handsFree) {
        await _listen(epoch);
      } else {
        if (!await asr.requestVoicePermission(selectedRecognizer())) {
          throw StateError(
            'Microphone permission is required for voice conversation',
          );
        }
        if (_disposed || epoch != _epoch) return;
        _phase = VoiceConversationPhase.ready;
        notifyListeners();
      }
      if (!_disposed && epoch == _epoch && active) {
        // Microphone permission is granted before promoting the Android service.
        await tts.startVoiceConversationBackground();
      }
    } catch (exception) {
      if (!_disposed && epoch == _epoch) await _fail(exception);
    }
  }

  void _resetActivity() {
    runtime?.refresh();
    _lastVoice = null;
    _speechTime = Duration.zero;
    _lastTranscript = '';
    _echoTranscript = '';
    _bargeTranscript = '';
    _bargeTranscriptStarted = null;
    _bargeTranscriptUpdated = null;
    _bargeGate.reset();
    _clock
      ..reset()
      ..start();
  }

  Future<void> _listen(int epoch, {bool standby = false}) async {
    if (_disposed ||
        epoch != _epoch ||
        _startingEpoch == epoch ||
        asr.isActive) {
      return;
    }
    final options = selectedRecognizer();
    if (!asr.canUse(options)) {
      await _fail(StateError('Select a configured speech recognition service'));
      return;
    }
    _startingEpoch = epoch;
    if (!standby) _phase = VoiceConversationPhase.connecting;
    notifyListeners();
    try {
      _resetActivity();
      await asr.start(
        options,
        voiceConversation: tts.supportsVoiceBargeIn,
        standby:
            standby ||
            (tts.supportsVoiceBargeIn && options is! SystemAsrOptions),
        silenceTimeout: handsFree
            ? _pause +
                  (options is SystemAsrOptions
                      ? _continuationGrace
                      : Duration.zero)
            : null,
      );
      if (_disposed || epoch != _epoch) return;
      if (!asr.isListening) {
        throw StateError('Speech recognition did not start');
      }
      if (!standby) _phase = VoiceConversationPhase.listening;
      if (!handsFree && asr.isStandby) {
        unawaited(
          asr.activateStandby().catchError((Object error) {
            if (!_disposed && epoch == _epoch) return _fail(error);
          }),
        );
      }
      if (handsFree) _startSampling(epoch);
      notifyListeners();
    } catch (exception) {
      if (!_disposed && epoch == _epoch) await _fail(exception);
    } finally {
      if (_startingEpoch == epoch) _startingEpoch = null;
      if (!_disposed &&
          epoch == _epoch &&
          _phase == VoiceConversationPhase.replying) {
        replyStateChanged();
      }
    }
  }

  void _startSampling(int epoch) {
    _sampling?.cancel();
    _sampling = Timer.periodic(const Duration(milliseconds: 60), (_) {
      if (_disposed || epoch != _epoch) return;
      final listening = _phase == VoiceConversationPhase.listening;
      final standby =
          _phase == VoiceConversationPhase.replying &&
          automaticInterrupt &&
          asr.isListening;
      if (!listening && !standby) return;
      final now = _clock.elapsed;
      if (asr.isVoiceDetected) {
        _speechTime += const Duration(milliseconds: 60);
        _lastVoice = now;
        if (automaticInterrupt && selectedRecognizer() is! SystemAsrOptions) {
          // Silero already confirmed sustained speech before this flag.
          _speechTime = const Duration(milliseconds: 180);
          if (listening && asr.isStandby) {
            unawaited(
              asr.activateStandby().catchError((Object error) {
                if (!_disposed && epoch == _epoch) return _fail(error);
              }),
            );
          }
        }
      }
      if (standby) {
        final system = selectedRecognizer() is SystemAsrOptions;
        if (_bargeGate.sample(
          speech: asr.isVoiceDetected && (!system || !_isEcho(asr.transcript)),
          level: asr.soundLevel,
          now: _callClock.elapsed,
        )) {
          unawaited(_bargeIn(epoch));
        }
        return;
      }
      final last = _lastVoice;
      if (last != null && now - last >= const Duration(milliseconds: 250)) {
        runtime?.preview(asr.transcript, quiet: true);
      }
      _tryBackendDelivery();
      final silence = now - (last ?? Duration.zero);
      final pause = _pause;
      if (silence >= pause &&
          (silence >= pause + _continuationGrace ||
              !_continuationMark.hasMatch(asr.transcript)) &&
          (_speechTime >= const Duration(milliseconds: 180) ||
              silence >= const Duration(minutes: 1))) {
        unawaited(_send(epoch));
      }
    });
  }

  static String _speechText(String text) => text.toLowerCase().replaceAll(
    RegExp(r'[^\p{L}\p{N}]', unicode: true),
    '',
  );

  bool _isEcho(String text) {
    final recognized = _speechText(text);
    final spoken = _speechText(tts.spokenText);
    return recognized.isEmpty ||
        (spoken.isNotEmpty && spoken.contains(recognized));
  }

  void _onAsr() {
    if (_disposed || !active) return;
    if (asr.error != null) {
      unawaited(_fail(StateError(asr.error!)));
      return;
    }
    if (_phase == VoiceConversationPhase.replying && automaticInterrupt) {
      // System ASR owns its recorder; also exclude recognized playback text.
      if (selectedRecognizer() is SystemAsrOptions &&
          asr.transcript.isNotEmpty &&
          _isEcho(asr.transcript)) {
        _echoTranscript = asr.transcript.trim();
      }
      if (selectedRecognizer() is SystemAsrOptions) {
        final raw = asr.transcript.trim();
        final fresh =
            _echoTranscript.isNotEmpty && raw.startsWith(_echoTranscript)
            ? raw.substring(_echoTranscript.length).trim()
            : raw;
        final recognized = _speechText(fresh);
        final now = _callClock.elapsed;
        var sustainedPartial = false;
        if (!_isEcho(fresh) && recognized.length >= 4) {
          if (recognized != _bargeTranscript) {
            if (_bargeTranscriptUpdated == null ||
                now - _bargeTranscriptUpdated! >
                    const Duration(milliseconds: 600)) {
              _bargeTranscriptStarted = now;
            }
            _bargeTranscript = recognized;
            _bargeTranscriptUpdated = now;
            sustainedPartial =
                now - _bargeTranscriptStarted! >=
                const Duration(milliseconds: 650);
          }
        } else {
          _bargeTranscript = '';
          _bargeTranscriptStarted = null;
          _bargeTranscriptUpdated = null;
        }
        // Bluetooth meters can miss speech already confirmed by the recognizer.
        // Require ongoing partial updates rather than a stale recognized phrase.
        if (((asr.isTranscriptFinal && recognized.runes.length >= 2) ||
                sustainedPartial) &&
            !_isEcho(fresh) &&
            _bargeGate.acceptTranscript(_callClock.elapsed)) {
          unawaited(_bargeIn(_epoch, recognizedText: fresh));
          return;
        }
      }
      if (!asr.isActive && _startingEpoch == null) {
        final epoch = _epoch;
        _startingEpoch = epoch;
        unawaited(
          Future<void>.delayed(const Duration(milliseconds: 200)).then((_) {
            if (_startingEpoch == epoch) _startingEpoch = null;
            if (!_disposed && epoch == _epoch) replyStateChanged();
          }),
        );
      }
      return;
    }
    if (_phase != VoiceConversationPhase.listening) return;
    if (asr.transcript != _lastTranscript && asr.transcript.trim().isNotEmpty) {
      _lastTranscript = asr.transcript;
      _lastVoice = _clock.elapsed;
      _speechTime = const Duration(milliseconds: 180);
      runtime?.preview(asr.transcript);
    }
    if (!asr.isActive && (handsFree || !_holdingToTalk)) {
      unawaited(_send(_epoch));
    }
    notifyListeners();
  }

  Future<void> _send(int epoch, {String? recognizedText}) async {
    if (_disposed ||
        epoch != _epoch ||
        _phase != VoiceConversationPhase.listening) {
      return;
    }
    _sampling?.cancel();
    _turn++;
    _phase = VoiceConversationPhase.sending;
    notifyListeners();
    try {
      final finished = await asr.finish();
      final text = (recognizedText ?? finished).trim();
      if (_disposed || epoch != _epoch) return;
      if (text.isNotEmpty) {
        runtime?.cancelSpeech();
        await tts.beginVoiceReply();
        if (_disposed || epoch != _epoch) return;
        final result = await submit(text);
        if (_disposed || epoch != _epoch) return;
        if (result == ChatInputSubmissionResult.rejected) {
          await _fail(
            StateError(
              'Voice message was not sent; the transcript is kept in the input',
            ),
          );
          return;
        }
      }
      _phase = VoiceConversationPhase.replying;
      notifyListeners();
      replyStateChanged();
    } catch (exception) {
      if (!_disposed && epoch == _epoch) await _fail(exception);
    }
  }

  void _onTts() {
    if (active && !tts.voiceConversationActive) {
      unawaited(stop());
      return;
    }
    replyStateChanged();
    _tryBackendDelivery();
  }

  void _onRuntime() {
    if (_disposed || !active) return;
    notifyListeners();
    _tryBackendDelivery();
  }

  void _tryBackendDelivery() {
    if (_disposed ||
        !active ||
        _deliveringBackend ||
        generating() ||
        tts.hasPendingSpeech ||
        runtime?.hasReadyResult != true ||
        _holdingToTalk) {
      return;
    }
    final ready = _phase == VoiceConversationPhase.ready;
    final continuing = _phase == VoiceConversationPhase.replying;
    final quiet =
        (_phase == VoiceConversationPhase.listening || continuing) &&
        (asr.transcript.trim().isEmpty ||
            (continuing && _isEcho(asr.transcript))) &&
        !asr.isVoiceDetected &&
        _clock.elapsed - (_lastVoice ?? Duration.zero) >=
            const Duration(milliseconds: 500);
    if (!ready && !quiet) return;
    final result = runtime!.takeReady();
    if (result != null) unawaited(_deliverBackend(result));
  }

  Future<void> _deliverBackend(VoiceBackendResult result) async {
    final epoch = _epoch;
    final turn = ++_turn;
    _deliveringBackend = true;
    _resume?.cancel();
    _sampling?.cancel();
    _phase = VoiceConversationPhase.replying;
    notifyListeners();
    var enqueued = false;
    try {
      await asr.cancel();
      if (_disposed || epoch != _epoch || turn != _turn) return;
      await tts.beginVoiceReply();
      if (_disposed || epoch != _epoch || turn != _turn) return;
      if (automaticInterrupt) await _listen(epoch, standby: true);
      if (_disposed || epoch != _epoch || turn != _turn) return;
      String? spoken;
      var presentationFailed = false;
      try {
        spoken = await runtime!.composeSpeech(result);
      } catch (_) {
        presentationFailed = true;
        spoken = deliveryFailure;
      }
      if (_disposed ||
          epoch != _epoch ||
          turn != _turn ||
          !runtime!.isCurrent(result) ||
          spoken == null) {
        return;
      }
      if (asr.isActive &&
          (asr.isVoiceDetected ||
              (asr.transcript.trim().isNotEmpty && !_isEcho(asr.transcript)))) {
        await _bargeIn(epoch);
        return;
      }
      if (spoken.isEmpty) {
        runtime!.markDelivered(result);
        enqueued = true;
        return;
      }
      final messageId = await runtime!.save(
        result,
        presentationFailed
            ? (result.failed ? backendFailure : result.text)
            : spoken,
      );
      if (_disposed || epoch != _epoch) return;
      if (turn != _turn ||
          _phase != VoiceConversationPhase.replying ||
          !runtime!.isCurrent(result)) {
        return;
      }
      if (asr.isActive &&
          (asr.isVoiceDetected ||
              (asr.transcript.trim().isNotEmpty && !_isEcho(asr.transcript)))) {
        await _bargeIn(epoch);
        return;
      }
      await tts.enqueueSpeech(messageId, spoken, complete: true);
      enqueued = true;
      runtime!.markDelivered(result);
    } catch (exception) {
      if (!_disposed && epoch == _epoch) await _fail(exception);
    } finally {
      if (!enqueued) runtime?.returnReady(result);
      if (epoch == _epoch) {
        _deliveringBackend = false;
        if (!_disposed) replyStateChanged();
      }
    }
  }

  void replyStateChanged() {
    if (_disposed ||
        _changingMode ||
        _deliveringBackend ||
        _phase != VoiceConversationPhase.replying) {
      return;
    }
    if (tts.error != null) {
      unawaited(_fail(StateError(tts.error!)));
      return;
    }
    final epoch = _epoch;
    if (!handsFree) {
      if (!generating() && !tts.hasPendingSpeech) {
        _phase = VoiceConversationPhase.ready;
        notifyListeners();
        _tryBackendDelivery();
      }
      return;
    }
    if (automaticInterrupt && !asr.isActive && _startingEpoch == null) {
      // Standby PCM capture opens no upstream recognition session.
      unawaited(_listen(epoch, standby: true));
    }
    if (generating() || tts.hasPendingSpeech) {
      _resume?.cancel();
      return;
    }
    if (_resume?.isActive == true) return;
    // PCM capture already has echo cancellation and a local speech detector.
    final delay =
        automaticInterrupt &&
            asr.isListening &&
            selectedRecognizer() is! SystemAsrOptions
        ? Duration.zero
        : const Duration(milliseconds: 450);
    _resume = Timer(delay, () {
      if (_disposed ||
          epoch != _epoch ||
          !active ||
          generating() ||
          tts.hasPendingSpeech) {
        return;
      }
      unawaited(_resumeListening(epoch));
    });
  }

  Future<void> _resumeListening(int epoch) async {
    try {
      if (automaticInterrupt && asr.isListening) {
        if (selectedRecognizer() is SystemAsrOptions) {
          await asr.activateStandby(
            discardBufferedAudio: _isEcho(asr.transcript),
            ignoredTranscriptPrefix: _echoTranscript,
          );
        }
        if (_disposed ||
            epoch != _epoch ||
            _phase != VoiceConversationPhase.replying) {
          return;
        }
        _resetActivity();
        _phase = VoiceConversationPhase.listening;
        _startSampling(epoch);
        _onAsr();
      } else if (_startingEpoch != epoch) {
        await _listen(epoch);
      } else {
        replyStateChanged();
      }
    } catch (exception) {
      if (!_disposed && epoch == _epoch) await _fail(exception);
    }
  }

  Future<void> _bargeIn(
    int epoch, {
    bool manual = false,
    String? recognizedText,
  }) async {
    if (_disposed ||
        epoch != _epoch ||
        _phase != VoiceConversationPhase.replying) {
      return;
    }
    _resume?.cancel();
    _sampling?.cancel();
    _turn++;
    runtime?.cancelDraft();
    runtime?.cancelSpeech();
    _phase = VoiceConversationPhase.interrupting;
    _bargeGate.interrupted(_callClock.elapsed);
    notifyListeners();
    final silence = tts.stop();
    try {
      if (generating()) interruptGeneration();
      await silence;
      if (_disposed || epoch != _epoch) return;
      if (manual && !handsFree && !_holdingToTalk) {
        _phase = VoiceConversationPhase.ready;
        notifyListeners();
        return;
      }
      if (asr.isActive) {
        await asr.activateStandby(
          discardBufferedAudio: manual,
          ignoredTranscriptPrefix: _echoTranscript,
        );
      }
      if (_disposed || epoch != _epoch) return;
      _resetActivity();
      _lastVoice = _clock.elapsed;
      _speechTime = const Duration(milliseconds: 180);
      _phase = VoiceConversationPhase.listening;
      if (handsFree) _startSampling(epoch);
      notifyListeners();
      if (!asr.isActive) {
        if (!manual && asr.transcript.trim().isNotEmpty) {
          unawaited(_send(epoch, recognizedText: recognizedText));
        } else {
          await _listen(epoch);
        }
      }
    } catch (exception) {
      await silence.catchError((Object _) {});
      if (!_disposed && epoch == _epoch) await _fail(exception);
    }
  }

  Future<void> interrupt() async {
    if (!active || _disposed) return;
    await _bargeIn(_epoch, manual: true);
  }

  Future<void> pressToTalk() {
    if (_disposed ||
        !active ||
        handsFree ||
        _holdingToTalk ||
        _changingMode ||
        _phase == VoiceConversationPhase.sending ||
        _phase == VoiceConversationPhase.connecting ||
        _phase == VoiceConversationPhase.interrupting) {
      return Future<void>.value();
    }
    _holdingToTalk = true;
    final epoch = _epoch;
    return _pressStart = _phase == VoiceConversationPhase.replying
        ? _bargeIn(epoch, manual: true)
        : _listen(epoch);
  }

  Future<void> releaseToTalk({bool cancel = false}) async {
    if (!_holdingToTalk) return;
    _holdingToTalk = false;
    final epoch = _epoch;
    await _pressStart;
    if (_disposed || epoch != _epoch || handsFree) return;
    if (cancel) {
      await asr.cancel();
      if (_disposed || epoch != _epoch) return;
      _phase = VoiceConversationPhase.ready;
      notifyListeners();
    } else if (_phase == VoiceConversationPhase.listening) {
      await _send(epoch);
    }
  }

  Future<void> setHandsFree(bool value) async {
    if (!active ||
        _disposed ||
        value == handsFree ||
        _changingMode ||
        _phase == VoiceConversationPhase.sending ||
        _phase == VoiceConversationPhase.connecting ||
        _phase == VoiceConversationPhase.interrupting) {
      return;
    }
    _changingMode = true;
    handsFree = value;
    _holdingToTalk = false;
    _sampling?.cancel();
    _resume?.cancel();
    final epoch = _epoch;
    try {
      await asr.cancel();
      if (_disposed || epoch != _epoch) return;
      if (generating() || tts.hasPendingSpeech) {
        _phase = VoiceConversationPhase.replying;
      } else if (value) {
        await _listen(epoch);
      } else {
        _phase = VoiceConversationPhase.ready;
      }
    } catch (exception) {
      if (!_disposed && epoch == _epoch) await _fail(exception);
    } finally {
      _changingMode = false;
      if (!_disposed && epoch == _epoch) {
        notifyListeners();
        replyStateChanged();
      }
    }
  }

  Future<void> stop() async {
    if (!active) return;
    final epoch = ++_epoch;
    _turn++;
    runtime?.end();
    _deliveringBackend = false;
    _sampling?.cancel();
    _resume?.cancel();
    _holdingToTalk = false;
    _clock.stop();
    _phase = VoiceConversationPhase.idle;
    if (generating()) interruptGeneration();
    ScreenWakelock.setVoiceConversation(false);
    tts.voiceConversationActive = false;
    if (!_disposed) notifyListeners();
    try {
      await asr.cancel();
    } catch (exception) {
      error ??= exception.toString();
    }
    if (epoch == _epoch) {
      try {
        await tts.stop();
      } catch (exception) {
        error ??= exception.toString();
      }
      if (epoch == _epoch) {
        try {
          await tts.setVoiceConversation(false);
        } catch (exception) {
          error ??= exception.toString();
        }
      }
    }
    if (!_disposed && epoch == _epoch) notifyListeners();
  }

  Future<void> _fail(Object exception) async {
    if (_disposed || !active) return;
    final stopping = stop();
    final epoch = _epoch;
    await stopping;
    if (_disposed || epoch != _epoch) return;
    error = exception.toString();
    _phase = VoiceConversationPhase.error;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    asr.removeListener(_onAsr);
    tts.removeListener(_onTts);
    runtime?.removeListener(_onRuntime);
    unawaited(stop());
    super.dispose();
  }
}
