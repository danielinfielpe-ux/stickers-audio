import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:stickers/src/downloader/social_media_models.dart';

/// Extracts photos, GIFs, and videos from X / Twitter links using FxTwitter JSON API
/// with vxTwitter and Twitter Syndication fallbacks (no API keys or login required).
class TwitterExtractor {
  static const Set<String> _twitterHosts = {
    'x.com',
    'www.x.com',
    'mobile.x.com',
    'twitter.com',
    'www.twitter.com',
    'mobile.twitter.com',
    'fxtwitter.com',
    'www.fxtwitter.com',
    'api.fxtwitter.com',
    'vxtwitter.com',
    'www.vxtwitter.com',
    'api.vxtwitter.com',
    'fixupx.com',
    'www.fixupx.com',
    'fixvx.com',
    'www.fixvx.com',
    't.co',
  };

  static const String _userAgent = 'StickersApp/1.4 (Android)';
  static const Duration _timeout = Duration(seconds: 20);
  static const int _maxRedirects = 4;

  static final RegExp _statusRegex = RegExp(
    r'^/(?:i/web/status|i/status|([A-Za-z0-9_]{1,30})/status)/(\d+)',
    caseSensitive: false,
  );

  static bool isTwitterUrl(Uri uri) {
    if (uri.scheme.toLowerCase() != 'https') return false;
    return _twitterHosts.contains(uri.host.toLowerCase());
  }

  static ({String user, String tweetId})? parseTweetId(Uri uri) {
    final match = _statusRegex.firstMatch(uri.path);
    if (match == null) return null;
    final tweetId = match.group(2);
    if (tweetId == null || tweetId.isEmpty) return null;
    final user = match.group(1);
    return (user: (user == null || user.isEmpty) ? 'i' : user, tweetId: tweetId);
  }

  /// Resolves `t.co` or fetches tweet media via FxTwitter -> vxTwitter -> Syndication.
  static Future<ExtractedPost> extract(Uri uri, HttpClient client) async {
    var resolved = uri;
    if (resolved.host.toLowerCase() == 't.co') {
      resolved = await _resolveShortUrl(resolved, client);
    }

    final parsed = parseTweetId(resolved);
    if (parsed == null) {
      throw const SocialMediaException(
        SocialMediaErrorCode.invalidUrl,
        'Could not find a tweet ID in this X / Twitter link',
      );
    }

    final canonicalUrl = 'https://x.com/${parsed.user}/status/${parsed.tweetId}';
    Object? lastError;

    // 1. Primary: FxTwitter API
    try {
      final apiUri = Uri.parse('https://api.fxtwitter.com/${parsed.user}/status/${parsed.tweetId}');
      final body = await _getText(client, apiUri);
      final json = jsonDecode(body);
      if (json is Map<String, dynamic>) {
        final code = (json['code'] as num?)?.toInt();
        if (code == 404) {
          throw const SocialMediaException(SocialMediaErrorCode.notFound, 'Tweet not found or private');
        }
        return parseFxTwitterJson(json, canonicalUrl);
      }
    } on SocialMediaException catch (e) {
      if (e.code == SocialMediaErrorCode.notFound) rethrow;
      lastError = e;
    } catch (e) {
      lastError = e;
    }

    // 2. Fallback: vxTwitter API
    try {
      final apiUri = Uri.parse('https://api.vxtwitter.com/${parsed.user}/status/${parsed.tweetId}');
      final body = await _getText(client, apiUri);
      final json = jsonDecode(body);
      if (json is Map<String, dynamic>) {
        return parseVxTwitterJson(json, canonicalUrl);
      }
    } on SocialMediaException catch (e) {
      if (e.code == SocialMediaErrorCode.notFound) rethrow;
      lastError = e;
    } catch (e) {
      lastError = e;
    }

    // 3. Fallback: Twitter Syndication endpoint
    try {
      final apiUri = Uri.parse('https://cdn.syndication.twimg.com/tweet-result?id=${parsed.tweetId}&token=a');
      final body = await _getText(client, apiUri);
      final json = jsonDecode(body);
      if (json is Map<String, dynamic>) {
        return parseSyndicationJson(json, canonicalUrl);
      }
    } on SocialMediaException catch (e) {
      lastError = e;
    } catch (e) {
      lastError = e;
    }

    if (lastError is SocialMediaException) throw lastError;
    throw SocialMediaException(
      SocialMediaErrorCode.networkError,
      lastError?.toString() ?? 'Could not fetch tweet media',
    );
  }

