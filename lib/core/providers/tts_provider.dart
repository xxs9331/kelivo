import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;
import 'dart:ui' as ui;
import 'dart:typed_data' show BytesBuilder;

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../services/tts/tts_text_selection.dart';
import '../database/business_preferences.dart';
import '../services/tts/network_tts.dart';
import '../services/tts/qwen_realtime_tts.dart';
import '../services/tts/realtime_pcm_player.dart';
import '../services/asr/asr_audio_capture.dart' show pcm16MonoToWav;
import '../services/mobile_background.dart';
import '../services/tts/tts_playback_models.dart';
import '../services/tts/tts_text_chunker.dart';
import '../services/tts/tts_stream_buffer.dart';

String ttsAudioFileExtensionForMime(String? mime) {
  switch ((mime ?? '').toLowerCase()) {
    case 'audio/mpeg':
    case 'audio/mp3':
      return 'mp3';
    case 'audio/wav':
    case 'audio/x-wav':
      return 'wav';
    case 'audio/ogg':
    case 'audio/opus':
      return 'ogg';
    case 'audio/flac':
      return 'flac';
    case 'audio/pcm':
      return 'pcm';
    default:
      return 'mp3';
  }
}

/// System and network TTS coordinator.
///
/// Long text is split into smaller chunks. Network TTS chunks are prefetched
/// while the current chunk is playing; system TTS chunks are sequenced through
/// flutter_tts with progress callbacks.
class TtsProvider extends ChangeNotifier {
  static const String _rateKey = 'tts_speech_rate_v1';
  static const String _pitchKey = 'tts_pitch_v1';
  static const String _engineKey = 'tts_engine_v1';
  static const String _langKey = 'tts_language_v1';
  static const String _cacheNetworkAudioForReplayKey =
      'tts_cache_network_audio_for_replay_v1';
  static const int _systemChunkMaxLength = 360;
  static const int _networkPrefetchCount = 3;
  static const Duration _seekStep = Duration(seconds: 15);

  final BusinessPreferences preferences;
  final MobileBackgroundCoordinator _background;
  bool _previewPlaying = false;
  late FlutterTts _tts;
  final AudioPlayer _player = AudioPlayer();
  final RealtimePcmPlayer _pcmPlayer;
  final Future<QwenRealtimeTtsSession> Function(QwenTtsOptions)
  _realtimeConnector;
  QwenRealtimeTtsSession? _realtimeSession;
  Future<QwenRealtimeTtsSession>? _realtimeReady;
  Future<void>? _realtimeAudio;
  BytesBuilder _realtimeBytes = BytesBuilder(copy: false);
  Timer? _pcmPositionTimer;
  bool _realtimeActive = false;
  bool voiceConversationActive = false;
  bool _voiceReplyAwaitingMessage = false;
  String _voicePreamblePrefix = '';
  String _voiceReplyContent = '';
  final Set<String> _interruptedVoiceMessages = {};
  bool get hasStartedVoiceReply => _speechStarted;
  RealtimePcmPlayer get voicePcmPlayer => _pcmPlayer;
  bool get supportsVoiceBargeIn => _pcmPlayer.supported;
  String get spokenText => _lastReplayContent ?? '';

  Future<void> setVoiceConversation(bool enabled) async {
    voiceConversationActive = enabled;
    if (!enabled) _interruptedVoiceMessages.clear();
    if (_pcmPlayer.supported) await _pcmPlayer.setVoiceConversation(enabled);
  }

  Future<void> startVoiceConversationBackground() async {
    if (_pcmPlayer.supported) {
      await _pcmPlayer.startVoiceConversationBackground();
    }
  }

  final List<TtsTextChunk> _chunks = <TtsTextChunk>[];
  final Map<int, Future<NetworkTtsResult>> _networkCache =
      <int, Future<NetworkTtsResult>>{};
  final Map<int, NetworkTtsResult> _resolvedNetworkChunks =
      <int, NetworkTtsResult>{};

  TtsPlaybackTimeline _timeline = TtsPlaybackTimeline(const <TtsTextChunk>[]);
  TtsPlaybackState _playbackState = const TtsPlaybackState();

  bool _initialized = false;
  bool _engineReady = false;
  bool _isSpeaking = false;
  bool _isPaused = false;
  bool _usingNetwork = false;
  bool _ignoreTtsStopCallbacks = false;
  bool _networkSeekInterruptedChunk = false;
  String? _error;
  String? _lastReplayContent;
  TtsServiceOptions? _lastReplayNetworkService;

  // Settings
  double _speechRate = 0.5; // flutter_tts platform value, 0.5 is normal.
  double _pitch = 1.0;
  bool _cacheNetworkAudioForReplay = false;
  String? _engineId;
  String? _languageTag;

  int _sessionId = 0;
  int _currentChunkIndex = 0;
  int _currentChunkTextOffset = 0;
  Duration _currentChunkPosition = Duration.zero;
  Duration? _currentChunkDuration;
  Duration _pendingNetworkSeekOffset = Duration.zero;
  Completer<void>? _speakingCompleter;
  Completer<void>? _networkChunkCompleter;
  String? _speechMessageId;
  TtsStreamBuffer _speechBuffer = TtsStreamBuffer();
  String _speechSpokenText = '';
  bool _speechInputOpen = false;
  bool _speechCancelled = false;
  bool _speechStarted = false;
  int _speechEpoch = 0;
  Future<void> _speechUpdates = Future<void>.value();
  Completer<void>? _speechReady;

  StreamSubscription<void>? _playerCompleteSub;
  StreamSubscription<Duration>? _playerPositionSub;
  StreamSubscription<Duration>? _playerDurationSub;
  StreamSubscription<PlayerState>? _playerStateSub;

  bool get _backgroundSpeechAllowed =>
      _background.platform != TargetPlatform.iOS ||
      (!_background.hasCaptureAudio &&
          (_background.isForeground ||
              _background.settings.backgroundSpeechEnabled));

  Future<void> _claimSpeechAudio() async {
    await _background.setAudioOwner('speechBuffering', true);
    await _background.setAudioOwner('speech', true);
  }

  void _releaseSpeechWork() {
    _releaseSpeechAudio();
    unawaited(_background.setAudioOwner('speechBuffering', false));
  }

  void _releaseSpeechAudio() {
    unawaited(_background.setAudioOwner('speech', false));
  }

  bool get isAvailable => _initialized;
  bool get isSpeaking => _isSpeaking || _previewPlaying;
  bool get isPaused => _isPaused;
  bool get hasPendingSpeech =>
      isSpeaking || _speechInputOpen || _realtimeActive;
  bool get canSeek => !_realtimeActive;
  bool get usingNetwork => _usingNetwork;
  String? get error => _error;
  double get speechRate => _speechRate;
  double get pitch => _pitch;
  bool get cacheNetworkAudioForReplay => _cacheNetworkAudioForReplay;
  String? get engineId => _engineId;
  String? get languageTag => _languageTag;
  TtsPlaybackState get playbackState => _playbackState;
  Duration get seekStep => _seekStep;
  bool get canSaveNetworkAudio =>
      _lastReplayNetworkService != null &&
      _chunks.isNotEmpty &&
      !_realtimeActive;

