import 'dart:async';

import 'package:flutter/services.dart';

/// Maximum supported sound sticker duration (60 seconds).
const int maxSoundStickerMs = 60000;

/// Minimum supported sound sticker duration (100 ms).
const int minSoundStickerMs = 100;

/// Supported local audio file extensions (in addition to video files whose audio can be extracted).
const Set<String> supportedAudioExtensions = {
  'mp3',
  'wav',
  'ogg',
  'opus',
  'm4a',
  'aac',
  'flac',
  'mp4',
  'mov',
  'mkv',
  'webm',
  '3gp',
};

class AudioProbeResult {
  final bool hasAudio;
  final int durationMs;
  final int sampleRate;
  final int channels;
  final String? mimeType;

  const AudioProbeResult({
    required this.hasAudio,
    this.durationMs = 0,
    this.sampleRate = 0,
    this.channels = 0,
    this.mimeType,
  });

  factory AudioProbeResult.fromMap(Map<dynamic, dynamic> map) {
    return AudioProbeResult(
      hasAudio: (map['hasAudio'] as bool?) ?? false,
      durationMs: (map['durationMs'] as num?)?.toInt() ?? 0,
      sampleRate: (map['sampleRate'] as num?)?.toInt() ?? 0,
      channels: (map['channels'] as num?)?.toInt() ?? 0,
      mimeType: map['mimeType'] as String?,
    );
  }
}

class WaveformAnalysis {
  final int durationMs;
  final List<int> waveform;

  const WaveformAnalysis({
    required this.durationMs,
    required this.waveform,
  });

  factory WaveformAnalysis.fromMap(Map<dynamic, dynamic> map) {
    final raw = (map['waveform'] as List<dynamic>? ?? const []);
    return WaveformAnalysis(
      durationMs: (map['durationMs'] as num?)?.toInt() ?? 0,
      waveform: raw.map((e) => (e as num).toInt()).toList(),
    );
  }
}

class EncodedAudioResult {
  final String outputPath;
  final String mimeType;
  final String extension;
  final int durationMs;
  final List<int> waveform;
  final int sizeBytes;

  const EncodedAudioResult({
    required this.outputPath,
    required this.mimeType,
    required this.extension,
    required this.durationMs,
    required this.waveform,
    required this.sizeBytes,
  });

  factory EncodedAudioResult.fromMap(Map<dynamic, dynamic> map) {
    final raw = (map['waveform'] as List<dynamic>? ?? const []);
    return EncodedAudioResult(
      outputPath: map['outputPath'] as String,
      mimeType: map['mimeType'] as String,
      extension: map['extension'] as String,
      durationMs: (map['durationMs'] as num).toInt(),
      waveform: raw.map((e) => (e as num).toInt()).toList(),
      sizeBytes: (map['sizeBytes'] as num).toInt(),
    );
  }
}

class AudioPlaybackState {
  final bool isPlaying;
  final int positionMs;
  final int durationMs;
  final String? path;

  const AudioPlaybackState({
    this.isPlaying = false,
    this.positionMs = 0,
    this.durationMs = 0,
    this.path,
  });

  factory AudioPlaybackState.fromMap(Map<dynamic, dynamic> map) {
    return AudioPlaybackState(
      isPlaying: (map['isPlaying'] as bool?) ?? false,
      positionMs: (map['positionMs'] as num?)?.toInt() ?? 0,
      durationMs: (map['durationMs'] as num?)?.toInt() ?? 0,
      path: map['path'] as String?,
    );
  }
}

/// Bridge to the native Android AudioEngine, SoundStickerMp4Exporter, and NativeAudioPlayer.
class AudioService {
  static const _methodChannel = MethodChannel('de.loicezt.stickers/methods');
  static const _playerChannel = EventChannel('de.loicezt.stickers/audio_player');

  static Stream<AudioPlaybackState>? _playerStream;

  static Stream<AudioPlaybackState> get playerStream {
    _playerStream ??= _playerChannel.receiveBroadcastStream().map((event) {
      if (event is Map) {
        return AudioPlaybackState.fromMap(event);
      }
      return const AudioPlaybackState();
    }).asBroadcastStream();
    return _playerStream!;
  }

  static Future<AudioProbeResult> probeAudio(String path) async {
    final map = await _methodChannel.invokeMethod<Map<dynamic, dynamic>>('probeAudio', {'path': path});
    if (map == null) return const AudioProbeResult(hasAudio: false);
    return AudioProbeResult.fromMap(map);
  }

  static Future<WaveformAnalysis> analyzeWaveform(String path, {int bars = 128}) async {
    final map = await _methodChannel.invokeMethod<Map<dynamic, dynamic>>('analyzeWaveform', {
      'path': path,
      'bars': bars,
    });
    if (map == null) return WaveformAnalysis(durationMs: 0, waveform: List.filled(bars, 0));
    return WaveformAnalysis.fromMap(map);
  }

  static Future<EncodedAudioResult> extractAudio({
    required String inputPath,
    required String outputBase,
    required int startMs,
    required int endMs,
    int bitrateKbps = 32,
    int leadMs = 0,
  }) async {
    final map = await _methodChannel.invokeMethod<Map<dynamic, dynamic>>('extractAudio', {
      'inputPath': inputPath,
      'outputBase': outputBase,
      'startMs': startMs,
      'endMs': endMs,
      'bitrateKbps': bitrateKbps,
      'leadMs': leadMs,
    });
    if (map == null) {
      throw Exception('Native audio extraction returned null');
    }
    return EncodedAudioResult.fromMap(map);
  }

  static Future<String> exportSoundMp4({
    required String stickerPath,
    String? audioPath,
    required String outputPath,
    int backgroundColor = 0xFF000000,
    int? durationMs,
  }) async {
    final path = await _methodChannel.invokeMethod<String>('exportSoundMp4', {
      'stickerPath': stickerPath,
      'audioPath': audioPath,
      'outputPath': outputPath,
      'backgroundColor': backgroundColor,
      'durationMs': durationMs,
    });
    if (path == null) {
      throw Exception('MP4 export failed');
    }
    return path;
  }

  static Future<void> play(
    String path, {
    int startMs = 0,
    int? endMs,
    bool loop = false,
  }) async {
    await _methodChannel.invokeMethod<void>('audioPlay', {
      'path': path,
      'startMs': startMs,
      'endMs': endMs,
      'loop': loop,
    });
  }

  static Future<void> pause() => _methodChannel.invokeMethod<void>('audioPause');

  static Future<void> resume() => _methodChannel.invokeMethod<void>('audioResume');

  static Future<void> seek(int positionMs) => _methodChannel.invokeMethod<void>('audioSeek', {'positionMs': positionMs});

  static Future<void> stop() => _methodChannel.invokeMethod<void>('audioStop');

  static Future<String> prepareBridgeWebp({
    required String sourcePath,
    required String outputPath,
    required int durationMs,
  }) async {
    final res = await _methodChannel.invokeMethod<String>('prepareBridgeWebp', {
      'sourcePath': sourcePath,
      'outputPath': outputPath,
      'durationMs': durationMs,
    });
    return res ?? sourcePath;
  }
}