  /// Parses FxTwitter API JSON (`tweet` object with optional `quote` fallback).
  static ExtractedPost parseFxTwitterJson(Map<String, dynamic> json, String sourceUrl) {
    final tweet = json['tweet'];
    if (tweet is! Map<String, dynamic>) {
      throw const SocialMediaException(SocialMediaErrorCode.notFound, 'Tweet data missing');
    }

    var items = _extractFxMediaItems(tweet['media']);
    Map<String, dynamic> owner = tweet;
    if (items.isEmpty && tweet['quote'] is Map<String, dynamic>) {
      final quote = tweet['quote'] as Map<String, dynamic>;
      items = _extractFxMediaItems(quote['media']);
      if (items.isNotEmpty) owner = quote;
    }

    if (items.isEmpty) {
      throw const SocialMediaException(
        SocialMediaErrorCode.noMediaFound,
        'This post has no downloadable images, GIFs, or videos',
      );
    }

    final authorMap = owner['author'];
    final author = authorMap is Map<String, dynamic>
        ? (authorMap['screen_name'] as String? ?? authorMap['name'] as String?)
        : null;
    final rawText = (owner['text'] as String?)?.trim();
    final title = (rawText != null && rawText.isNotEmpty)
        ? (rawText.length > 90 ? '${rawText.substring(0, 90)}...' : rawText)
        : null;

    return ExtractedPost(
      platform: SocialPlatform.twitter,
      sourceUrl: (tweet['url'] as String?) ?? sourceUrl,
      author: author != null ? '@$author' : null,
      title: title,
      items: items,
    );
  }

  static List<ExtractedMediaItem> _extractFxMediaItems(dynamic mediaObj) {
    if (mediaObj is! Map<String, dynamic>) return const [];
    final items = <ExtractedMediaItem>[];

    // Prefer `all` order when provided, falling back to `photos` + `videos`.
    final all = mediaObj['all'];
    if (all is List && all.isNotEmpty) {
      for (int i = 0; i < all.length; i++) {
        final entry = all[i];
        if (entry is! Map<String, dynamic>) continue;
        final type = (entry['type'] as String? ?? '').toLowerCase();
        if (type == 'photo') {
          final item = _fxPhotoToItem(entry, i);
          if (item != null) items.add(item);
        } else if (type == 'video' || type == 'gif') {
          final item = _fxVideoToItem(entry, i);
          if (item != null) items.add(item);
        }
      }
      if (items.isNotEmpty) return items;
    }

    final photos = mediaObj['photos'];
    if (photos is List) {
      for (int i = 0; i < photos.length; i++) {
        final entry = photos[i];
        if (entry is Map<String, dynamic>) {
          final item = _fxPhotoToItem(entry, i);
          if (item != null) items.add(item);
        }
      }
    }

    final videos = mediaObj['videos'];
    if (videos is List) {
      for (int i = 0; i < videos.length; i++) {
        final entry = videos[i];
        if (entry is Map<String, dynamic>) {
          final item = _fxVideoToItem(entry, items.length + i);
          if (item != null) items.add(item);
        }
      }
    }

    return items;
  }

  static ExtractedMediaItem? _fxPhotoToItem(Map<String, dynamic> photo, int index) {
    final url = photo['url'] as String?;
    if (url == null || url.isEmpty) return null;
    final ext = _imageExtFromUrl(url);
    final w = (photo['width'] as num?)?.toInt();
    final h = (photo['height'] as num?)?.toInt();
    return ExtractedMediaItem(
      id: 'photo_$index',
      kind: DownloadedMediaKind.image,
      thumbnailUrl: url,
      variants: [
        MediaVariant(
          url: url,
          label: 'Original',
          extension: ext,
          mimeType: ext == 'png' ? 'image/png' : 'image/jpeg',
          width: w,
          height: h,
        ),
      ],
    );
  }