  TtsProvider({
    required this.preferences,
    MobileBackgroundCoordinator? background,
    RealtimePcmPlayer? pcmPlayer,
    Future<QwenRealtimeTtsSession> Function(QwenTtsOptions)? realtimeConnector,
  }) : _background = background ?? MobileBackgroundCoordinator.instance,
       _pcmPlayer = pcmPlayer ?? RealtimePcmPlayer(),
       _realtimeConnector =
           realtimeConnector ?? QwenRealtimeTtsSession.connect {
    _pcmPlayer.onInterrupted = () {
      if (_realtimeActive) {
        final session = _sessionId;
        unawaited(
          pause().catchError((Object error) => _failRealtime(session, error)),
        );
      }
    };
    _pcmPlayer.onCallInterrupted = () {
      voiceConversationActive = false;
      notifyListeners();
    };
    _init();
  }

  Future<void> _init() async {
    try {
      _tts = FlutterTts();
      await preferences.load();
      _speechRate = (preferences.getDouble(_rateKey) ?? 0.5)
          .clamp(0.1, 1.0)
          .toDouble();
      _pitch = (preferences.getDouble(_pitchKey) ?? 1.0)
          .clamp(0.5, 2.0)
          .toDouble();
      _cacheNetworkAudioForReplay =
          preferences.getBool(_cacheNetworkAudioForReplayKey) ?? false;
      _engineId = preferences.getString(_engineKey);
      _languageTag = preferences.getString(_langKey);
      _playbackState = _playbackState.copyWith(
        speed: TtsPlaybackSpeed.normalize(_speechRate * 2),
      );

      _bindTtsHandlers();
      _bindAudioPlayerHandlers();
      // A sentence boundary must not destroy and recreate the Android player.
      await _player.setReleaseMode(ReleaseMode.stop);

      await _kickEngine();
      await _ensureBound(timeout: const Duration(seconds: 5));
      await _selectEngine();
      await _applyConfig();

      _initialized = true;
      notifyListeners();
    } catch (e) {
      _error = e.toString();
      _initialized = false;
      _playbackState = _playbackState.copyWith(
        status: TtsPlaybackStatus.error,
        errorMessage: _error,
      );
      notifyListeners();
    }
  }

  void _bindTtsHandlers() {
    _tts.setStartHandler(() {
      _isSpeaking = true;
      _isPaused = false;
      _updatePlaybackState(status: TtsPlaybackStatus.playing, clearError: true);
    });
    _tts.setCompletionHandler(() {
      if (_ignoreTtsStopCallbacks) return;
      if (!_usingNetwork) _advanceSystemChunkOrFinish();
    });
    _tts.setCancelHandler(() {
      if (_ignoreTtsStopCallbacks) return;
      _stopInternal(updateState: true);
    });
    _tts.setPauseHandler(() {
      _isPaused = true;
      _updatePlaybackState(status: TtsPlaybackStatus.paused);
    });
    _tts.setContinueHandler(() {
      _isPaused = false;
      _updatePlaybackState(status: TtsPlaybackStatus.playing);
    });
    _tts.setProgressHandler((text, start, end, word) {
      if (_usingNetwork || _currentChunkIndex >= _chunks.length) return;
      final chunk = _chunks[_currentChunkIndex];
      final spokenEnd = (_currentChunkTextOffset + end)
          .clamp(0, chunk.text.length)
          .toInt();
      _currentChunkPosition = _estimatedPositionInChunk(chunk, spokenEnd);
      _updatePositionFromCurrentChunk();
    });
    _tts.setErrorHandler((msg) {
      _error = msg?.toString();
      _stopInternal(updateState: false);
      _playbackState = _playbackState.copyWith(
        status: TtsPlaybackStatus.error,
        errorMessage: _error,
      );
      notifyListeners();
    });
  }

  void _bindAudioPlayerHandlers() {
    _playerCompleteSub = _player.onPlayerComplete.listen((_) {
      _completeNetworkChunk();
    });
    _playerPositionSub = _player.onPositionChanged.listen((position) {
      if (!_usingNetwork || _currentChunkIndex >= _chunks.length) return;
      _currentChunkPosition = position;
      _updatePositionFromCurrentChunk();
    });
    _playerDurationSub = _player.onDurationChanged.listen((duration) {
      if (!_usingNetwork || _currentChunkIndex >= _chunks.length) return;
      _currentChunkDuration = duration;
      _updatePositionFromCurrentChunk();
    });
    _playerStateSub = _player.onPlayerStateChanged.listen((state) {
      if (state != PlayerState.playing) {
        if (_usingNetwork) {
          _releaseSpeechAudio();
        } else {
          _previewPlaying = false;
          _releaseSpeechWork();
        }
      }
      if (!_usingNetwork) return;
      switch (state) {
        case PlayerState.playing:
          _isSpeaking = true;
          _isPaused = false;
          _updatePlaybackState(status: TtsPlaybackStatus.playing);
          break;
        case PlayerState.paused:
          _isPaused = true;
          _updatePlaybackState(status: TtsPlaybackStatus.paused);
          break;
        case PlayerState.stopped:
        case PlayerState.completed:
        case PlayerState.disposed:
          break;
      }
    });
  }

  Future<void> _applyConfig() async {
    try {
      await _tts.setSpeechRate(_speechRate);
    } catch (_) {}
    try {
      await _tts.setPitch(_pitch);
    } catch (_) {}
    try {
      await _tts.setVolume(1.0);
    } catch (_) {}
    final loc = ui.PlatformDispatcher.instance.locale;
    final defaultTag = _localeToTag(loc);
    try {
      if (_engineId != null && _engineId!.isNotEmpty) {
        try {
          await _tts.setEngine(_engineId!);
        } catch (_) {}
      }
      final tag = (_languageTag == null || _languageTag!.isEmpty)
          ? defaultTag
          : _languageTag!;
      final res = await _tts.isLanguageAvailable(tag);
      if (res == true) {
        await _tts.setLanguage(tag);
      } else {
        final zh = loc.languageCode.toLowerCase().startsWith('zh');
        final fb = zh ? 'zh-CN' : 'en-US';
        final ok = await _tts.isLanguageAvailable(fb);
        if (ok == true) {
          await _tts.setLanguage(fb);
        }
      }
    } catch (_) {}
    try {
      await _tts.awaitSpeakCompletion(true);
    } catch (_) {}
    try {
      await _tts.awaitSynthCompletion(true);
    } catch (_) {}
    try {
      await _tts.setQueueMode(1);
    } catch (_) {}
  }

  Future<void> _recreateEngine() async {
    await _stopSystemTtsIgnoringCallbacks();
    _engineReady = false;
    _tts = FlutterTts();
    _bindTtsHandlers();
    await _kickEngine();
    await _ensureBound(timeout: const Duration(seconds: 2));
    await _selectEngine();
    await _applyConfig();
  }

  Future<void> _kickEngine() async {
    try {
      await _tts.getLanguages;
    } catch (_) {}
    try {
      await _tts.getEngines;
    } catch (_) {}
  }

