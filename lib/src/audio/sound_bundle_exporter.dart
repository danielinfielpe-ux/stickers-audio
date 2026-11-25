import 'dart:convert';
import 'dart:io';

import 'package:flutter_archive/flutter_archive.dart';
import 'package:stickers/src/audio/audio_service.dart';
import 'package:stickers/src/data/sticker.dart';
import 'package:stickers/src/data/storage.dart';
import 'package:stickers/src/util.dart';

/// Creates a StikSound / sound-sticker-bot compatible `.zip` bundle containing:
/// - `sticker.webp` (512x512 WebP sticker)
/// - `sound.ogg` (Ogg/Opus 48 kHz mono) or `sound.m4a` fallback
/// - `manifest.json` with duration, encoding metadata, 64-bar waveform, and `whatsapp_native: false`
class SoundBundleExporter {
  static Future<File> createBundle({
    required Sticker sticker,
    required Directory exportDir,
    required String baseNameWithoutExt,
  }) async {
    final stageDir = Directory('${exportDir.path}/bundle_${uid()}');
    await stageDir.create(recursive: true);
    try {
      final stickerFile = File(sticker.source);
      if (!await stickerFile.exists()) {
        throw FileSystemException('Sticker file not found', sticker.source);
      }
      await stickerFile.copy('${stageDir.path}/sticker.webp');

      String? audioFileName;
      String? audioContainer;
      String? audioCodec;
      if (sticker.audioSource != null && await File(sticker.audioSource!).exists()) {
        final ext = extensionOf(sticker.audioSource!).toLowerCase();
        audioFileName = ext == 'ogg' ? 'sound.ogg' : 'sound.$ext';
        audioContainer = ext == 'ogg' ? 'ogg' : 'mp4';
        audioCodec = ext == 'ogg' ? 'opus' : 'aac';
        await File(sticker.audioSource!).copy('${stageDir.path}/$audioFileName');
      }

      final manifest = <String, dynamic>{
        'schema_version': '1.0',
        'bundle': {
          'kind': 'sound-bundle',
          'created_at': DateTime.now().toUtc().toIso8601String(),
          'files': {
            'sticker': 'sticker.webp',
            if (audioFileName != null) 'audio': audioFileName,
          },
          if (audioFileName != null)
            'audio_encoding': {
              'container': audioContainer,
              'codec': audioCodec,
              'channels': 1,
              'sample_rate': 48000,
              'bitrate_bps': audioCodec == 'opus' ? 32000 : 64000,
              'duration_ms': sticker.audioDurationMs ?? 0,
            },
          if (sticker.audioWaveform != null) 'waveform': sticker.audioWaveform,
          'emojis': sticker.emojis,
          'limits': {
            'sticker_px': 512,
            'max_animated_bytes': 512000,
            'max_audio_ms': maxSoundStickerMs,
          },
          'whatsapp_native': false,
        },
      };

      await File('${stageDir.path}/manifest.json').writeAsString(
        const JsonEncoder.withIndent('  ').convert(manifest),
        flush: true,
      );

      final zipFile = File('${exportDir.path}/$baseNameWithoutExt.zip');
      await ZipFile.createFromDirectory(sourceDir: stageDir, zipFile: zipFile);
      return zipFile;
    } finally {
      try {
        await stageDir.delete(recursive: true);
      } catch (_) {}
    }
  }
}
