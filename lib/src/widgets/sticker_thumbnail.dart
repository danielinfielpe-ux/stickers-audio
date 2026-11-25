import 'dart:io';

import 'package:flutter/material.dart';
import 'package:stickers/src/checker_painter.dart';

/// A performance-optimized thumbnail widget for stickers.
///
/// Automatically calculates target decode dimensions in physical display
/// pixels (`cacheWidth` / `cacheHeight`) using [MediaQueryData.devicePixelRatio]
/// so that Skia/Impeller decodes an appropriately sized bitmap in memory rather
/// than the full 512x512 image.
///
/// Also encapsulates [CheckerPainter] for transparency visualization and isolates
/// rasterization using [RepaintBoundary].
class StickerThumbnail extends StatelessWidget {
  final File file;

  /// Displayed width and height. When null, the incoming constraints are used.
  final double? targetSize;

  const StickerThumbnail({
    super.key,
    required this.file,
    this.targetSize,
  });

  @override
  Widget build(BuildContext context) {
    if (targetSize != null) {
      return _buildImage(context, targetSize, targetSize);
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final w = constraints.hasBoundedWidth ? constraints.maxWidth : null;
        final h = constraints.hasBoundedHeight ? constraints.maxHeight : null;
        return _buildImage(context, w, h);
      },
    );
  }

  Widget _buildImage(BuildContext context, double? w, double? h) {
    final isWebp = file.path.toLowerCase().endsWith('.webp');
    final dpr = MediaQuery.devicePixelRatioOf(context);
    // Avoid cacheWidth/cacheHeight on WebP stickers: Android's ImageDecoder + Flutter GPU
    // texture resizing can corrupt animated WebP frames. Stickers are already capped at 512x512.
    int? cacheW;
    int? cacheH;
    if (!isWebp) {
      if (w != null && w.isFinite && w > 0) {
        cacheW = (w * dpr).round().clamp(1, 512);
      } else if (h != null && h.isFinite && h > 0) {
        cacheH = (h * dpr).round().clamp(1, 512);
      }
    }

    return RepaintBoundary(
      child: CustomPaint(
        painter: CheckerPainter(context),
        child: Image.file(
          file,
          width: w,
          height: h,
          fit: BoxFit.contain,
          cacheWidth: cacheW,
          cacheHeight: cacheH,
          gaplessPlayback: true,
          filterQuality: FilterQuality.medium,
          errorBuilder: (context, error, stackTrace) => const SizedBox.shrink(),
        ),
      ),
    );
  }
}
