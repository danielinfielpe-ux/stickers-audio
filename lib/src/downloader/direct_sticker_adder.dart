import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/painting.dart';
import 'package:image/image.dart' as img;
import 'package:stickers/src/audio/audio_service.dart';
import 'package:stickers/src/audio/sticker_options_model.dart';
import 'package:stickers/src/data/editor_data.dart';
import 'package:stickers/src/data/load_store.dart';
import 'package:stickers/src/data/sticker_pack.dart';
import 'package:stickers/src/dialogs/audio_attach_sheet.dart';
import 'package:stickers/src/downloader/social_media_models.dart';
import 'package:stickers/src/downloader/social_media_service.dart';
import 'package:stickers/src/globals.dart';
import 'package:stickers/src/util.dart';
import 'package:stickers/src/video/common.dart';
import 'package:stickers/src/video/crop_scale.dart';
import 'package:stickers/src/video/gif_transcoder.dart';

/// Adds a downloaded image, GIF, or video directly into a [StickerPack]
/// without opening the crop/edit screens, supporting Static, Animated, and Sound modes.
class DirectStickerAdder {
  static Future<void> addDirect({
    required StickerPack pack,
    required DownloadedMediaFile file,
    required TargetStickerMode mode,
    int staticFrameTimeMs = 0,
    int clipStartMs = 0,
    AttachedAudioDraft? externalAudio,
    void Function(double? progress)? onProgress,
  }) async {
    switch (mode) {
      case TargetStickerMode.staticSticker:
        await _addStatic(pack: pack, file: file, frameTimeMs: staticFrameTimeMs);
        break;
      case TargetStickerMode.animated:
        await _addAnimated(
          pack: pack,
          file: file,
          clipStartMs: clipStartMs,
          onProgress: onProgress,
        );
        break;
      case TargetStickerMode.animatedWithAudio:
        await _addAnimatedWithAudio(
          pack: pack,
          file: file,
          clipStartMs: clipStartMs,
          externalAudio: externalAudio,
          onProgress: onProgress,
        );
        break;
    }
  }

  static Future<void> _addStatic({
    required StickerPack pack,
    required DownloadedMediaFile file,
    required int frameTimeMs,
  }) async {
    final tempFiles = <String>[];
    try {
      String imagePath = file.filePath;

      if (file.isVideoContainer) {
        imagePath = await SocialMediaService.extractVideoFrame(file.filePath, timeMs: frameTimeMs);
        tempFiles.add(imagePath);
      } else if (GifTranscoder.isGifFile(file.filePath)) {
        final bytes = await File(file.filePath).readAsBytes();
        final decoded = img.decodeGif(bytes);
        if (decoded == null) {
          throw const SocialMediaException(SocialMediaErrorCode.noMediaFound, 'Could not decode GIF frame');
        }
        final firstFrame = decoded.frames.isNotEmpty ? decoded.frames.first : decoded;
        final pngBytes = img.encodePng(firstFrame);
        await Directory(mediaCacheDir).create(recursive: true);
        imagePath = '$mediaCacheDir/gif_frame_${uid()}.png';
        await File(imagePath).writeAsBytes(pngBytes, flush: true);
        tempFiles.add(imagePath);
      }

      final rawBytes = await File(imagePath).readAsBytes();
      final decodedImg = await decodeImageFromList(rawBytes);
      final rect = Rect.fromLTWH(0, 0, decodedImg.width.toDouble(), decodedImg.height.toDouble());
      decodedImg.dispose();

      final webpBytes = await cropStickerFile(rect, imagePath, 0, false);
      await addToPack(
        pack,
        webpBytes,
        editorData: EditorData(background: imagePath, layers: []),
      );
    } finally {
      await _deleteFiles(tempFiles);
    }
  }

