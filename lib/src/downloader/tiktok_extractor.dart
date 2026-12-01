import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:stickers/src/downloader/social_media_models.dart';

/// Extracts watermark-free TikTok videos and photo slideshows/carousels
/// using TikWM JSON API with TikTok HTML hydration JSON as fallback.
class TikTokExtractor {
  static const Set<String> _tikTokHosts = {
    'tiktok.com',
    'www.tiktok.com',
    'm.tiktok.com',
    'vm.tiktok.com',
    'vt.tiktok.com',
    'vxtiktok.com',
    'www.vxtiktok.com',
    'tnktok.com',
    'www.tnktok.com',
  };

  static const String _browserUserAgent =
      'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/126.0.0.0 Mobile Safari/537.36';
  static const Duration _timeout = Duration(seconds: 25);
  static const int _maxRedirects = 5;
  static const int _maxHtmlBytes = 6 * 1024 * 1024;

  static final RegExp _universalDataRegex = RegExp(
    r'''<script[^>]*id=["']__UNIVERSAL_DATA_FOR_REHYDRATION__["'][^>]*>([\s\S]*?)</script>''',
    caseSensitive: false,
  );

  static bool isTikTokUrl(Uri uri) {
    if (uri.scheme.toLowerCase() != 'https') return false;
    final host = uri.host.toLowerCase();
    return _tikTokHosts.contains(host) || host.endsWith('.tiktok.com');
  }

  static Future<ExtractedPost> extract(Uri uri, HttpClient client) async {
    Object? lastError;

    // 1. Primary: TikWM API (returns HD/SD unwatermarked MP4 or photo slideshow images).
    try {
      final apiUri = Uri.parse(
        'https://www.tikwm.com/api/?url=${Uri.encodeQueryComponent(uri.toString())}&hd=1',
      );
      final body = await _getText(client, apiUri, accept: 'application/json');
      final decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic>) {
        return parseTikWmJson(decoded, uri.toString());
      }
    } on SocialMediaException catch (e) {
      if (e.code == SocialMediaErrorCode.notFound) rethrow;
      lastError = e;
    } catch (e) {
      lastError = e;
    }

    // 2. Fallback: Follow vm/vt redirects and parse TikTok HTML rehydration JSON.
    try {
      final resolved = await _resolveRedirects(uri, client);
      final html = await _getText(client, resolved, accept: 'text/html,application/xhtml+xml');
      return parseTikTokHtml(html, resolved.toString());
    } on SocialMediaException catch (e) {
      lastError = e;
    } catch (e) {
      lastError = e;
    }

