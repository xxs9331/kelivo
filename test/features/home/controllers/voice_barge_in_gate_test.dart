import 'package:flutter_test/flutter_test.dart';
import 'package:Kelivo/features/home/controllers/voice_barge_in_gate.dart';

void main() {
  test('requires sustained loud speech and respects cooldown', () {
    final gate = VoiceBargeInGate();
    bool sample(int ms, {bool speech = true, double level = .5}) => gate.sample(
      speech: speech,
      level: level,
      now: Duration(milliseconds: ms),
    );
    for (var ms = 0; ms <= 360; ms += 60) {
      expect(sample(ms), isFalse);
    }
    for (var ms = 420; ms <= 540; ms += 60) {
      expect(sample(ms, speech: false, level: .01), isFalse);
    }
    for (var ms = 600; ms <= 1200; ms += 60) {
      expect(sample(ms), isFalse);
    }
    expect(sample(1260), isTrue);
    for (var ms = 1320; ms < 3540; ms += 60) {
      expect(sample(ms), isFalse);
    }
    expect(sample(3540), isTrue);
  });
  test('short gaps between syllables do not erase sustained speech', () {
    final gate = VoiceBargeInGate();
    for (var ms = 0; ms <= 600; ms += 60) {
      expect(
        gate.sample(
          speech: ms != 300,
          level: ms == 300 ? .01 : .5,
          now: Duration(milliseconds: ms),
        ),
        isFalse,
      );
    }
    expect(
      gate.sample(
        speech: true,
        level: .5,
        now: const Duration(milliseconds: 660),
      ),
      isTrue,
    );
  });
  test('recognized speech respects the same interruption cooldown', () {
    final gate = VoiceBargeInGate();
    expect(gate.acceptTranscript(Duration.zero), isTrue);
    expect(gate.acceptTranscript(const Duration(milliseconds: 1500)), isFalse);
    expect(gate.acceptTranscript(const Duration(milliseconds: 1600)), isTrue);
  });
  test('distant speech and isolated sounds do not interrupt', () {
    final gate = VoiceBargeInGate();
    for (var ms = 0; ms < 4000; ms += 60) {
      expect(
        gate.sample(
          speech: ms % 180 != 0,
          level: .1,
          now: Duration(milliseconds: ms),
        ),
        isFalse,
      );
    }
    for (var ms = 4000; ms < 5000; ms += 60) {
      expect(
        gate.sample(speech: false, level: .9, now: Duration(milliseconds: ms)),
        isFalse,
      );
    }
  });
  test('threshold rises with ambience and falls when quiet', () {
    final gate = VoiceBargeInGate();
    final baseline = gate.energyThreshold;
    for (var ms = 0; ms < 3000; ms += 60) {
      gate.sample(speech: false, level: .3, now: Duration(milliseconds: ms));
    }
    expect(gate.energyThreshold, greaterThan(baseline));
    for (var ms = 3000; ms < 10000; ms += 60) {
      gate.sample(speech: false, level: .01, now: Duration(milliseconds: ms));
    }
    expect(gate.energyThreshold, closeTo(baseline, .01));
  });
  test('stale frames and invalid levels cannot count as continuous speech', () {
    final gate = VoiceBargeInGate();
    expect(gate.sample(speech: true, level: .5, now: Duration.zero), isFalse);
    expect(
      gate.sample(speech: true, level: .5, now: const Duration(seconds: 1)),
      isFalse,
    );
    expect(
      gate.sample(
        speech: true,
        level: double.nan,
        now: const Duration(milliseconds: 1060),
      ),
      isFalse,
    );
    expect(
      gate.sample(
        speech: true,
        level: .5,
        now: const Duration(milliseconds: 1120),
      ),
      isFalse,
    );
  });
}