  static Future<void> _addAnimated({
    required StickerPack pack,
    required DownloadedMediaFile file,
    int clipStartMs = 0,
    void Function(double? progress)? onProgress,
  }) async {
    final tempFiles = <String>[];
    try {
      if (GifTranscoder.isGifFile(file.filePath)) {
        final webpBytes = await GifTranscoder.transcodeToWebP(
          gifPath: file.filePath,
          onProgress: (attempt, attempts, p) {
            onProgress?.call(((attempt - 1) + p) / attempts);
          },
        );
        await Directory(mediaCacheDir).create(recursive: true);
        final bgPath = '$mediaCacheDir/gif_bg_${uid()}.webp';
        await File(bgPath).writeAsBytes(webpBytes, flush: true);
        tempFiles.add(bgPath);

        await addToPack(
          pack,
          webpBytes,
          editorData: EditorData(background: bgPath, layers: []),
        );
        return;
      }

      final trimmedMp4 = await _trimVideoForSticker(
        inputPath: file.filePath,
        startMs: clipStartMs,
        maxDurationMs: SocialMediaService.maxSilentStickerDurationMs,
        onProgress: onProgress,
      );
      tempFiles.add(trimmedMp4);

      onProgress?.call(null);
      final analysis = await AudioService.analyzeStickerOptions(
        mediaPath: trimmedMp4,
        fitMode: StickerFitMode.independiente,
        maxBytes: StickerOptionsModel.maxStickerBytes,
      );
      final option =
          analysis.auto ??
          const StickerOptionCell(
            side: 512,
            fps: 10,
            est: 0,
            estMin: 0,
            status: StickerOptionStatus.ok,
            score: 0,
          );

      final outWebp = '$mediaCacheDir/direct_opt_${uid()}.webp';
      tempFiles.add(outWebp);
      await AudioService.encodeWithOption(
        mediaPath: trimmedMp4,
        outputPath: outWebp,
        side: option.side,
        fps: option.fps,
        fitMode: StickerFitMode.independiente,
        maxBytes: StickerOptionsModel.maxStickerBytes,
        packName: pack.title,
        publisher: pack.author,
        emojis: const ['😀'],
      );

      final webpBytes = await File(outWebp).readAsBytes();
      await addToPack(
        pack,
        webpBytes,
        editorData: EditorData(background: trimmedMp4, layers: []),
      );
    } finally {
      await _deleteFiles(tempFiles);
    }
  }

