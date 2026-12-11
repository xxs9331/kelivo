import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;

import 'sherpa_asr_service.dart';

abstract interface class PhoneVoiceDetector {
  bool accept(Uint8List pcm16);
  void dispose();
}

/// Silero operates locally on echo-reduced microphone samples, never on TTS.
class SileroPhoneVoiceDetector implements PhoneVoiceDetector {
  SileroPhoneVoiceDetector._(this._vad, int sampleRate)
    : _resampler = PhoneVadResampler(sampleRate);

  final sherpa.VoiceActivityDetector _vad;
  final PhoneVadResampler _resampler;

  static Future<PhoneVoiceDetector> create(int sampleRate) async {
    final data = await rootBundle.load('assets/voice/silero_vad.onnx');
    final bytes = data.buffer.asUint8List(
      data.offsetInBytes,
      data.lengthInBytes,
    );
    final digest = sha256.convert(bytes).toString();
    final directory = await getApplicationSupportDirectory();
    final model = File('${directory.path}/voice/silero-$digest.onnx');
    if (!await model.exists() ||
        sha256.convert(await model.readAsBytes()).toString() != digest) {
      await model.parent.create(recursive: true);
      final staging = File('${model.path}.part');
      await staging.writeAsBytes(bytes, flush: true);
      await staging.rename(model.path);
    }
    return fromModel(model.path, sampleRate: sampleRate);
  }

  static SileroPhoneVoiceDetector fromModel(
    String path, {
    required int sampleRate,
  }) {
    if (sampleRate <= 0) throw ArgumentError.value(sampleRate);
    sherpa.initBindings();
    return SileroPhoneVoiceDetector._(
      sherpa.VoiceActivityDetector(
        config: sherpa.VadModelConfig(
          sileroVad: sherpa.SileroVadModelConfig(
            model: path,
            threshold: 0.6,
            minSpeechDuration: 0.25,
            minSilenceDuration: 0.15,
            maxSpeechDuration: 60,
          ),
          numThreads: 1,
          debug: false,
        ),
        bufferSizeInSeconds: 65,
      ),
      sampleRate,
    );
  }

  @override
  bool accept(Uint8List pcm16) {
    _vad.acceptWaveform(
      _resampler.accept(SherpaAsrService.pcm16ToFloat32(pcm16)),
    );
    final detected = _vad.isDetected();
    // Completed segments are not used here; only the current activity matters.
    while (!_vad.isEmpty()) {
      _vad.pop();
    }
    return detected;
  }

  @override
  void dispose() => _vad.free();
}

/// Keep interpolation phase across packets so 8/16/24 kHz ASR stays unchanged.
class PhoneVadResampler {
  PhoneVadResampler(int inputSampleRate) : _step = inputSampleRate / 16000 {
    if (inputSampleRate <= 0) throw ArgumentError.value(inputSampleRate);
  }
  final double _step;
  int _inputIndex = 0;
  double _nextOutput = 0;
  double _previous = 0;

  Float32List accept(Float32List samples) {
    final output = <double>[];
    for (final sample in samples) {
      if (_inputIndex == 0) _previous = sample;
      while (_nextOutput <= _inputIndex) {
        final fraction = (_nextOutput - (_inputIndex - 1)).clamp(0.0, 1.0);
        output.add(_previous + (sample - _previous) * fraction);
        _nextOutput += _step;
      }
      _previous = sample;
      _inputIndex++;
    }
    return Float32List.fromList(output);
  }
}
