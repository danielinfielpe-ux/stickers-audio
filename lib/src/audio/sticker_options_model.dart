import 'dart:math' as math;

enum StickerOptionStatus {
  ok,
  baja,
  no,
  fuera;

  static StickerOptionStatus fromString(String? value) {
    switch (value) {
      case 'ok':
        return StickerOptionStatus.ok;
      case 'baja':
        return StickerOptionStatus.baja;
      case 'no':
        return StickerOptionStatus.no;
      default:
        return StickerOptionStatus.fuera;
    }
  }
}

enum StickerFitMode {
  independiente('independiente'),
  repetir('repetir'),
  congelar('congelar');

  final String wireValue;
  const StickerFitMode(this.wireValue);
}

class StickerOptionCell {
  final int side;
  final int fps;
  final int est;
  final int estMin;
  final StickerOptionStatus status;
  final double score;

  const StickerOptionCell({
    required this.side,
    required this.fps,
    required this.est,
    required this.estMin,
    required this.status,
    required this.score,
  });

  bool get selectable => status == StickerOptionStatus.ok || status == StickerOptionStatus.baja;

  factory StickerOptionCell.fromMap(Map<dynamic, dynamic> map) {
    return StickerOptionCell(
      side: (map['side'] as num).toInt(),
      fps: (map['fps'] as num).toInt(),
      est: (map['est'] as num?)?.toInt() ?? 0,
      estMin: (map['estMin'] as num?)?.toInt() ?? 0,
      status: StickerOptionStatus.fromString(map['estado'] as String?),
      score: (map['score'] as num?)?.toDouble() ?? 0.0,
    );
  }
}

class StickerOptionsAnalysis {
  final int durationMs;
  final int captureFps;
  final int elapsedMs;
  final List<StickerOptionCell> cells;
  final StickerOptionCell? auto;

  const StickerOptionsAnalysis({
    required this.durationMs,
    required this.captureFps,
    required this.elapsedMs,
    required this.cells,
    required this.auto,
  });

  StickerOptionCell? cellAt(int side, int fps) {
    for (final c in cells) {
      if (c.side == side && c.fps == fps) return c;
    }
    return null;
  }

  factory StickerOptionsAnalysis.fromMap(Map<dynamic, dynamic> map) {
    final rawCells = (map['cells'] as List<dynamic>? ?? const []);
    final cells = rawCells
        .whereType<Map<dynamic, dynamic>>()
        .map(StickerOptionCell.fromMap)
        .toList();
    final autoMap = map['auto'] as Map<dynamic, dynamic>?;
    return StickerOptionsAnalysis(
      durationMs: (map['durationMs'] as num?)?.toInt() ?? 0,
      captureFps: (map['captureFps'] as num?)?.toInt() ?? 15,
      elapsedMs: (map['elapsedMs'] as num?)?.toInt() ?? 0,
      cells: cells,
      auto: autoMap == null ? StickerOptionsModel.pickRecommended(cells) : StickerOptionCell.fromMap(autoMap),
    );
  }
}

class AudioBitratePlan {
  final int bitrateBps;
  final int estimatedBytes;
  final bool fits;
  final int maxMinutes;

  const AudioBitratePlan({
    required this.bitrateBps,
    required this.estimatedBytes,
    required this.fits,
    required this.maxMinutes,
  });
}

/// Pure Dart mirror of `WA-audio-stickers/extension/src/convert.js` scoring & planning rules.
class StickerOptionsModel {
  static const int maxStickerBytes = 1000000;
  static const int safeBytes = 900000;
  static const int maxAudioBytes = 1000000;
  static const int maxRecFps = 25;

  static const List<int> sides = [512, 448, 384, 320, 256, 224, 192, 160, 128, 96, 64];
  static const List<int> fpsList = [30, 25, 20, 15, 12, 10, 8, 6, 5];

  static const Map<int, double> fpsScore = {
    30: 101.0,
    25: 100.5,
    20: 100.0,
    15: 80.0,
    12: 55.0,
    10: 40.0,
    8: 25.0,
    6: 12.0,
    5: 5.0,
  };

  static double score(int side, int fps) {
    final base = (fpsScore[fps] ?? 0.0) + (40.0 * side) / 512.0;
    final penalty = side < 192 ? (192 - side) / 3.0 : 0.0;
    return base - penalty;
  }

  static int captureFpsFor(double durSec) {
    if (durSec <= 10.0) return 30;
    if (durSec <= 20.0) return 25;
    if (durSec <= 40.0) return 20;
    if (durSec <= 80.0) return 15;
    return 12;
  }

  /// Picks the recommended (`★`) cell: prefers `ok` <= 25 fps, then `baja` <= 25 fps,
  /// then any `ok`, then any `baja` sorted by [score] descending.
  static StickerOptionCell? pickRecommended(List<StickerOptionCell> cells) {
    StickerOptionCell? pick(StickerOptionStatus st, {int maxFps = 999}) {
      final matches = cells.where((c) => c.status == st && c.fps <= maxFps).toList()
        ..sort((a, b) => b.score.compareTo(a.score));
      return matches.isEmpty ? null : matches.first;
    }

    return pick(StickerOptionStatus.ok, maxFps: maxRecFps) ??
        pick(StickerOptionStatus.baja, maxFps: maxRecFps) ??
        pick(StickerOptionStatus.ok) ??
        pick(StickerOptionStatus.baja);
  }

  static AudioBitratePlan audioPlan(double durSec, {int channels = 1}) {
    final safeDur = math.max(0.1, durSec);
    final minBr = channels == 2 ? 24000 : 12000;
    final maxBr = channels == 2 ? 64000 : 32000;
    final rawBr = ((0.9 * maxAudioBytes * 8) / safeDur).floor();
    final bitrate = rawBr.clamp(minBr, maxBr).toInt();
    final bytes = ((bitrate / 8.0) * safeDur).round();
    final maxMin = ((0.9 * maxAudioBytes * 8) / minBr / 60.0).floor();
    return AudioBitratePlan(
      bitrateBps: bitrate,
      estimatedBytes: bytes,
      fits: bytes <= (0.97 * maxAudioBytes),
      maxMinutes: maxMin,
    );
  }

  static String formatBytes(int bytes) {
    if (bytes >= 1000000) {
      return '${(bytes / 1000000.0).toStringAsFixed(2)} MB';
    }
    return '${(bytes / 1000.0).round()} KB';
  }
}
