/// A short sound or distant speech must not take the turn from the assistant.
class VoiceBargeInGate {
  double _noise = .04;
  Duration? _started;
  Duration? _lastSample;
  Duration? _lastVoice;
  Duration _cooldownUntil = Duration.zero;

  double get energyThreshold => (_noise * 1.8 + .06).clamp(.18, .75);

  bool sample({
    required bool speech,
    required double level,
    required Duration now,
  }) {
    if (_lastSample != null &&
        now - _lastSample! > const Duration(milliseconds: 250)) {
      reset();
    }
    _lastSample = now;
    if (!level.isFinite) {
      reset();
      return false;
    }
    level = level.clamp(0, 1);
    // Learn ambience, not the foreground utterance; decay more slowly than rise.
    if (!speech) {
      _noise += (level - _noise) * (level > _noise ? .15 : .035);
    }
    if (now < _cooldownUntil) {
      reset();
      return false;
    }
    if (!speech || level < energyThreshold) {
      if (_lastVoice == null ||
          now - _lastVoice! >= const Duration(milliseconds: 180)) {
        reset();
      }
      return false;
    }
    _lastVoice = now;
    _started ??= now;
    if (now - _started! < const Duration(milliseconds: 650)) return false;
    interrupted(now);
    return true;
  }

  void interrupted(Duration now) {
    reset();
    _cooldownUntil = now + const Duration(milliseconds: 1600);
  }

  bool acceptTranscript(Duration now) {
    if (now < _cooldownUntil) return false;
    interrupted(now);
    return true;
  }

  void reset() {
    _started = null;
    _lastVoice = null;
  }
}