  static ExtractedMediaItem? _fxVideoToItem(Map<String, dynamic> video, int index) {
    final type = (video['type'] as String? ?? 'video').toLowerCase();
    final isGif = type == 'gif';
    final thumb = video['thumbnail_url'] as String?;
    final durationSec = (video['duration'] as num?)?.toDouble();
    final durationMs = durationSec != null ? (durationSec * 1000).round() : null;

    final variants = _parseMp4Variants(
      video['variants'],
      fallbackUrl: video['url'] as String?,
      fallbackWidth: (video['width'] as num?)?.toInt(),
      fallbackHeight: (video['height'] as num?)?.toInt(),
    );
    if (variants.isEmpty) return null;

    return ExtractedMediaItem(
      id: 'video_$index',
      kind: isGif ? DownloadedMediaKind.gif : DownloadedMediaKind.video,
      thumbnailUrl: thumb,
      variants: variants,
      durationMs: durationMs,
      likelyHasAudio: !isGif,
    );
  }

  /// Parses vxTwitter API JSON.
  static ExtractedPost parseVxTwitterJson(Map<String, dynamic> json, String sourceUrl) {
    final mediaList = json['media_extended'];
    if (mediaList is! List || mediaList.isEmpty) {
      throw const SocialMediaException(
        SocialMediaErrorCode.noMediaFound,
        'This post has no downloadable images, GIFs, or videos',
      );
    }

    final items = <ExtractedMediaItem>[];
    for (int i = 0; i < mediaList.length; i++) {
      final entry = mediaList[i];
      if (entry is! Map<String, dynamic>) continue;
      final url = entry['url'] as String?;
      if (url == null || url.isEmpty) continue;
      final type = (entry['type'] as String? ?? 'image').toLowerCase();
      final thumb = entry['thumbnail_url'] as String?;
      final size = entry['size'] as Map<String, dynamic>?;
      final w = (size?['width'] as num?)?.toInt();
      final h = (size?['height'] as num?)?.toInt();
      final durationMs = (entry['duration_millis'] as num?)?.toInt();

      if (type == 'image') {
        final ext = _imageExtFromUrl(url);
        items.add(
          ExtractedMediaItem(
            id: 'vx_$i',
            kind: DownloadedMediaKind.image,
            thumbnailUrl: thumb ?? url,
            variants: [
              MediaVariant(
                url: url,
                label: 'Original',
                extension: ext,
                mimeType: ext == 'png' ? 'image/png' : 'image/jpeg',
                width: w,
                height: h,
              ),
            ],
          ),
        );
      } else {
        final isGif = type == 'gif';
        items.add(
          ExtractedMediaItem(
            id: 'vx_$i',
            kind: isGif ? DownloadedMediaKind.gif : DownloadedMediaKind.video,
            thumbnailUrl: thumb,
            durationMs: durationMs,
            likelyHasAudio: !isGif,
            variants: [
              MediaVariant(
                url: url,
                label: isGif ? 'GIF (MP4)' : _qualityLabel(w, h, null),
                extension: 'mp4',
                mimeType: 'video/mp4',
                width: w,
                height: h,
              ),
            ],
          ),
        );
      }
    }

    if (items.isEmpty) {
      throw const SocialMediaException(
        SocialMediaErrorCode.noMediaFound,
        'This post has no downloadable images, GIFs, or videos',
      );
    }

    final screenName = json['user_screen_name'] as String?;
    final rawText = (json['text'] as String?)?.trim();
    return ExtractedPost(
      platform: SocialPlatform.twitter,
      sourceUrl: (json['tweetURL'] as String?) ?? sourceUrl,
      author: screenName != null ? '@$screenName' : null,
      title: (rawText != null && rawText.isNotEmpty) ? rawText : null,
      items: items,
    );
  }

