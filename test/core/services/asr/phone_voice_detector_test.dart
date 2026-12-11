import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:Kelivo/core/services/asr/phone_voice_detector.dart';
import 'package:Kelivo/core/services/asr/asr_audio_capture.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:record/record.dart';
import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;

void main() {
  for (final rate in [8000, 16000, 22050, 24000, 48000]) {
    test(
      'streaming VAD resampling at $rate Hz preserves packet boundaries',
      () {
        final samples = Float32List.fromList(
          List.generate(rate, (i) => sin(i * .1)),
        );
        final whole = PhoneVadResampler(rate).accept(samples);
        final streaming = PhoneVadResampler(rate);
        final parts = <double>[];
        for (var offset = 0; offset < samples.length; offset += 127) {
          parts.addAll(
            streaming.accept(
              Float32List.sublistView(
                samples,
                offset,
                min(offset + 127, samples.length),
              ),
            ),
          );
        }
        expect(parts, whole);
        expect(whole.length, closeTo(16000, 2));
      },
    );
  }

  test(
    'echo processing applies to call capture and leaves ordinary recording raw',
    () async {
      for (final phone in [false, true]) {
        final recorder = _Recorder();
        final capture = RecordAsrAudioCapture(
          recorder: recorder,
          voiceProcessing: phone,
        );
        await capture.start(sampleRate: 16000);
        expect(recorder.config!.echoCancel, phone);
        expect(recorder.config!.noiseSuppress, phone);
        expect(recorder.config!.autoGain, isFalse);
        expect(recorder.config!.androidConfig.manageBluetooth, !phone);
        expect(
          recorder.config!.audioInterruption,
          phone ? AudioInterruptionMode.none : AudioInterruptionMode.pause,
        );
        await capture.dispose();
      }
    },
  );

  test('bundled native VAD rejects silence and detects real spoken audio', () {
    final detector = SileroPhoneVoiceDetector.fromModel(
      'assets/voice/silero_vad.onnx',
      sampleRate: 16000,
    );
    var silenceDetected = false;
    for (var i = 0; i < 100; i++) {
      silenceDetected |= detector.accept(Uint8List(1024));
    }
    expect(silenceDetected, isFalse);
    detector.dispose();
    const fixture = String.fromEnvironment('KELIVO_VAD_SPEECH_FIXTURE');
    expect(File(fixture).existsSync(), isTrue);
    final wave = sherpa.readWave(fixture);
    final speech = SileroPhoneVoiceDetector.fromModel(
      'assets/voice/silero_vad.onnx',
      sampleRate: wave.sampleRate,
    );
    var speechDetected = false;
    final data = ByteData(wave.samples.length * 2);
    for (var i = 0; i < wave.samples.length; i++) {
      data.setInt16(
        i * 2,
        (wave.samples[i] * 32767).round().clamp(-32768, 32767),
        Endian.little,
      );
    }
    final pcm = data.buffer.asUint8List();
    for (var offset = 0; offset < pcm.length; offset += 4096) {
      speechDetected |= speech.accept(
        Uint8List.sublistView(pcm, offset, min(offset + 4096, pcm.length)),
      );
    }
    speech.dispose();
    expect(speechDetected, isTrue);
  }, skip: !const bool.fromEnvironment('KELIVO_NATIVE_VAD_CHECK'));
}

class _Recorder extends Fake implements AudioRecorder {
  RecordConfig? config;
  @override
  Future<Stream<Uint8List>> startStream(RecordConfig config) async {
    this.config = config;
    return const Stream.empty();
  }

  @override
  Future<void> cancel() async {}
  @override
  Future<void> dispose() async {}
}