    if (lastError is SocialMediaException) throw lastError;
    throw SocialMediaException(
      SocialMediaErrorCode.networkError,
      lastError.toString(),
    );
  }

  /// Parses TikWM API JSON response (`code == 0`, `data`).
  static ExtractedPost parseTikWmJson(Map<String, dynamic> json, String sourceUrl) {
    final code = (json['code'] as num?)?.toInt();
    final data = json['data'];
    if (code != 0 || data is! Map<String, dynamic>) {
      final msg = (json['msg'] as String?) ?? '';
      if (msg.toLowerCase().contains('not found') || msg.toLowerCase().contains('private')) {
        throw const SocialMediaException(SocialMediaErrorCode.notFound, 'TikTok post not found or private');
      }
      throw SocialMediaException(
        SocialMediaErrorCode.noMediaFound,
        msg.isNotEmpty ? msg : 'Could not extract TikTok media',
      );
    }

    final authorMap = data['author'];
    final uniqueId = authorMap is Map<String, dynamic> ? (authorMap['unique_id'] as String?) : null;
    final author = (uniqueId != null && uniqueId.isNotEmpty) ? '@$uniqueId' : null;
    final rawTitle = (data['title'] as String?)?.trim();
    final title = (rawTitle != null && rawTitle.isNotEmpty)
        ? (rawTitle.length > 90 ? '${rawTitle.substring(0, 90)}...' : rawTitle)
        : null;
    final cover = (data['cover'] as String?) ?? (data['origin_cover'] as String?);

    // Photo slideshow / carousel posts include a non-empty `images` array.
    final rawImages = data['images'];
    if (rawImages is List && rawImages.isNotEmpty) {
      final items = <ExtractedMediaItem>[];
      for (int i = 0; i < rawImages.length; i++) {
        final rawUrl = rawImages[i];
        if (rawUrl is! String || !rawUrl.startsWith('http')) continue;
        final httpsUrl = rawUrl.startsWith('http://') ? 'https://${rawUrl.substring(7)}' : rawUrl;
        final ext = _imageExtFromUrl(httpsUrl);
        items.add(
          ExtractedMediaItem(
            id: 'tt_img_$i',
            kind: DownloadedMediaKind.image,
            thumbnailUrl: httpsUrl,
            variants: [
              MediaVariant(
                url: httpsUrl,
                label: 'Original',
                extension: ext,
                mimeType: ext == 'webp' ? 'image/webp' : (ext == 'png' ? 'image/png' : 'image/jpeg'),
              ),
            ],
          ),
        );
      }
      if (items.isNotEmpty) {
        return ExtractedPost(
          platform: SocialPlatform.tiktok,
          sourceUrl: sourceUrl,
          author: author,
          title: title,
          items: items,
        );
      }
    }

    // Standard video post: prefer HD (`hdplay`) and SD (`play`) without watermark.
    final variants = <MediaVariant>[];
    final seen = <String>{};

    void addVideoVariant(String? url, String label, int? bitrateHint) {
      if (url == null || url.isEmpty || !url.startsWith('http')) return;
      final httpsUrl = url.startsWith('http://') ? 'https://${url.substring(7)}' : url;
      if (!seen.add(httpsUrl)) return;
      variants.add(
        MediaVariant(
          url: httpsUrl,
          label: label,
          extension: 'mp4',
          mimeType: 'video/mp4',
          bitrate: bitrateHint,
        ),
      );
    }

    addVideoVariant(data['hdplay'] as String?, 'HD (Sin marca)', 2000000);
    addVideoVariant(data['play'] as String?, 'SD (Sin marca)', 1000000);
    if (variants.isEmpty) {
      addVideoVariant(data['wmplay'] as String?, 'MP4', 500000);
    }

    if (variants.isEmpty) {
      throw const SocialMediaException(
        SocialMediaErrorCode.noMediaFound,
        'No downloadable video or photos found in this TikTok post',
      );
    }

    final durationSec = (data['duration'] as num?)?.toInt() ?? 0;
    return ExtractedPost(
      platform: SocialPlatform.tiktok,
      sourceUrl: sourceUrl,
      author: author,
      title: title,
      items: [
        ExtractedMediaItem(
          id: 'tt_vid_0',
          kind: DownloadedMediaKind.video,
          thumbnailUrl: cover,
          durationMs: durationSec > 0 ? durationSec * 1000 : null,
          likelyHasAudio: true,
          variants: variants,
        ),
      ],
    );
  }

  /// Parses TikTok HTML `<script id="__UNIVERSAL_DATA_FOR_REHYDRATION__">` fallback.
  static ExtractedPost parseTikTokHtml(String html, String sourceUrl) {
    final match = _universalDataRegex.firstMatch(html);
    if (match == null || match.group(1) == null) {
      throw const SocialMediaException(
        SocialMediaErrorCode.noMediaFound,
        'Could not parse TikTok page data',
      );
    }
    final decoded = jsonDecode(match.group(1)!.trim());
    if (decoded is! Map<String, dynamic>) {
      throw const SocialMediaException(SocialMediaErrorCode.noMediaFound, 'Invalid TikTok JSON');
    }

    final scope = decoded['__DEFAULT_SCOPE__'];
    final detail = scope is Map<String, dynamic> ? scope['webapp.video-detail'] : null;
    final itemInfo = detail is Map<String, dynamic> ? detail['itemInfo'] : null;
    final item = itemInfo is Map<String, dynamic> ? itemInfo['itemStruct'] : null;
    if (item is! Map<String, dynamic>) {
      throw const SocialMediaException(SocialMediaErrorCode.notFound, 'TikTok post not found or private');
    }

    final authorObj = item['author'] as Map<String, dynamic>?;
    final uniqueId = authorObj?['uniqueId'] as String?;
    final author = (uniqueId != null && uniqueId.isNotEmpty) ? '@$uniqueId' : null;
    final desc = (item['desc'] as String?)?.trim();
    final title = (desc != null && desc.isNotEmpty) ? (desc.length > 90 ? '${desc.substring(0, 90)}...' : desc) : null;

    // Photo slideshow
    final imagePost = item['imagePost'] as Map<String, dynamic>?;
    final images = imagePost?['images'];
    if (images is List && images.isNotEmpty) {
      final items = <ExtractedMediaItem>[];
      for (int i = 0; i < images.length; i++) {
        final entry = images[i];
        if (entry is! Map<String, dynamic>) continue;
        final imageUrlObj = entry['imageURL'] as Map<String, dynamic>?;
        final urlList = imageUrlObj?['urlList'];
        if (urlList is! List || urlList.isEmpty) continue;
        final rawUrl = urlList.first as String?;
        if (rawUrl == null || !rawUrl.startsWith('http')) continue;
        final ext = _imageExtFromUrl(rawUrl);
        items.add(
          ExtractedMediaItem(
            id: 'tt_html_img_$i',
            kind: DownloadedMediaKind.image,
            thumbnailUrl: rawUrl,
            variants: [
              MediaVariant(
                url: rawUrl,
                label: 'Original',
                extension: ext,
                mimeType: ext == 'webp' ? 'image/webp' : (ext == 'png' ? 'image/png' : 'image/jpeg'),
              ),
            ],
          ),
        );
      }
      if (items.isNotEmpty) {
        return ExtractedPost(
          platform: SocialPlatform.tiktok,
          sourceUrl: sourceUrl,
          author: author,
          title: title,
          items: items,
        );
      }
    }

    final video = item['video'] as Map<String, dynamic>?;
    final playUrl = (video?['playAddr'] as String?) ?? (video?['downloadAddr'] as String?);
    if (playUrl == null || playUrl.isEmpty) {
      throw const SocialMediaException(SocialMediaErrorCode.noMediaFound, 'No TikTok video URL found');
    }
    final width = (video?['width'] as num?)?.toInt();
    final height = (video?['height'] as num?)?.toInt();
    final durationSec = (video?['duration'] as num?)?.toInt() ?? 0;
    final cover = video?['cover'] as String?;

    return ExtractedPost(
      platform: SocialPlatform.tiktok,
      sourceUrl: sourceUrl,
      author: author,
      title: title,
      items: [
        ExtractedMediaItem(
          id: 'tt_html_vid_0',
          kind: DownloadedMediaKind.video,
          thumbnailUrl: cover,
          durationMs: durationSec > 0 ? durationSec * 1000 : null,
          likelyHasAudio: true,
          variants: [
            MediaVariant(
              url: playUrl,
              label: (width != null && height != null) ? '${mathMin(width, height)}p' : 'MP4',
              extension: 'mp4',
              mimeType: 'video/mp4',
              width: width,
              height: height,
            ),
          ],
        ),
      ],
    );
  }

  static int mathMin(int a, int b) => a < b ? a : b;

  static String _imageExtFromUrl(String url) {
    final path = (Uri.tryParse(url)?.path ?? url).toLowerCase();
    if (path.endsWith('.webp')) return 'webp';
    if (path.endsWith('.png')) return 'png';
    return 'jpg';
  }

  static Future<Uri> _resolveRedirects(Uri initial, HttpClient client) async {
    Uri current = initial;
    for (int i = 0; i < _maxRedirects; i++) {
      final request = await client.getUrl(current).timeout(_timeout);
      request.followRedirects = false;
      request.headers.set(HttpHeaders.userAgentHeader, _browserUserAgent);
      final response = await request.close().timeout(_timeout);
      await response.drain<void>();
      if (response.isRedirect) {
        final loc = response.headers.value(HttpHeaders.locationHeader);
        if (loc == null) break;
        final next = current.resolve(loc);
        if (!isTikTokUrl(next)) {
          throw SocialMediaException(
            SocialMediaErrorCode.unsupportedHost,
            'Unexpected redirect host: ${next.host}',
          );
        }
        current = next;
        continue;
      }
      break;
    }
    return current;
  }

  static Future<String> _getText(
    HttpClient client,
    Uri uri, {
    required String accept,
  }) async {
    final request = await client.getUrl(uri).timeout(_timeout);
    request.headers.set(HttpHeaders.userAgentHeader, _browserUserAgent);
    request.headers.set(HttpHeaders.acceptHeader, accept);
    final response = await request.close().timeout(_timeout);
    if (response.statusCode == 404) {
      await response.drain<void>();
      throw const SocialMediaException(SocialMediaErrorCode.notFound, 'TikTok post not found');
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      await response.drain<void>();
      throw SocialMediaException(
        SocialMediaErrorCode.networkError,
        'TikTok returned HTTP ${response.statusCode}',
      );
    }
    final bytes = <int>[];
    await for (final chunk in response.timeout(_timeout)) {
      bytes.addAll(chunk);
      if (bytes.length > _maxHtmlBytes) break;
    }
    return utf8.decode(bytes, allowMalformed: true);
  }
}