  /// Parses Twitter Syndication JSON (`mediaDetails`).
  static ExtractedPost parseSyndicationJson(Map<String, dynamic> json, String sourceUrl) {
    final details = json['mediaDetails'];
    if (details is! List || details.isEmpty) {
      throw const SocialMediaException(
        SocialMediaErrorCode.noMediaFound,
        'This post has no downloadable images, GIFs, or videos',
      );
    }

    final items = <ExtractedMediaItem>[];
    for (int i = 0; i < details.length; i++) {
      final entry = details[i];
      if (entry is! Map<String, dynamic>) continue;
      final type = (entry['type'] as String? ?? '').toLowerCase();
      if (type == 'photo') {
        final url = entry['media_url_https'] as String?;
        if (url == null || url.isEmpty) continue;
        final ext = _imageExtFromUrl(url);
        final origInfo = entry['original_info'] as Map<String, dynamic>?;
        items.add(
          ExtractedMediaItem(
            id: 'syn_$i',
            kind: DownloadedMediaKind.image,
            thumbnailUrl: url,
            variants: [
              MediaVariant(
                url: url,
                label: 'Original',
                extension: ext,
                mimeType: ext == 'png' ? 'image/png' : 'image/jpeg',
                width: (origInfo?['width'] as num?)?.toInt(),
                height: (origInfo?['height'] as num?)?.toInt(),
              ),
            ],
          ),
        );
      } else if (type == 'video' || type == 'animated_gif') {
        final isGif = type == 'animated_gif';
        final videoInfo = entry['video_info'] as Map<String, dynamic>?;
        final durationMs = (videoInfo?['duration_millis'] as num?)?.toInt();
        final variants = _parseMp4Variants(videoInfo?['variants']);
        if (variants.isEmpty) continue;
        items.add(
          ExtractedMediaItem(
            id: 'syn_$i',
            kind: isGif ? DownloadedMediaKind.gif : DownloadedMediaKind.video,
            thumbnailUrl: entry['media_url_https'] as String?,
            durationMs: durationMs,
            likelyHasAudio: !isGif,
            variants: variants,
          ),
        );
      }
    }

    if (items.isEmpty) {
      throw const SocialMediaException(
        SocialMediaErrorCode.noMediaFound,
        'This post has no downloadable images, GIFs, or videos',
      );
    }

    final user = json['user'] as Map<String, dynamic>?;
    final screenName = user?['screen_name'] as String?;
    final text = (json['text'] as String?)?.trim();
    return ExtractedPost(
      platform: SocialPlatform.twitter,
      sourceUrl: sourceUrl,
      author: screenName != null ? '@$screenName' : null,
      title: (text != null && text.isNotEmpty) ? text : null,
      items: items,
    );
  }

  static List<MediaVariant> _parseMp4Variants(
    dynamic rawVariants, {
    String? fallbackUrl,
    int? fallbackWidth,
    int? fallbackHeight,
  }) {
    final variants = <MediaVariant>[];
    final seenUrls = <String>{};

    if (rawVariants is List) {
      for (final raw in rawVariants) {
        if (raw is! Map<String, dynamic>) continue;
        final contentType = (raw['content_type'] as String? ?? 'video/mp4').toLowerCase();
        final url = raw['url'] as String?;
        if (url == null || url.isEmpty) continue;
        if (!contentType.contains('mp4') && !url.toLowerCase().contains('.mp4')) continue;
        if (!seenUrls.add(url)) continue;

        final bitrate = (raw['bitrate'] as num?)?.toInt();
        final dims = _dimensionsFromVideoUrl(url);
        final w = (raw['width'] as num?)?.toInt() ?? dims?.$1;
        final h = (raw['height'] as num?)?.toInt() ?? dims?.$2;
        variants.add(
          MediaVariant(
            url: url,
            label: _qualityLabel(w, h, bitrate),
            extension: 'mp4',
            mimeType: 'video/mp4',
            width: w,
            height: h,
            bitrate: bitrate,
          ),
        );
      }
    }

    variants.sort((a, b) {
      final bScore = (b.bitrate ?? 0) + ((b.width ?? 0) * (b.height ?? 0));
      final aScore = (a.bitrate ?? 0) + ((a.width ?? 0) * (a.height ?? 0));
      return bScore.compareTo(aScore);
    });

    if (variants.isEmpty && fallbackUrl != null && fallbackUrl.isNotEmpty) {
      final dims = _dimensionsFromVideoUrl(fallbackUrl);
      final w = fallbackWidth ?? dims?.$1;
      final h = fallbackHeight ?? dims?.$2;
      variants.add(
        MediaVariant(
          url: fallbackUrl,
          label: _qualityLabel(w, h, null),
          extension: 'mp4',
          mimeType: 'video/mp4',
          width: w,
          height: h,
        ),
      );
    }
    return variants;
  }