  static Future<void> _addAnimatedWithAudio({
    required StickerPack pack,
    required DownloadedMediaFile file,
    int clipStartMs = 0,
    AttachedAudioDraft? externalAudio,
    void Function(double? progress)? onProgress,
  }) async {
    final tempFiles = <String>[];
    try {
      String audioSourcePath;
      int audioStartMs;
      int audioEndMs;
      int audioLeadMs;
      String audioTitle;

      if (externalAudio != null) {
        audioSourcePath = externalAudio.sourcePath;
        audioStartMs = externalAudio.startMs;
        audioEndMs = externalAudio.endMs;
        audioLeadMs = externalAudio.leadMs;
        audioTitle = externalAudio.title;
      } else {
        final probe = await AudioService.probeAudio(file.filePath);
        if (!probe.hasAudio || probe.durationMs < minSoundStickerMs) {
          throw const SocialMediaException(
            SocialMediaErrorCode.noAudio,
            'This media has no audio track',
          );
        }
        audioSourcePath = file.filePath;
        audioStartMs = clipStartMs.clamp(0, math.max(0, probe.durationMs - minSoundStickerMs));
        audioEndMs = math.min(probe.durationMs, audioStartMs + maxSoundStickerMs);
        audioLeadMs = 0;
        audioTitle = file.fileName;
      }

      onProgress?.call(null);
      final encodedAudio = await AudioService.extractAudio(
        inputPath: audioSourcePath,
        outputBase: '$mediaCacheDir/audio_${uid()}',
        startMs: audioStartMs,
        endMs: audioEndMs,
        leadMs: audioLeadMs,
        fadeMs: externalAudio != null ? 8 : 0,
      );
      tempFiles.add(encodedAudio.outputPath);

      if (GifTranscoder.isGifFile(file.filePath)) {
        final rawWebp = await GifTranscoder.transcodeToWebP(
          gifPath: file.filePath,
          onProgress: (attempt, attempts, p) {
            onProgress?.call(((attempt - 1) + p) / attempts);
          },
        );
        final rawIn = '$mediaCacheDir/gif_raw_${uid()}.webp';
        final taggedOut = '$mediaCacheDir/gif_tagged_${uid()}.webp';
        tempFiles.addAll([rawIn, taggedOut]);
        await File(rawIn).writeAsBytes(rawWebp, flush: true);

        await AudioService.retagStickerWebp(
          stickerPath: rawIn,
          outputPath: taggedOut,
          packName: pack.title,
          publisher: pack.author,
          emojis: const ['🔊'],
          soundSha256: encodedAudio.soundSha256,
        );
        final taggedBytes = await File(taggedOut).readAsBytes();
        await addToPack(
          pack,
          taggedBytes,
          editorData: EditorData(
            background: rawIn,
            layers: [],
            audioSource: encodedAudio.outputPath,
            audioTitle: audioTitle,
            audioStartMs: 0,
            audioEndMs: encodedAudio.durationMs,
          ),
          audioSource: encodedAudio.outputPath,
          audioDurationMs: encodedAudio.durationMs,
          audioWaveform: encodedAudio.waveform,
        );
        return;
      }

      final trimmedMp4 = await _trimVideoForSticker(
        inputPath: file.filePath,
        startMs: externalAudio == null ? audioStartMs : clipStartMs,
        maxDurationMs: maxSoundStickerMs,
        onProgress: onProgress,
      );
      tempFiles.add(trimmedMp4);

      onProgress?.call(null);
      final analysis = await AudioService.analyzeStickerOptions(
        mediaPath: trimmedMp4,
        fitMode: StickerFitMode.independiente,
        audioDurationMs: encodedAudio.durationMs,
        maxBytes: StickerOptionsModel.maxStickerBytes,
      );
      final option =
          analysis.auto ??
          const StickerOptionCell(
            side: 512,
            fps: 10,
            est: 0,
            estMin: 0,
            status: StickerOptionStatus.ok,
            score: 0,
          );

      final outWebp = '$mediaCacheDir/direct_sound_${uid()}.webp';
      tempFiles.add(outWebp);
      await AudioService.encodeWithOption(
        mediaPath: trimmedMp4,
        outputPath: outWebp,
        side: option.side,
        fps: option.fps,
        fitMode: StickerFitMode.independiente,
        audioDurationMs: encodedAudio.durationMs,
        maxBytes: StickerOptionsModel.maxStickerBytes,
        packName: pack.title,
        publisher: pack.author,
        emojis: const ['🔊'],
        soundSha256: encodedAudio.soundSha256,
      );

      final webpBytes = await File(outWebp).readAsBytes();
      await addToPack(
        pack,
        webpBytes,
        editorData: EditorData(
          background: trimmedMp4,
          layers: [],
          audioSource: encodedAudio.outputPath,
          audioTitle: audioTitle,
          audioStartMs: 0,
          audioEndMs: encodedAudio.durationMs,
        ),
        audioSource: encodedAudio.outputPath,
        audioDurationMs: encodedAudio.durationMs,
        audioWaveform: encodedAudio.waveform,
      );
    } finally {
      await _deleteFiles(tempFiles);
    }
  }

  static Future<String> _trimVideoForSticker({
    required String inputPath,
    int startMs = 0,
    required int maxDurationMs,
    void Function(double? progress)? onProgress,
  }) async {
    final info = await SocialMediaService.probeVideoInfo(inputPath);
    final rawDurMs = info.durationMs > 0 ? info.durationMs : 3000;
    final safeStartMs = startMs.clamp(0, math.max(0, rawDurMs - 300)).toInt();
    final safeEndMs = math
        .min(rawDurMs, safeStartMs + maxDurationMs)
        .clamp(safeStartMs + 300, math.max(300, rawDurMs))
        .toInt();

    await Directory(mediaCacheDir).create(recursive: true);
    final outputMp4 = '$mediaCacheDir/direct_trim_${uid()}.mp4';
    final service = CropAndScaleService();
    try {
      await service.start(
        inputFile: inputPath,
        outputFile: outputMp4,
        start: Duration(milliseconds: safeStartMs),
        end: Duration(milliseconds: safeEndMs),
      );
      await for (final s in service.progressStream) {
        if (s.status == Status.SUCCESS) {
          break;
        } else if (s.status == Status.FAILED) {
          throw Exception('Video transcoding failed');
        } else {
          onProgress?.call(s.progress.clamp(0.0, 1.0));
        }
      }
      return outputMp4;
    } finally {
      service.dispose();
    }
  }

  static Future<void> _deleteFiles(List<String> paths) async {
    for (final p in paths) {
      try {
        final f = File(p);
        if (await f.exists()) await f.delete();
      } catch (_) {}
    }
  }
}
