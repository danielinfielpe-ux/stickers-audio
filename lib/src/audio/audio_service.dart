import 'dart:async';

import 'package:flutter/services.dart';
import 'package:stickers/src/audio/sticker_options_model.dart';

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
  final String? soundSha256;
  final int channels;
  final int bitrateKbps;

  const EncodedAudioResult({
    required this.outputPath,
    required this.mimeType,
    required this.extension,
    required this.durationMs,
    required this.waveform,
    required this.sizeBytes,
    this.soundSha256,
    this.channels = 1,
    this.bitrateKbps = 32,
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
      soundSha256: map['soundSha256'] as String?,
      channels: (map['channels'] as num?)?.toInt() ?? 1,
      bitrateKbps: (map['bitrateKbps'] as num?)?.toInt() ?? 32,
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

class WaNativeStatus {
  final String state;
  final bool loggedIn;
  final bool connected;
  final String? jid;
  final String? phone;
  final String? pairingCode;
  final String? lastError;

  const WaNativeStatus({
    this.state = 'disconnected',
    this.loggedIn = false,
    this.connected = false,
    this.jid,
    this.phone,
    this.pairingCode,
    this.lastError,
  });

  factory WaNativeStatus.fromMap(Map<dynamic, dynamic> map) {
    return WaNativeStatus(
      state: (map['state'] as String?) ?? 'disconnected',
      loggedIn: (map['loggedIn'] as bool?) ?? false,
      connected: (map['connected'] as bool?) ?? false,
      jid: map['jid'] as String?,
      phone: map['phone'] as String?,
      pairingCode: map['pairingCode'] as String?,
      lastError: map['lastError'] as String?,
    );
  }
}

/// Bridge to the native Android AudioEngine, StickerOptionsAnalyzer, SoundStickerMp4Exporter,
/// NativeAudioPlayer, and integrated WhatsAppWebSenderActivity.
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
    bool stereo = false,
    int fadeMs = 0,
    double gain = 1.0,
  }) async {
    final map = await _methodChannel.invokeMethod<Map<dynamic, dynamic>>('extractAudio', {
      'inputPath': inputPath,
      'outputBase': outputBase,
      'startMs': startMs,
      'endMs': endMs,
      'bitrateKbps': bitrateKbps,
      'leadMs': leadMs,
      'stereo': stereo,
      'fadeMs': fadeMs,
      'gain': gain,
    });
    if (map == null) {
      throw Exception('Native audio extraction returned null');
    }
    return EncodedAudioResult.fromMap(map);
  }

  static Future<StickerOptionsAnalysis> analyzeStickerOptions({
    required String mediaPath,
    String? overlayPath,
    StickerFitMode fitMode = StickerFitMode.independiente,
    int? audioDurationMs,
    int maxBytes = StickerOptionsModel.maxStickerBytes,
  }) async {
    final map = await _methodChannel.invokeMethod<Map<dynamic, dynamic>>('analyzeStickerOptions', {
      'mediaPath': mediaPath,
      'overlayPath': overlayPath,
      'fitMode': fitMode.wireValue,
      'audioDurationMs': audioDurationMs,
      'maxBytes': maxBytes,
    });
    if (map == null) {
      throw Exception('Options analysis returned null');
    }
    return StickerOptionsAnalysis.fromMap(map);
  }

  static Future<Map<dynamic, dynamic>> encodeWithOption({
    required String mediaPath,
    String? overlayPath,
    required String outputPath,
    required int side,
    required int fps,
    StickerFitMode fitMode = StickerFitMode.independiente,
    int? audioDurationMs,
    int syncMs = 0,
    int maxBytes = StickerOptionsModel.maxStickerBytes,
    String packName = '',
    String publisher = '',
    List<String> emojis = const ['🔊'],
    String? soundSha256,
    double cornerRoundness = 0,
    int? initialQuality,
    int minimumQuality = 2,
    bool highQuality = false,
  }) async {
    final map = await _methodChannel.invokeMethod<Map<dynamic, dynamic>>('encodeWithOption', {
      'mediaPath': mediaPath,
      'overlayPath': overlayPath,
      'outputPath': outputPath,
      'side': side,
      'fps': fps,
      'fitMode': fitMode.wireValue,
      'audioDurationMs': audioDurationMs,
      'syncMs': syncMs,
      'maxBytes': maxBytes,
      'packName': packName,
      'publisher': publisher,
      'emojis': emojis,
      'soundSha256': soundSha256,
      'cornerRoundness': cornerRoundness,
      'initialQuality': initialQuality,
      'minimumQuality': minimumQuality,
      'highQuality': highQuality,
    });
    if (map == null) {
      throw Exception('Option encoding returned null');
    }
    return map;
  }

  static Future<String> retagStickerWebp({
    required String stickerPath,
    required String outputPath,
    String packName = '',
    String publisher = '',
    List<String> emojis = const ['🔊'],
    String? soundSha256,
    bool forceAnimatedForSound = false,
    int durationMs = 3000,
  }) async {
    final res = await _methodChannel.invokeMethod<String>('retagStickerWebp', {
      'stickerPath': stickerPath,
      'outputPath': outputPath,
      'packName': packName,
      'publisher': publisher,
      'emojis': emojis,
      'soundSha256': soundSha256,
      'forceAnimatedForSound': forceAnimatedForSound,
      'durationMs': durationMs,
    });
    if (res == null) throw Exception('Retag WebP failed');
    return res;
  }

  static Future<void> openWhatsAppWebSender({
    required String stickerPath,
    required String audioPath,
    required int audioDurationMs,
    String packName = '',
    String publisher = '',
    List<String> emojis = const ['🔊'],
  }) async {
    await _methodChannel.invokeMethod<void>('openWhatsAppWebSender', {
      'stickerPath': stickerPath,
      'audioPath': audioPath,
      'audioDurationMs': audioDurationMs,
      'packName': packName,
      'publisher': publisher,
      'emojis': emojis,
    });
  }

  static Future<WaNativeStatus> waNativeStatus() async {
    final map = await _methodChannel.invokeMethod<Map<dynamic, dynamic>>('waNativeStatus');
    if (map == null) return const WaNativeStatus();
    return WaNativeStatus.fromMap(map);
  }

  static Future<String> waNativePairPhone(String phone) async {
    final map = await _methodChannel.invokeMethod<Map<dynamic, dynamic>>('waNativePairPhone', {
      'phone': phone,
    });
    if (map == null) throw Exception('Empty pairing response');
    if (map['ok'] != true) {
      throw Exception((map['error'] as String?) ?? 'Pairing failed');
    }
    return (map['code'] as String?) ?? '';
  }

  static Future<Map<dynamic, dynamic>> waNativeSendSoundSticker({
    required String stickerPath,
    required String audioPath,
    required int audioDurationMs,
    List<int>? waveform,
    String packName = '',
    String publisher = '',
    List<String> emojis = const ['🔊'],
    String targetPhone = '',
  }) async {
    final map = await _methodChannel.invokeMethod<Map<dynamic, dynamic>>('waNativeSendSoundSticker', {
      'stickerPath': stickerPath,
      'audioPath': audioPath,
      'audioDurationMs': audioDurationMs,
      'waveform': waveform,
      'packName': packName,
      'publisher': publisher,
      'emojis': emojis,
      'targetPhone': targetPhone,
    });
    if (map == null) throw Exception('Empty send response');
    if (map['ok'] != true) {
      throw Exception((map['error'] as String?) ?? 'Send failed');
    }
    return map;
  }

  static Future<Map<dynamic, dynamic>> waNativeSendPlainSticker({
    required String stickerPath,
    String packName = '',
    String publisher = '',
    List<String> emojis = const ['😀'],
    String targetPhone = '',
  }) async {
    final map = await _methodChannel.invokeMethod<Map<dynamic, dynamic>>('waNativeSendPlainSticker', {
      'stickerPath': stickerPath,
      'packName': packName,
      'publisher': publisher,
      'emojis': emojis,
      'targetPhone': targetPhone,
    });
    if (map == null) throw Exception('Empty send response');
    if (map['ok'] != true) {
      throw Exception((map['error'] as String?) ?? 'Send failed');
    }
    return map;
  }

  static Future<void> waNativeLogout() async {
    await _methodChannel.invokeMethod<Map<dynamic, dynamic>>('waNativeLogout');
  }

  static Future<bool> openWhatsAppApp() async {
    final ok = await _methodChannel.invokeMethod<bool>('openWhatsAppApp');
    return ok ?? false;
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
}