  static (int, int)? _dimensionsFromVideoUrl(String url) {
    final match = RegExp(r'/(\d{2,4})x(\d{2,4})/').firstMatch(url);
    if (match == null) return null;
    final w = int.tryParse(match.group(1)!);
    final h = int.tryParse(match.group(2)!);
    if (w == null || h == null) return null;
    return (w, h);
  }

  static String _qualityLabel(int? width, int? height, int? bitrate) {
    if (width != null && height != null && width > 0 && height > 0) {
      final shortSide = width < height ? width : height;
      if (shortSide >= 1080) return 'Full HD ${shortSide}p';
      if (shortSide >= 720) return 'HD ${shortSide}p';
      if (shortSide >= 480) return 'SD ${shortSide}p';
      return '${shortSide}p';
    }
    if (bitrate != null && bitrate > 0) {
      return '${(bitrate / 1000).round()} kbps';
    }
    return 'MP4';
  }

  static String _imageExtFromUrl(String url) {
    final parsed = Uri.tryParse(url);
    final format = parsed?.queryParameters['format']?.toLowerCase();
    if (format == 'png' || format == 'webp' || format == 'jpg' || format == 'jpeg') {
      return format == 'jpeg' ? 'jpg' : format!;
    }
    final path = (parsed?.path ?? url).toLowerCase();
    if (path.endsWith('.png')) return 'png';
    if (path.endsWith('.webp')) return 'webp';
    return 'jpg';
  }

  static Future<Uri> _resolveShortUrl(Uri initial, HttpClient client) async {
    Uri current = initial;
    for (int i = 0; i < _maxRedirects; i++) {
      final request = await client.getUrl(current).timeout(_timeout);
      request.followRedirects = false;
      request.headers.set(HttpHeaders.userAgentHeader, _userAgent);
      final response = await request.close().timeout(_timeout);
      await response.drain<void>();
      if (response.isRedirect) {
        final loc = response.headers.value(HttpHeaders.locationHeader);
        if (loc == null) break;
        final next = current.resolve(loc);
        if (next.scheme.toLowerCase() != 'https') {
          throw const SocialMediaException(SocialMediaErrorCode.unsupportedHost, 'Non-HTTPS redirect blocked');
        }
        current = next;
        if (parseTweetId(current) != null) return current;
        continue;
      }
      break;
    }
    return current;
  }

  static Future<String> _getText(HttpClient client, Uri uri) async {
    final request = await client.getUrl(uri).timeout(_timeout);
    request.headers.set(HttpHeaders.userAgentHeader, _userAgent);
    request.headers.set(HttpHeaders.acceptHeader, 'application/json');
    final response = await request.close().timeout(_timeout);
    final bytes = <int>[];
    await for (final chunk in response.timeout(_timeout)) {
      bytes.addAll(chunk);
    }
    if (response.statusCode == 404) {
      throw const SocialMediaException(SocialMediaErrorCode.notFound, 'Post not found');
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw SocialMediaException(
        SocialMediaErrorCode.networkError,
        'Twitter API returned HTTP ${response.statusCode}',
      );
    }
    return utf8.decode(bytes, allowMalformed: true);
  }
}
