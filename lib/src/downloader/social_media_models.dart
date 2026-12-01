/// Supported social platforms for link-based media extraction.
enum SocialPlatform { twitter, pinterest, tiktok, instagram }

/// Media kind detected from a post or pin.
enum DownloadedMediaKind { image, gif, video }

/// Sticker creation mode chosen by the user for downloaded media.
enum TargetStickerMode { staticSticker, animated, animatedWithAudio }

/// Machine-readable error codes for [SocialMediaException].
enum SocialMediaErrorCode {
  invalidUrl,
  unsupportedHost,
  notFound,
  noMediaFound,
  networkError,
  fileTooLarge,
  timeout,
  noAudio,
  videoTooLong,
}

/// Exception thrown by social media extractors and downloaders.
class SocialMediaException implements Exception {
  final SocialMediaErrorCode code;
  final String message;

  const SocialMediaException(this.code, this.message);

  @override
  String toString() => 'SocialMediaException(${code.name}): $message';
}

/// A downloadable variant (resolution/quality) for an extracted media item.
class MediaVariant {
  final String url;
  final String label;
  final String extension;
  final String mimeType;
  final int? width;
  final int? height;
  final int? bitrate;

  const MediaVariant({
    required this.url,
    required this.label,
    required this.extension,
    required this.mimeType,
    this.width,
    this.height,
    this.bitrate,
  });

  String get resolutionLabel {
    if (width != null && height != null && width! > 0 && height! > 0) {
      return '${width}x$height';
    }
    return label;
  }
}

/// Single media item inside an extracted tweet or pin.
class ExtractedMediaItem {
  final String id;
  final DownloadedMediaKind kind;
  final String? thumbnailUrl;
  final List<MediaVariant> variants;
  final int? durationMs;
  final bool likelyHasAudio;

  const ExtractedMediaItem({
    required this.id,
    required this.kind,
    required this.variants,
    this.thumbnailUrl,
    this.durationMs,
    this.likelyHasAudio = false,
  });

  MediaVariant get bestVariant => variants.first;

  /// Prefers a ~720p MP4 variant for stickers (faster download/transcode), falling back to [bestVariant].
  MediaVariant get recommendedForSticker {
    if (variants.length <= 1 || kind != DownloadedMediaKind.video) {
      return bestVariant;
    }
    MediaVariant? best720;
    for (final v in variants) {
      final minDim = _minDimension(v);
      if (minDim != null && minDim <= 720 && minDim >= 480) {
        if (best720 == null || (minDim > (_minDimension(best720) ?? 0))) {
          best720 = v;
        }
      }
    }
    return best720 ?? bestVariant;
  }

  static int? _minDimension(MediaVariant v) {
    if (v.width == null || v.height == null || v.width! <= 0 || v.height! <= 0) {
      return null;
    }
    return v.width! < v.height! ? v.width : v.height;
  }
}

/// Extracted post from Twitter/X or Pinterest containing one or more media items.
class ExtractedPost {
  final SocialPlatform platform;
  final String sourceUrl;
  final String? author;
  final String? title;
  final List<ExtractedMediaItem> items;

  const ExtractedPost({
    required this.platform,
    required this.sourceUrl,
    required this.items,
    this.author,
    this.title,
  });
}

/// Locally cached downloaded media file ready to save or convert to a sticker.
class DownloadedMediaFile {
  final String filePath;
  final DownloadedMediaKind kind;
  final String extension;
  final String mimeType;
  final String fileName;
  final int sizeBytes;

  const DownloadedMediaFile({
    required this.filePath,
    required this.kind,
    required this.extension,
    required this.mimeType,
    required this.fileName,
    required this.sizeBytes,
  });

  bool get isVideoContainer => extension == 'mp4' || mimeType.startsWith('video/');
}

/// Lightweight entry stored in recent link history.
class RecentDownloaderLink {
  final String url;
  final SocialPlatform platform;
  final String? title;
  final int timestampMs;

  const RecentDownloaderLink({
    required this.url,
    required this.platform,
    required this.timestampMs,
    this.title,
  });

  Map<String, dynamic> toJson() => {
    'url': url,
    'platform': platform.name,
    'title': title,
    'timestampMs': timestampMs,
  };

  factory RecentDownloaderLink.fromJson(Map<String, dynamic> json) {
    final platformName = json['platform'] as String? ?? 'twitter';
    return RecentDownloaderLink(
      url: json['url'] as String? ?? '',
      platform: SocialPlatform.values.firstWhere(
        (p) => p.name == platformName,
        orElse: () => SocialPlatform.twitter,
      ),
      title: json['title'] as String?,
      timestampMs: (json['timestampMs'] as num?)?.toInt() ?? 0,
    );
  }
}