  Future<void> _ensureBound({
    Duration timeout = const Duration(seconds: 3),
  }) async {
    if (_engineReady) return;
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      try {
        final langs = await _tts.getLanguages;
        if (langs != null) {
          _engineReady = true;
          notifyListeners();
          return;
        }
      } catch (_) {}
      await Future.delayed(const Duration(milliseconds: 120));
    }
  }

  Future<void> _selectEngine() async {
    try {
      final engines = await _tts.getEngines;
      if (engines is List && engines.isNotEmpty) {
        String? chosen;
        for (final e in engines) {
          final s = e.toString();
          if (s.toLowerCase().contains('google')) {
            chosen = s;
            break;
          }
        }
        chosen ??= engines.first.toString();
        try {
          await _tts.setEngine(chosen);
        } catch (_) {}
      }
    } catch (_) {}
  }

  Future<void> setSpeechRate(double rate) async {
    final r = rate.clamp(0.1, 1.0).toDouble();
    if (_speechRate == r) return;
    _speechRate = r;
    if (!_playbackState.isActive) {
      _playbackState = _playbackState.copyWith(
        speed: TtsPlaybackSpeed.normalize(_speechRate * 2),
      );
    }
    try {
      await _tts.setSpeechRate(_speechRate);
    } catch (_) {}
    notifyListeners();
    await preferences.setDouble(_rateKey, _speechRate);
  }

  Future<void> setPitch(double v) async {
    final p = v.clamp(0.5, 2.0).toDouble();
    if (_pitch == p) return;
    _pitch = p;
    try {
      await _tts.setPitch(_pitch);
    } catch (_) {}
    notifyListeners();
    await preferences.setDouble(_pitchKey, _pitch);
  }

  Future<void> setCacheNetworkAudioForReplay(bool value) async {
    if (_cacheNetworkAudioForReplay == value) return;
    _cacheNetworkAudioForReplay = value;
    notifyListeners();
    await preferences.setBool(_cacheNetworkAudioForReplayKey, value);
  }

  Future<List<String>> listEngines() async {
    try {
      final res = await _tts.getEngines;
      if (res is List) return res.map((e) => e.toString()).toList();
    } catch (_) {}
    return const <String>[];
  }

  Future<List<String>> listLanguages() async {
    try {
      final res = await _tts.getLanguages;
      if (res is List) return res.map((e) => e.toString()).toList();
    } catch (_) {}
    return const <String>[];
  }

  Future<void> setEngineId(String id) async {
    _engineId = id;
    await preferences.setString(_engineKey, id);
    try {
      await _tts.setEngine(id);
    } catch (_) {}
    await _applyConfig();
    notifyListeners();
  }

  Future<void> setLanguageTag(String tag) async {
    _languageTag = tag;
    await preferences.setString(_langKey, tag);
    try {
      await _tts.setLanguage(tag);
    } catch (_) {}
    notifyListeners();
  }

  /// With [waitForCompletion] false, returns after old-player cleanup and the
  /// native buffering lease are complete. Generation may then end safely;
  /// neither a network response nor the spoken audio blocks that handoff.
  Future<void> speak(
    String text, {
    bool flush = true,
    bool waitForCompletion = true,
    bool plainText = false,
  }) async {
    if (!_initialized) return;
    final selected = await _getSelectedNetworkService();
    if (selected != null && selected.enabled) {
      return _speakQueued(
        text,
        networkService: selected,
        flush: flush,
        waitForCompletion: waitForCompletion,
        plainText: plainText,
      );
    }
    return _speakQueued(
      text,
      flush: flush,
      waitForCompletion: waitForCompletion,
      plainText: plainText,
    );
  }

  Future<void> speakSystem(
    String text, {
    bool flush = true,
    bool plainText = false,
  }) async {
    if (!_initialized) return;
    return _speakQueued(text, flush: flush, plainText: plainText);
  }

  /// [content] is the entire current reply, not a token delta. Completion only
  /// closes input; synthesis and playback never block model generation.
  Future<void> beginVoiceReply() {
    _voicePreamblePrefix = '';
    _voiceReplyContent = '';
    _voiceReplyAwaitingMessage = false;
    final ready = enqueueSpeech('voice-preamble-${const Uuid().v4()}', '');
    _voiceReplyAwaitingMessage = true;
    return ready;
  }

  /// A local acknowledgement shares the eventual reply's voice and audio queue.
  Future<void> speakVoicePreamble(String text) async {
    final epoch = _speechEpoch;
    while (true) {
      final pending = _speechUpdates;
      await pending;
      if (epoch != _speechEpoch ||
          _speechCancelled ||
          !voiceConversationActive) {
        return;
      }
      if (identical(pending, _speechUpdates)) break;
    }
    if (_speechStarted ||
        _speechBuffer.hasConsumedText ||
        _voicePreamblePrefix.isNotEmpty ||
        _speechMessageId == null) {
      return;
    }
    _voicePreamblePrefix = '$text\n\n';
    await enqueueSpeech(_speechMessageId!, _voiceReplyContent);
  }

  Future<void> enqueueSpeech(
    String messageId,
    String content, {
    bool complete = false,
  }) {
    if (!_initialized) return Future<void>.value();
    if (voiceConversationActive &&
        _interruptedVoiceMessages.contains(messageId)) {
      return Future<void>.value();
    }
    if (voiceConversationActive &&
        _voiceReplyAwaitingMessage &&
        _speechMessageId != messageId &&
        !_speechCancelled) {
      _speechMessageId = messageId;
      _voiceReplyAwaitingMessage = false;
    }
    if (_speechMessageId != messageId) {
      _voicePreamblePrefix = '';
      _voiceReplyContent = '';
      _voiceReplyAwaitingMessage = false;
      _sessionId++;
      _speechInputOpen = false;
      _wakeSpeechQueue();
      _stopInternal(updateState: true, cancelSpeechInput: false);
      _speechMessageId = messageId;
      _speechBuffer = TtsStreamBuffer();
      _speechSpokenText = '';
      _speechCancelled = false;
      _speechStarted = false;
      _speechInputOpen = true;
      _speechEpoch++;
      final epoch = _speechEpoch;
      _speechUpdates = _speechUpdates.then((_) async {
        if (epoch == _speechEpoch) await _stopPlaybackEngines();
      });
    }
    _voiceReplyContent = content;
    final epoch = _speechEpoch;
    return _speechUpdates = _speechUpdates
        .then((_) async {
          if (epoch != _speechEpoch || _speechCancelled) return;
          final service = _speechStarted
              ? _lastReplayNetworkService
              : await _getSelectedNetworkService();
          if (epoch != _speechEpoch || _speechCancelled) return;
          final prefixes = _speechBuffer.update(
            '$_voicePreamblePrefix$content',
            complete: complete,
            boundary: !voiceConversationActive
                ? TtsStreamBoundary.paragraph
                : service?.enabled == true && _canUseRealtime(service)
                ? TtsStreamBoundary.clause
                : TtsStreamBoundary.sentence,
          );
          for (final prefix in prefixes) {
            final spoken = TtsTextSelection.stripMarkdown(prefix).trim();
            if (!spoken.startsWith(_speechSpokenText)) {
              throw StateError('Already spoken Markdown was rewritten');
            }
            final next = spoken.substring(_speechSpokenText.length).trim();
            _speechSpokenText = spoken;
            if (next.isEmpty ||
                RegExp(r'^[\s.!?;:。！？；：，、…“”‘’「」『』（）()]+$').hasMatch(next)) {
              continue;
            }
            if (!_speechStarted) {
              _speechStarted = true;
              _speechInputOpen = true;
              await _speakQueued(
                next,
                networkService: service?.enabled == true ? service : null,
                waitForCompletion: false,
                streaming: true,
              );
              if (epoch != _speechEpoch || _speechCancelled) return;
            } else if (_realtimeActive) {
              final session = _sessionId;
              unawaited(
                _realtimeReady!
                    .then<void>((connection) {
                      if (epoch == _speechEpoch && !_speechCancelled) {
                        connection.append(' $next');
                      }
                    })
                    .catchError(
                      (Object error) => _failRealtime(session, error),
                    ),
              );
              _lastReplayContent = _speechSpokenText;
              _chunks[0] = TtsTextChunk(
                index: 0,
                text: _speechSpokenText,
                startOffset: 0,
              );
              _timeline = TtsPlaybackTimeline(_chunks);
              _updatePlaybackState();
            } else {
              final offset = _chunks.last.endOffset;
              final waiting = _currentChunkIndex >= _chunks.length;
              for (final chunk in TtsTextChunker.split(
                next,
                maxChunkLength: _usingNetwork
                    ? networkTtsMaxCharsPerRequest(_lastReplayNetworkService!)
                    : _systemChunkMaxLength,
              )) {
                _chunks.add(
                  TtsTextChunk(
                    index: _chunks.length,
                    text: chunk.text,
                    startOffset: offset + chunk.startOffset,
                  ),
                );
              }
              _lastReplayContent = _speechSpokenText;
              _timeline = TtsPlaybackTimeline(_chunks);
              _updatePlaybackState();
              _wakeSpeechQueue();
              if (_usingNetwork) {
                _prefetchNetworkChunks(
                  _lastReplayNetworkService!,
                  _sessionId,
                  _currentChunkIndex,
                );
              } else if (waiting && !_isPaused) {
                unawaited(_speakCurrentSystemChunk(_sessionId));
              }
            }
          }
          if (complete && epoch == _speechEpoch && _speechInputOpen) {
            _speechInputOpen = false;
            _wakeSpeechQueue();
            if (_realtimeActive) {
              final session = _sessionId;
              unawaited(
                _realtimeReady!
                    .then<void>(
                      (connection) => _finishRealtime(session, connection),
                    )
                    .catchError(
                      (Object error) => _failRealtime(session, error),
                    ),
              );
            }
            if (!_speechStarted) _cancelSpeechInput();
            if (_speechStarted &&
                !_usingNetwork &&
                _currentChunkIndex >= _chunks.length) {
              _finishPlayback(status: TtsPlaybackStatus.ended);
            }
          }
        })
        .catchError((Object error) async {
          if (epoch != _speechEpoch) return;
          final session = ++_sessionId;
          _cancelSpeechInput();
          await _stopPlaybackEngines();
          if (session != _sessionId) return;
          _error = error.toString();
          _finishPlayback(status: TtsPlaybackStatus.error, error: _error);
        });
  }

  /// Cancelling input also ignores later updates for this reply. Completed
  /// narration can continue playing when the model releases its resources.
  Future<void> stopStreamingSpeech({bool onlyIfInputOpen = false}) async {
    if (_speechMessageId == null || _speechCancelled) return;
    if (onlyIfInputOpen && !_speechInputOpen) return;
    if (_speechStarted && _isSpeaking) {
      await stop();
    } else {
      _cancelSpeechInput();
    }
  }

  void _cancelSpeechInput() {
    if (voiceConversationActive && _speechMessageId != null) {
      _interruptedVoiceMessages.add(_speechMessageId!);
    }
    _voiceReplyAwaitingMessage = false;
    _speechCancelled = true;
    _speechInputOpen = false;
    _speechEpoch++;
    _wakeSpeechQueue();
  }

  void _wakeSpeechQueue() {
    final ready = _speechReady;
    _speechReady = null;
    if (ready != null && !ready.isCompleted) ready.complete();
  }

  Future<void> speakWithNetworkService(
    TtsServiceOptions service,
    String text, {
    bool flush = true,
    bool plainText = false,
  }) async {
    await _speakQueued(
      text,
      networkService: service,
      flush: flush,
      plainText: plainText,
    );
  }

  Future<void> _speakQueued(
    String text, {
    TtsServiceOptions? networkService,
    bool flush = true,
    bool reuseResolvedNetworkAudio = false,
    bool waitForCompletion = true,
    bool streaming = false,
    bool plainText = false,
  }) async {
    final content = (plainText ? text : TtsTextSelection.stripMarkdown(text))
        .trim();
    if (content.isEmpty) return;
    if (!streaming) _cancelSpeechInput();
    final speechEpoch = _speechEpoch;
    final session = ++_sessionId;
    if (_speakingCompleter?.isCompleted == false) {
      _speakingCompleter!.complete();
    }
    if (flush) await _stopPlaybackEngines();
    if (session != _sessionId ||
        (streaming && (speechEpoch != _speechEpoch || _speechCancelled))) {
      return;
    }
    _lastReplayContent = content;
    _lastReplayNetworkService = networkService;

    _previewPlaying = false;
    _usingNetwork = networkService != null;
    _networkCache.clear();
    if (!reuseResolvedNetworkAudio) _resolvedNetworkChunks.clear();
    final chunks = reuseResolvedNetworkAudio
        ? List<TtsTextChunk>.of(_chunks)
        : TtsTextChunker.split(
            content,
            maxChunkLength: _usingNetwork
                ? networkTtsMaxCharsPerRequest(networkService!)
                : _systemChunkMaxLength,
          );
    _chunks
      ..clear()
      ..addAll(chunks);
    if (_chunks.isEmpty) return;

    _timeline = TtsPlaybackTimeline(_chunks);
    _currentChunkIndex = 0;
    _currentChunkTextOffset = 0;
    _currentChunkPosition = Duration.zero;
    _currentChunkDuration = null;
    _pendingNetworkSeekOffset = Duration.zero;
    _networkSeekInterruptedChunk = false;
    _isSpeaking = true;
    _isPaused = false;
    _error = null;
    _speakingCompleter = Completer<void>();
    final playbackFuture = _speakingCompleter!.future;
    _playbackState = TtsPlaybackState(
      status: TtsPlaybackStatus.buffering,
      duration: _timeline.estimatedDuration,
      speed: _playbackState.speed,
      totalChunks: _chunks.length,
      usingNetwork: _usingNetwork,
    );
    notifyListeners();

    if (!_backgroundSpeechAllowed) {
      _isPaused = true;
      _updatePlaybackState(status: TtsPlaybackStatus.paused);
    } else {
      await _background.setAudioOwner('speechBuffering', true);
    }
    if (session != _sessionId) {
      _releaseSpeechWork();
      return;
    }
    if (_usingNetwork &&
        !reuseResolvedNetworkAudio &&
        _canUseRealtime(networkService)) {
      _realtimeActive = true;
      _chunks
        ..clear()
        ..add(TtsTextChunk(index: 0, text: content, startOffset: 0));
      _timeline = TtsPlaybackTimeline(_chunks);
      _updatePlaybackState();
      _realtimeReady = _beginRealtime(
        session,
        networkService as QwenTtsOptions,
        content,
      );
      unawaited(
        _realtimeReady!
            .then<void>((connection) async {
              if (!streaming) await _finishRealtime(session, connection);
            })
            .catchError((Object error) => _failRealtime(session, error)),
      );
    } else if (_usingNetwork) {
      unawaited(_runNetworkQueue(session, networkService!));
    } else if (!_isPaused) {
      final playback = _ensureBound().then(
        (_) => _speakCurrentSystemChunk(session),
      );
      if (waitForCompletion) {
        await playback;
      } else {
        unawaited(
          playback.catchError((Object error) {
            if (session != _sessionId) return;
            _error = error.toString();
            _finishPlayback(status: TtsPlaybackStatus.error, error: _error);
          }),
        );
      }
    }
    if (waitForCompletion) return playbackFuture;
  }

  bool _canUseRealtime(TtsServiceOptions? service) =>
      _pcmPlayer.supported &&
      service is QwenTtsOptions &&
      service.useRealtime &&
      (service.model.startsWith('qwen3-tts-flash') ||
          service.model.contains('-realtime'));

  Future<QwenRealtimeTtsSession> _beginRealtime(
    int session,
    QwenTtsOptions options,
    String content,
  ) async {
    final connection = await _realtimeConnector(options);
    if (session != _sessionId) {
      await connection.cancel();
      throw StateError('Realtime speech was cancelled');
    }
    _realtimeSession = connection;
    _realtimeBytes = BytesBuilder(copy: false);
    await _pcmPlayer.start(
      session,
      sampleRate: QwenRealtimeTtsSession.sampleRate,
      speed: _playbackState.speed,
    );
    if (session != _sessionId) return connection;
    if (_isPaused || !_backgroundSpeechAllowed) await _pcmPlayer.pause();
    _realtimeAudio = _consumeRealtimeAudio(session, connection);
    unawaited(
      _realtimeAudio!.catchError(
        (Object error) => _failRealtime(session, error),
      ),
    );
    _pcmPositionTimer?.cancel();
    _pcmPositionTimer = Timer.periodic(const Duration(milliseconds: 200), (
      _,
    ) async {
      if (session != _sessionId || !_realtimeActive) return;
      try {
        final position = await _pcmPlayer.position();
        if (session != _sessionId || !_realtimeActive) return;
        _playbackState = _playbackState.copyWith(position: position);
        notifyListeners();
      } catch (error) {
        await _failRealtime(session, error);
      }
    });
    connection.append(content);
    return connection;
  }

  Future<void> _consumeRealtimeAudio(
    int session,
    QwenRealtimeTtsSession connection,
  ) async {
    var audible = false;
    await for (final bytes in connection.audio) {
      if (session != _sessionId) return;
      _realtimeBytes.add(bytes);
      if (!audible) {
        audible = true;
        if (!_isPaused) await _claimSpeechAudio();
      }
      if (session != _sessionId) return;
      await _pcmPlayer.write(session, bytes);
      if (session != _sessionId) return;
      _updatePlaybackState(
        status: _isPaused
            ? TtsPlaybackStatus.paused
            : TtsPlaybackStatus.playing,
      );
    }
  }

  Future<void> _finishRealtime(
    int session,
    QwenRealtimeTtsSession connection,
  ) async {
    if (session != _sessionId) return;
    await connection.finish();
    await _realtimeAudio;
    if (session != _sessionId) return;
    final pcm = _realtimeBytes.takeBytes();
    if (pcm.isEmpty) throw StateError('Qwen realtime returned no audio');
    _resolvedNetworkChunks[0] = NetworkTtsResult(
      bytes: pcm16MonoToWav(pcm, sampleRate: QwenRealtimeTtsSession.sampleRate),
      mime: 'audio/wav',
      sampleRate: QwenRealtimeTtsSession.sampleRate,
    );
    await _pcmPlayer.finish(session);
    if (session != _sessionId) return;
    await _pcmPlayer.stop();
    if (session != _sessionId) return;
    _pcmPositionTimer?.cancel();
    _realtimeSession = null;
    _realtimeReady = null;
    _realtimeActive = false;
    _finishPlayback(status: TtsPlaybackStatus.ended);
  }

  Future<void> _failRealtime(int session, Object error) async {
    if (session != _sessionId) return;
    final failed = ++_sessionId;
    await _stopPlaybackEngines();
    if (failed != _sessionId) return;
    _error = error.toString();
    _finishPlayback(status: TtsPlaybackStatus.error, error: _error);
  }

  Future<void> pause() async {
    if (_previewPlaying) {
      _previewPlaying = false;
      try {
        await _player.pause();
      } finally {
        _releaseSpeechWork();
      }
      return;
    }
    if (!_initialized || !_isSpeaking || _isPaused) return;
    final session = _sessionId;
    // Mark immediately so a pending network result cannot start during pause.
    _isPaused = true;
    try {
      if (_realtimeActive) {
        await _pcmPlayer.pause();
      } else if (_usingNetwork) {
        await _player.pause();
      } else {
        await _ensureBound();
        try {
          await _tts.pause();
        } catch (_) {}
      }
    } finally {
      // Audio services can disappear during a call/route change. Even when
      // the player rejects pause, it must not retain the silent-audio lease.
      if (session == _sessionId && _isSpeaking) {
        _isPaused = true;
        _updatePlaybackState(status: TtsPlaybackStatus.paused);
      }
    }
  }

  Future<void> resume() async {
    if (!_initialized || !_isPaused) return;
    if (!_backgroundSpeechAllowed) return;
    if (_realtimeActive) {
      final session = _sessionId;
      await _claimSpeechAudio();
      if (session != _sessionId || !_realtimeActive) return;
      await _pcmPlayer.resume();
      if (session != _sessionId) return;
      _isPaused = false;
      _updatePlaybackState(status: TtsPlaybackStatus.playing);
      return;
    }
    if (_usingNetwork) {
      final session = _sessionId;
      final hasSource = _networkChunkCompleter != null;
      if (hasSource) {
        await _claimSpeechAudio();
      } else {
        // The network queue claims audible playback when the source is ready.
        // Buffering alone must let native silent-audio keepalive continue.
        await _background.setAudioOwner('speechBuffering', true);
      }
      if (session != _sessionId || !_backgroundSpeechAllowed) return;
      if (hasSource) await _player.resume();
      _isPaused = false;
      _updatePlaybackState(
        status: hasSource
            ? TtsPlaybackStatus.playing
            : TtsPlaybackStatus.buffering,
      );
      return;
    }
    _isPaused = false;
    if (_currentChunkIndex >= _chunks.length) {
      if (_speechInputOpen) {
        _updatePlaybackState(status: TtsPlaybackStatus.buffering);
      } else {
        _finishPlayback(status: TtsPlaybackStatus.ended);
      }
      return;
    }
    await _restartSystemAt(
      _sessionId,
      _currentChunkIndex,
      _currentChunkPosition,
      status: TtsPlaybackStatus.playing,
    );
  }

  Future<void> togglePause() async {
    if (_playbackState.status == TtsPlaybackStatus.ended) {
      await replay();
      return;
    }
    if (_isPaused) {
      await resume();
    } else {
      await pause();
    }
  }

  Future<void> replay() async {
    if (!_initialized) return;
    final content = _lastReplayContent;
    if (content == null || content.isEmpty) return;
    final networkService = _lastReplayNetworkService;
    await _speakQueued(
      content,
      networkService: networkService,
      flush: true,
      plainText: true,
      reuseResolvedNetworkAudio:
          _cacheNetworkAudioForReplay &&
          networkService != null &&
          _hasCompleteResolvedNetworkAudio(),
    );
  }

  bool _hasCompleteResolvedNetworkAudio() {
    if (_chunks.isEmpty || _resolvedNetworkChunks.length != _chunks.length) {
      return false;
    }
    for (var i = 0; i < _chunks.length; i++) {
      if (!_resolvedNetworkChunks.containsKey(i)) return false;
    }
    return true;
  }

  Future<void> stop() async {
    _cancelSpeechInput();
    final session = ++_sessionId;
    await _stopPlaybackEngines();
    if (session != _sessionId) return;
    _stopInternal(updateState: true);
  }

  Future<void> seekBackward() => seekRelative(-_seekStep);

  Future<void> seekForward() => seekRelative(_seekStep);

  Future<void> seekRelative(Duration delta) async {
    if (!canSeek) return;
    if (_chunks.isEmpty || !_playbackState.isActive) return;
    final target = _timeline.seekTarget(
      currentPosition: _playbackState.position,
      delta: delta,
    );
    await _seekToTarget(target);
  }

  Future<void> seekTo(Duration position) async {
    if (!canSeek) return;
    if (_chunks.isEmpty || !_playbackState.isActive) return;
    final target = _timeline.seekTarget(
      currentPosition: Duration.zero,
      delta: position,
    );
    await _seekToTarget(target);
  }

  Future<void> cyclePlaybackSpeed() async {
    await setPlaybackSpeed(TtsPlaybackSpeed.next(_playbackState.speed));
  }

  Future<void> setPlaybackSpeed(double speed) async {
    final normalized = TtsPlaybackSpeed.normalize(speed);
    _playbackState = _playbackState.copyWith(speed: normalized);
    if (_realtimeActive) {
      await _pcmPlayer.setSpeed(normalized);
    } else if (_usingNetwork) {
      try {
        await _player.setPlaybackRate(normalized);
      } catch (_) {}
    } else {
      try {
        await _tts.setSpeechRate(TtsPlaybackSpeed.toSystemRate(normalized));
      } catch (_) {}
      if (_playbackState.isActive && !_isPaused) {
        await _restartSystemAt(
          _sessionId,
          _currentChunkIndex,
          _currentChunkPosition,
        );
      }
    }
    notifyListeners();
  }

  Future<String?> testNetworkService(
    TtsServiceOptions service,
    String text,
  ) async {
    final content = TtsTextSelection.stripMarkdown(text).trim();
    if (content.isEmpty) return null;
    try {
      final res = await NetworkTtsService.synthesize(
        options: service,
        text: content,
      );
      try {
        await _player.stop();
      } catch (_) {}
      if (_backgroundSpeechAllowed) {
        await _playAudioBytes(res.bytes, mime: res.mime);
      }
      return null;
    } catch (e) {
      return e.toString();
    }
  }

  Future<void> _runNetworkQueue(int session, TtsServiceOptions service) async {
    try {
      while (session == _sessionId) {
        if (_currentChunkIndex >= _chunks.length) {
          if (!_speechInputOpen) break;
          final ready = _speechReady ??= Completer<void>();
          _releaseSpeechAudio();
          _updatePlaybackState(
            status: _isPaused
                ? TtsPlaybackStatus.paused
                : TtsPlaybackStatus.buffering,
          );
          await ready.future;
          continue;
        }
        if (_isPaused) {
          await Future<void>.delayed(const Duration(milliseconds: 80));
          continue;
        }
        final chunkIndex = _currentChunkIndex;
        _prefetchNetworkChunks(service, session, chunkIndex);
        _currentChunkPosition = Duration.zero;
        _currentChunkDuration = null;
        _updatePlaybackState(
          status: TtsPlaybackStatus.buffering,
          currentChunkIndex: chunkIndex,
        );
        _releaseSpeechAudio();
        final result = await _networkResultFor(service, session, chunkIndex);
        if (!_backgroundSpeechAllowed && session == _sessionId) {
          _isPaused = true;
          _updatePlaybackState(status: TtsPlaybackStatus.paused);
        }
        while (_isPaused && session == _sessionId) {
          await Future<void>.delayed(const Duration(milliseconds: 80));
        }
        if (session != _sessionId) break;
        _resolvedNetworkChunks[chunkIndex] = result;
        if (_currentChunkIndex != chunkIndex) continue;
        final seekOffset = _pendingNetworkSeekOffset;
        _pendingNetworkSeekOffset = Duration.zero;
        final played = await _playNetworkResult(
          result,
          session: session,
          seekOffset: seekOffset,
        );
        if (!played) continue;
        if (session != _sessionId) break;
        final wasInterruptedForSeek = _networkSeekInterruptedChunk;
        _networkSeekInterruptedChunk = false;
        if (_currentChunkIndex == chunkIndex && !wasInterruptedForSeek) {
          _currentChunkIndex++;
        }
      }
      if (session == _sessionId) {
        await _finishNetworkPlayback(session, TtsPlaybackStatus.ended);
      }
    } catch (e) {
      if (session != _sessionId) return;
      _error = e.toString();
      await _finishNetworkPlayback(
        session,
        TtsPlaybackStatus.error,
        error: _error,
      );
    }
  }

  Future<void> _finishNetworkPlayback(
    int session,
    TtsPlaybackStatus status, {
    String? error,
  }) async {
    if (session != _sessionId) return;
    try {
      await _player.release();
    } catch (_) {}
    if (session == _sessionId) _finishPlayback(status: status, error: error);
  }

  void _prefetchNetworkChunks(
    TtsServiceOptions service,
    int session,
    int startIndex,
  ) {
    final end = (startIndex + _networkPrefetchCount)
        .clamp(0, _chunks.length)
        .toInt();
    for (var i = startIndex; i < end; i++) {
      _networkResultFor(service, session, i);
    }
  }

  Future<NetworkTtsResult> _networkResultFor(
    TtsServiceOptions service,
    int session,
    int index,
  ) {
    return _networkCache.putIfAbsent(index, () {
      final resolved = _resolvedNetworkChunks[index];
      if (resolved != null) return Future<NetworkTtsResult>.value(resolved);
      final synthesis = NetworkTtsService.synthesize(
        options: service,
        text: _chunks[index].text,
        cancelled: () => session != _sessionId,
      );
      // Prefetch may fail before playback awaits it, or outlive its session.
      // Keep the original future so the queue still receives failures on await.
      synthesis.ignore();
      return synthesis;
    });
  }

  Future<bool> _playNetworkResult(
    NetworkTtsResult result, {
    required int session,
    Duration seekOffset = Duration.zero,
  }) async {
    final ext = _extForMime(result.mime);
    final dir = await getTemporaryDirectory();
    final path = p.join(
      dir.path,
      'kelivo_tts_${DateTime.now().microsecondsSinceEpoch}.$ext',
    );
    final f = io.File(path);
    await f.writeAsBytes(result.bytes, flush: true);

    if (session != _sessionId) return false;
    if (_isPaused || !_backgroundSpeechAllowed) {
      _isPaused = true;
      _updatePlaybackState(status: TtsPlaybackStatus.paused);
      return false;
    }
    await _player.setSource(DeviceFileSource(path));
    try {
      await _player.setPlaybackRate(_playbackState.speed);
    } catch (_) {}
    if (seekOffset > Duration.zero) {
      try {
        await _player.seek(seekOffset);
      } catch (_) {}
    }
    if (session != _sessionId) return false;
    if (_isPaused || !_backgroundSpeechAllowed) {
      _isPaused = true;
      _updatePlaybackState(status: TtsPlaybackStatus.paused);
      return false;
    }
    await _claimSpeechAudio();
    if (session != _sessionId) return false;
    if (_isPaused || !_backgroundSpeechAllowed) {
      _isPaused = true;
      _updatePlaybackState(status: TtsPlaybackStatus.paused);
      return false;
    }
    final chunkCompleter = Completer<void>();
    _networkChunkCompleter = chunkCompleter;
    await _player.resume();
    await chunkCompleter.future;
    return true;
  }

  Future<void> _speakCurrentSystemChunk(int session) async {
    if (session != _sessionId) return;
    if (_currentChunkIndex >= _chunks.length) {
      if (_speechInputOpen) {
        _releaseSpeechAudio();
        _updatePlaybackState(
          status: _isPaused
              ? TtsPlaybackStatus.paused
              : TtsPlaybackStatus.buffering,
        );
      } else {
        _finishPlayback(status: TtsPlaybackStatus.ended);
      }
      return;
    }
    final chunk = _chunks[_currentChunkIndex];
    _currentChunkTextOffset = 0;
    _currentChunkPosition = Duration.zero;
    _updatePlaybackState(
      status: TtsPlaybackStatus.buffering,
      currentChunkIndex: _currentChunkIndex,
    );
    final ok = await _trySpeak(chunk.text, session);
    if (!ok && session == _sessionId) {
      _error = 'TTS speak failed';
      _finishPlayback(status: TtsPlaybackStatus.error, error: _error);
    }
  }

  Future<void> _restartSystemAt(
    int session,
    int chunkIndex,
    Duration offset, {
    TtsPlaybackStatus status = TtsPlaybackStatus.buffering,
  }) async {
    if (session != _sessionId || _chunks.isEmpty) return;
    _currentChunkIndex = chunkIndex.clamp(0, _chunks.length - 1).toInt();
    final chunk = _chunks[_currentChunkIndex];
    final charOffset = _charOffsetForChunkPosition(chunk, offset);
    _currentChunkTextOffset = charOffset;
    _currentChunkPosition = _estimatedPositionInChunk(chunk, charOffset);
    _updatePositionFromCurrentChunk(status: status);
    await _stopSystemTtsIgnoringCallbacks();
    if (charOffset >= chunk.text.length) {
      _advanceSystemChunkOrFinish();
      return;
    }
    final text = chunk.text.substring(charOffset);
    final ok = await _trySpeak(text, session);
    if (!ok && session == _sessionId) {
      _error = 'TTS speak failed';
      _finishPlayback(status: TtsPlaybackStatus.error, error: _error);
    }
  }

  Future<bool> _trySpeak(String text, int session) async {
    if (session != _sessionId) return true;
    if (_isPaused || !_backgroundSpeechAllowed) {
      _isPaused = true;
      _updatePlaybackState(status: TtsPlaybackStatus.paused);
      return true;
    }
    await _claimSpeechAudio();
    if (io.Platform.isIOS) {
      await _tts.autoStopSharedSession(false);
      await _tts.setIosAudioCategory(IosTextToSpeechAudioCategory.playback, [
        IosTextToSpeechAudioCategoryOptions.mixWithOthers,
      ], IosTextToSpeechAudioMode.spokenAudio);
      await _tts.setSharedInstance(true);
    }
    await _ensureBound();
    try {
      await _tts.setSpeechRate(
        TtsPlaybackSpeed.toSystemRate(_playbackState.speed),
      );
    } catch (_) {}
    if (session != _sessionId) return true;
    if (_isPaused || !_backgroundSpeechAllowed) {
      _isPaused = true;
      _updatePlaybackState(status: TtsPlaybackStatus.paused);
      return true;
    }
    dynamic res;
    try {
      res = await _tts.speak(text, focus: true);
    } catch (_) {}
    if (_speakOk(res)) return true;
    await _selectEngine();
    for (var i = 0; i < 5; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 180));
      try {
        res = await _tts.speak(text, focus: true);
      } catch (_) {}
      if (_speakOk(res)) return true;
    }
    await _recreateEngine();
    for (var i = 0; i < 5; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 200));
      try {
        res = await _tts.speak(text, focus: true);
      } catch (_) {}
      if (_speakOk(res)) return true;
    }
    return false;
  }

  bool _speakOk(dynamic res) {
    if (res == null) return false;
    if (res is int) return res == 1;
    if (res is bool) return res;
    final s = res.toString().toLowerCase();
    return s == '1' || s == 'true' || s == 'success';
  }

  void _advanceSystemChunkOrFinish() {
    if (_usingNetwork || _currentChunkIndex >= _chunks.length) return;
    if (_currentChunkIndex < _chunks.length - 1 || _speechInputOpen) {
      _currentChunkIndex += 1;
      unawaited(_speakCurrentSystemChunk(_sessionId));
      return;
    }
    _finishPlayback(status: TtsPlaybackStatus.ended);
  }

  Future<void> _seekToTarget(TtsSeekTarget target) async {
    _currentChunkIndex = target.chunkIndex;
    _currentChunkPosition = target.offsetInChunk;
    _updatePositionFromCurrentChunk();
    _wakeSpeechQueue();
    if (_usingNetwork) {
      _pendingNetworkSeekOffset = target.offsetInChunk;
      _networkSeekInterruptedChunk = _networkChunkCompleter != null;
      _completeNetworkChunk();
      try {
        await _player.stop();
      } catch (_) {}
      return;
    }
    await _restartSystemAt(
      _sessionId,
      target.chunkIndex,
      target.offsetInChunk,
      status: _isPaused ? TtsPlaybackStatus.paused : TtsPlaybackStatus.playing,
    );
  }

  void _updatePositionFromCurrentChunk({TtsPlaybackStatus? status}) {
    if (_chunks.isEmpty) return;
    final chunkDuration =
        _currentChunkDuration ??
        _estimatedChunkDuration(_chunks[_currentChunkIndex]);
    final position = _timeline.positionForChunkProgress(
      chunkIndex: _currentChunkIndex,
      chunkPosition: _currentChunkPosition,
      chunkDuration: chunkDuration,
    );
    _updatePlaybackState(
      status: status,
      position: position,
      duration: _timeline.estimatedDuration,
      currentChunkIndex: _currentChunkIndex,
    );
  }

  void _updatePlaybackState({
    TtsPlaybackStatus? status,
    Duration? position,
    Duration? duration,
    int? currentChunkIndex,
    bool clearError = false,
  }) {
    if (status == TtsPlaybackStatus.paused) _releaseSpeechWork();
    _playbackState = _playbackState.copyWith(
      status: status,
      position: position,
      duration: duration ?? _timeline.estimatedDuration,
      currentChunkIndex: currentChunkIndex,
      totalChunks: _chunks.length,
      clearError: clearError,
      usingNetwork: _usingNetwork,
    );
    notifyListeners();
  }

  Duration _estimatedPositionInChunk(TtsTextChunk chunk, int charOffset) {
    final duration = _estimatedChunkDuration(chunk);
    if (chunk.text.isEmpty) return Duration.zero;
    final ratio = charOffset.clamp(0, chunk.text.length) / chunk.text.length;
    return Duration(milliseconds: (duration.inMilliseconds * ratio).round());
  }

  Duration _estimatedChunkDuration(TtsTextChunk chunk) {
    final ms = (chunk.text.length * 200).clamp(1000, 60000).toInt();
    return Duration(milliseconds: ms);
  }

  int _charOffsetForChunkPosition(TtsTextChunk chunk, Duration position) {
    final duration = _estimatedChunkDuration(chunk);
    if (duration <= Duration.zero || chunk.text.isEmpty) return 0;
    final ratio = (position.inMilliseconds / duration.inMilliseconds).clamp(
      0.0,
      1.0,
    );
    return (chunk.text.length * ratio)
        .round()
        .clamp(0, chunk.text.length)
        .toInt();
  }

  void _finishPlayback({required TtsPlaybackStatus status, String? error}) {
    _cancelSpeechInput();
    _releaseSpeechWork();
    _isSpeaking = false;
    _isPaused = false;
    _usingNetwork = false;
    _networkSeekInterruptedChunk = false;
    _networkCache.clear();
    final position = status == TtsPlaybackStatus.ended
        ? _timeline.estimatedDuration
        : _playbackState.position;
    _playbackState = _playbackState.copyWith(
      status: status,
      position: position,
      errorMessage: error,
      usingNetwork: false,
    );
    if (_speakingCompleter != null && !_speakingCompleter!.isCompleted) {
      _speakingCompleter!.complete();
    }
    _speakingCompleter = null;
    notifyListeners();
  }

  Future<void> _stopPlaybackEngines() async {
    final connection = _realtimeSession;
    _realtimeSession = null;
    _realtimeReady = null;
    final realtime = _realtimeActive;
    _realtimeActive = false;
    _realtimeBytes.clear();
    _pcmPositionTimer?.cancel();
    if (realtime) {
      try {
        await _pcmPlayer.stop();
      } catch (_) {}
    }
    if (connection != null) {
      // Muting and the next microphone turn must not wait for a socket close.
      unawaited(connection.cancel().catchError((Object _) {}));
    }
    _completeNetworkChunk();
    try {
      await _player.release();
    } catch (_) {}
    await _stopSystemTtsIgnoringCallbacks();
  }

  void _stopInternal({
    bool updateState = false,
    bool cancelSpeechInput = true,
  }) {
    if (cancelSpeechInput) _cancelSpeechInput();
    _previewPlaying = false;
    _releaseSpeechWork();
    _chunks.clear();
    _networkCache.clear();
    _resolvedNetworkChunks.clear();
    _currentChunkIndex = 0;
    _currentChunkTextOffset = 0;
    _currentChunkPosition = Duration.zero;
    _currentChunkDuration = null;
    _pendingNetworkSeekOffset = Duration.zero;
    _networkSeekInterruptedChunk = false;
    _isSpeaking = false;
    _isPaused = false;
    _usingNetwork = false;
    _lastReplayContent = null;
    _lastReplayNetworkService = null;
    _timeline = TtsPlaybackTimeline(const <TtsTextChunk>[]);
    _playbackState = TtsPlaybackState(speed: _playbackState.speed);
    _completeNetworkChunk();
    if (_speakingCompleter != null && !_speakingCompleter!.isCompleted) {
      _speakingCompleter!.complete();
    }
    _speakingCompleter = null;
    if (updateState) notifyListeners();
  }

  void _completeNetworkChunk() {
    final completer = _networkChunkCompleter;
    if (completer != null && !completer.isCompleted) {
      completer.complete();
    }
    _networkChunkCompleter = null;
  }

  Future<void> _stopSystemTtsIgnoringCallbacks() async {
    _ignoreTtsStopCallbacks = true;
    try {
      await _tts.stop();
    } catch (_) {}
    await Future<void>.delayed(const Duration(milliseconds: 20));
    _ignoreTtsStopCallbacks = false;
  }

  static String _localeToTag(ui.Locale l) {
    final lang = l.languageCode;
    final country = l.countryCode;
    if (country != null && country.isNotEmpty) return '$lang-$country';
    return lang;
  }

  Future<void> _playAudioBytes(Uint8List bytes, {String? mime}) async {
    final session = _sessionId;
    try {
      await _player.stop();
      await Future<void>.delayed(const Duration(milliseconds: 20));
    } catch (_) {}
    try {
      final ext = _extForMime(mime);
      final dir = await getTemporaryDirectory();
      final path = p.join(
        dir.path,
        'kelivo_tts_${DateTime.now().millisecondsSinceEpoch}.$ext',
      );
      final f = io.File(path);
      await f.writeAsBytes(bytes, flush: true);
      if (session != _sessionId || !_backgroundSpeechAllowed) return;
      await _claimSpeechAudio();
      if (session != _sessionId || !_backgroundSpeechAllowed) {
        _releaseSpeechWork();
        return;
      }
      _previewPlaying = true;
      await _player.play(DeviceFileSource(path));
    } catch (e) {
      _releaseSpeechWork();
      _previewPlaying = false;
      _error = e.toString();
      _isSpeaking = false;
      notifyListeners();
    }
  }

  String _extForMime(String? mime) => ttsAudioFileExtensionForMime(mime);

  Future<(Uint8List, String)?> synthesizeAllAndCollect() async {
    final cached = _collectResolvedNetworkAudio();
    if (cached != null) return cached;

    final service = _lastReplayNetworkService;
    if (service == null || _chunks.isEmpty) return null;

    final session = _sessionId;
    for (var i = 0; i < _chunks.length; i++) {
      if (_resolvedNetworkChunks[i] != null) continue;
      final result = await _networkResultFor(service, session, i);
      if (session != _sessionId) return null;
      _resolvedNetworkChunks[i] = result;
    }
    return _collectResolvedNetworkAudio();
  }

  (Uint8List, String)? _collectResolvedNetworkAudio() {
    if (_chunks.isEmpty || _resolvedNetworkChunks.length != _chunks.length) {
      return null;
    }

    final results = <NetworkTtsResult>[];
    for (var i = 0; i < _chunks.length; i++) {
      final result = _resolvedNetworkChunks[i];
      if (result == null) return null;
      results.add(result);
    }

    final extension = _extForMime(results.first.mime);
    for (final result in results.skip(1)) {
      if (_extForMime(result.mime) != extension) {
        throw StateError('TTS audio chunks use different formats.');
      }
    }
    if (extension == 'wav') {
      return (
        combineWavAudio(results.map((result) => result.bytes).toList()),
        extension,
      );
    }
    if (results.length == 1) return (results.single.bytes, extension);
    if (extension == 'flac') {
      throw StateError('FLAC TTS chunks cannot be exported as one audio file.');
    }

    final parts = <Uint8List>[];
    var totalSize = 0;

    for (final result in results) {
      parts.add(result.bytes);
      totalSize += result.bytes.length;
    }
    if (totalSize == 0) return null;

    final output = Uint8List(totalSize);
    var offset = 0;
    for (final part in parts) {
      output.setRange(offset, offset + part.length, part);
      offset += part.length;
    }
    return (output, extension);
  }

  Future<TtsServiceOptions?> _getSelectedNetworkService() async {
    try {
      await preferences.load();
      final jsonStr = preferences.getString('tts_services_v1') ?? '';
      if (jsonStr.isEmpty) return null;
      final list = jsonDecode(jsonStr) as List;
      final selectedId = preferences.getString('tts_selected_service_id_v1');
      if (selectedId != null && selectedId.isNotEmpty) {
        for (final obj in list) {
          final map = obj is Map<String, dynamic>
              ? obj
              : Map<String, dynamic>.from(obj as Map);
          if ((map['id'] ?? '').toString() == selectedId) {
            return TtsServiceOptions.fromJson(map);
          }
        }
        return null;
      }

      // Compatibility for profiles not yet loaded by SettingsProvider.
      final legacyIndex = preferences.getInt('tts_selected_v1') ?? -1;
      if (legacyIndex < 0 || legacyIndex >= list.length) return null;
      final obj = list[legacyIndex];
      return TtsServiceOptions.fromJson(
        obj is Map<String, dynamic>
            ? obj
            : Map<String, dynamic>.from(obj as Map),
      );
    } catch (_) {
      return null;
    }
  }

  @override
  void dispose() {
    _pcmPlayer.onCallInterrupted = null;
    _pcmPlayer.onInterrupted = null;
    _cancelSpeechInput();
    _sessionId++;
    _playerCompleteSub?.cancel();
    _playerPositionSub?.cancel();
    _playerDurationSub?.cancel();
    _playerStateSub?.cancel();
    _ignoreTtsStopCallbacks = true;
    unawaited(_disposePlaybackResources());
    super.dispose();
  }

  Future<void> _disposePlaybackResources() async {
    _pcmPositionTimer?.cancel();
    try {
      await _realtimeSession?.cancel();
    } catch (_) {}
    if (_pcmPlayer.supported) {
      try {
        await _pcmPlayer.stop();
        await _pcmPlayer.setVoiceConversation(false);
      } catch (_) {}
    }
    try {
      await _tts.stop();
    } catch (_) {}
    try {
      await _player.dispose();
    } catch (_) {}
  }
}
