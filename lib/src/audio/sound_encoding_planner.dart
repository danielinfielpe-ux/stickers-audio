/// Adaptive WebP animated sticker encoder planner inspired by `whatsapp-sound-sticker-bot`.
///
/// Balances frame rate vs. libwebp quality to keep animated stickers (including long
/// sound stickers up to 60 seconds) within WhatsApp's 500 KB limit while preserving
/// crisp frames.
class StickerEncodeSetting {
  final int fps;
  final int quality;

  const StickerEncodeSetting({required this.fps, required this.quality});

  @override
  bool operator ==(Object other) =>
      other is StickerEncodeSetting && other.fps == fps && other.quality == quality;

  @override
  int get hashCode => Object.hash(fps, quality);

  @override
  String toString() => 'StickerEncodeSetting(fps: $fps, quality: $quality)';
}

class SoundEncodingPlanner {
  /// WhatsApp animated sticker limit in bytes (strict 500 KB).
  static const int maxStickerBytes = 500 * 1000;

  /// Upper frame count budget so long clips stay smooth and fit within 500 KB.
  static const int maxFrames = 250;

  /// Frame rates considered from smoothest to lightest (extended down to 2 fps for 60s clips).
  static const List<int> fpsLadder = [24, 15, 12, 10, 8, 6, 5, 4, 3, 2];

  /// libwebp quality levels from crispest to smallest.
  static const List<int> qualityLadder = [100, 90, 85, 75, 60, 45, 30, 20, 12, 6, 2];

  /// Minimum quality floors preferred before dropping frame rate further.
  static const List<int> qualityFloors = [30, 12];

  /// Picks a smart initial `(fps, quality)` for a clip of [durationSeconds].
  ///
  /// Short clips (<= 6s) start fast at high FPS & quality; longer clips (up to 60s)
  /// immediately pick an FPS that keeps `fps * duration <= maxFrames` so they don't
  /// waste attempts encoding 1400 frames at 24 fps.
  static StickerEncodeSetting initialSetting(double durationSeconds) {
    final safeDuration = durationSeconds <= 0 ? 1.0 : durationSeconds;
    if (safeDuration <= 6.0) {
      return const StickerEncodeSetting(fps: 24, quality: 60);
    }

    // Pick highest FPS where total frame count <= maxFrames (capped at 15 fps for >6s)
    final allowedFps = fpsLadder.where((f) => f <= 15 && f * safeDuration <= maxFrames).toList();
    final fps = allowedFps.isNotEmpty ? allowedFps.first : fpsLadder.last;

    // Choose realistic starting quality based on target bytes per frame (~475 KB budget)
    final estimatedFrames = (fps * safeDuration).clamp(1.0, maxFrames.toDouble());
    final bytesPerFrameBudget = (maxStickerBytes * 0.95) / estimatedFrames;
    final int quality;
    if (bytesPerFrameBudget >= 6000) {
      quality = 60;
    } else if (bytesPerFrameBudget >= 3500) {
      quality = 45;
    } else if (bytesPerFrameBudget >= 2200) {
      quality = 30;
    } else if (bytesPerFrameBudget >= 1500) {
      quality = 20;
    } else {
      quality = 12;
    }
    return StickerEncodeSetting(fps: fps, quality: quality);
  }

  /// Given a failed attempt that produced [actualBytes] (> [maxStickerBytes]),
  /// picks the next lighter `(fps, quality)` setting, or returns `null` when
  /// nothing lighter remains.
  static StickerEncodeSetting? nextLighterSetting(
    StickerEncodeSetting current, {
    required int actualBytes,
    required double durationSeconds,
    int budgetBytes = maxStickerBytes,
  }) {
    final ratio = actualBytes / budgetBytes;

    // If vastly oversized (> 1.4x limit), drop FPS directly proportional to overshoot when possible
    if (ratio > 1.4) {
      final targetFps = (current.fps / (ratio * 0.85)).floor();
      final lowerFps = fpsLadder.cast<int?>().firstWhere(
            (f) => f! < current.fps && f <= targetFps,
            orElse: () => fpsLadder.cast<int?>().firstWhere(
                  (f) => f! < current.fps,
                  orElse: () => null,
                ),
          );
      final lowerQ = qualityLadder.cast<int?>().firstWhere(
            (q) => q! < current.quality,
            orElse: () => null,
          );
      if (lowerFps != null) {
        return StickerEncodeSetting(
          fps: lowerFps,
          quality: lowerQ != null && current.quality > 30 ? lowerQ : current.quality,
        );
      }
    }

    // Standard step-down ladder matching whatsapp-sound-sticker-bot's lighterSetting():
    // lower quality while > 12, then lower fps, then squeeze quality to bottom.
    final lowerQuality = qualityLadder.cast<int?>().firstWhere(
          (q) => q! < current.quality,
          orElse: () => null,
        );
    final lowerFps = fpsLadder.cast<int?>().firstWhere(
          (f) => f! < current.fps,
          orElse: () => null,
        );

    if (lowerQuality != null && current.quality > 12) {
      return StickerEncodeSetting(fps: current.fps, quality: lowerQuality);
    }
    if (lowerFps != null) {
      return StickerEncodeSetting(fps: lowerFps, quality: current.quality);
    }
    if (lowerQuality != null) {
      return StickerEncodeSetting(fps: current.fps, quality: lowerQuality);
    }
    return null;
  }

  /// Pure planner from measured per-frame byte costs (mirrors `planEncoding` in `sticker.js`).
  static StickerEncodeSetting planFromCosts({
    required double durationSeconds,
    required Map<int, double> bytesPerFrame,
    int budgetBytes = (maxStickerBytes * 95) ~/ 100,
  }) {
    final safeDuration = durationSeconds <= 0 ? 1.0 : durationSeconds;
    final allowedFps = fpsLadder.where((f) => f * safeDuration <= maxFrames).toList();
    final fpsOptions = allowedFps.isNotEmpty ? allowedFps : [fpsLadder.last];
    final qualities = qualityLadder.where((q) => bytesPerFrame[q]?.isFinite == true).toList();

    int predict(int fps, int quality) => ((bytesPerFrame[quality] ?? double.infinity) * fps * safeDuration).round();

    for (final floor in qualityFloors) {
      for (final fps in fpsOptions) {
        for (final quality in qualities) {
          if (quality < floor) break;
          if (predict(fps, quality) <= budgetBytes) {
            return StickerEncodeSetting(fps: fps, quality: quality);
          }
        }
      }
    }

    final lowestFps = fpsOptions.last;
    for (final quality in qualities) {
      if (predict(lowestFps, quality) <= budgetBytes) {
        return StickerEncodeSetting(fps: lowestFps, quality: quality);
      }
    }
    final lowestQuality = qualities.isNotEmpty ? qualities.last : qualityLadder.last;
    return StickerEncodeSetting(fps: lowestFps, quality: lowestQuality);
  }
}
