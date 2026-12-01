import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:stickers/src/downloader/social_media_models.dart';

/// Extracts high-resolution images, animated GIFs, and MP4 videos from Pinterest pins
/// and `pin.it` short links without API keys or login.
class PinterestExtractor {
  static final RegExp _pinterestHostRegex = RegExp(
    r'^(?:[a-z0-9-]+\.)?pinterest\.[a-z.]+$',
    caseSensitive: false,
  );
  static const Set<String> _cdnHosts = {
    'i.pinimg.com',
    'v1.pinimg.com',
    'v.pinimg.com',
  };

  static const String _browserUserAgent =
      'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/126.0.0.0 Mobile Safari/537.36';
  static const Duration _timeout = Duration(seconds: 20);
  static const int _maxRedirects = 5;
  static const int _maxHtmlBytes = 6 * 1024 * 1024;

  static final RegExp _pwsScriptRegex = RegExp(
    r'''<script[^>]*id=["']__PWS_DATA__["'][^>]*>([\s\S]*?)</script>''',
    caseSensitive: false,
  );
  static final RegExp _relayScriptRegex = RegExp(
    r'''<script[^>]*data-relay-response=["']true["'][^>]*>([\s\S]*?)</script>''',
    caseSensitive: false,
  );
  static final RegExp _ldJsonRegex = RegExp(
    r'''<script[^>]*type=["']application/ld\+json["'][^>]*>([\s\S]*?)</script>''',
    caseSensitive: false,
  );
  static final RegExp _directVideoUrlRegex = RegExp(
    r'''https://v1?\.pinimg\.com/videos/[^\s"'<>\\]+\.mp4''',
    caseSensitive: false,
  );
  static final RegExp _directGifUrlRegex = RegExp(
    r'''https://i\.pinimg\.com/originals/[^\s"'<>\\]+\.gif''',
    caseSensitive: false,
  );

  static bool isPinterestUrl(Uri uri) {
    if (uri.scheme.toLowerCase() != 'https') return false;
    final host = uri.host.toLowerCase();
    return host == 'pin.it' || _cdnHosts.contains(host) || _pinterestHostRegex.hasMatch(host);
  }

  static bool isCdnUrl(Uri uri) => _cdnHosts.contains(uri.host.toLowerCase());

  /// Upgrades Pinterest sized paths (`/236x/`, `/474x/`, `/564x/`, `/736x/`) to `/originals/`.
  static String upgradePinimgUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.host.toLowerCase() != 'i.pinimg.com') return url;
    final updatedPath = uri.path.replaceFirst(
      RegExp(r'^/(?:\d+x(?:\d+)?|originals)/', caseSensitive: false),
      '/originals/',
    );
    return uri.replace(path: updatedPath).toString();
  }

  /// Resolves `pin.it` redirects or direct CDN links and parses Pinterest HTML.
  static Future<ExtractedPost> extract(Uri uri, HttpClient client) async {
    if (isCdnUrl(uri)) {
      return _extractDirectCdn(uri);
    }

    var resolved = uri;
    if (resolved.host.toLowerCase() == 'pin.it') {
      resolved = await _resolvePinIt(resolved, client);
      if (isCdnUrl(resolved)) {
        return _extractDirectCdn(resolved);
      }
    }

    final html = await _fetchHtml(client, resolved);
    return parsePinterestHtml(html, resolved.toString());
  }

  static ExtractedPost _extractDirectCdn(Uri uri) {
    final url = upgradePinimgUrl(uri.toString());
    final lower = url.toLowerCase();
    if (lower.endsWith('.mp4')) {
      return ExtractedPost(
        platform: SocialPlatform.pinterest,
        sourceUrl: url,
        items: [
          ExtractedMediaItem(
            id: 'pin_cdn_0',
            kind: DownloadedMediaKind.video,
            likelyHasAudio: true,
            variants: [
              MediaVariant(
                url: url,
                label: 'MP4',
                extension: 'mp4',
                mimeType: 'video/mp4',
              ),
            ],
          ),
        ],
      );
    }
    final isGif = lower.endsWith('.gif');
    final ext = isGif ? 'gif' : (lower.endsWith('.png') ? 'png' : 'jpg');
    return ExtractedPost(
      platform: SocialPlatform.pinterest,
      sourceUrl: url,
      items: [
        ExtractedMediaItem(
          id: 'pin_cdn_0',
          kind: isGif ? DownloadedMediaKind.gif : DownloadedMediaKind.image,
          thumbnailUrl: url,
          variants: [
            MediaVariant(
              url: url,
              label: 'Original',
              extension: ext,
              mimeType: isGif ? 'image/gif' : (ext == 'png' ? 'image/png' : 'image/jpeg'),
            ),
          ],
        ),
      ],
    );
  }

  /// Parses Pinterest pin HTML using embedded JSON scripts (`__PWS_DATA__`, relay JSON, LD+JSON)
  /// and OpenGraph meta fallbacks.
  static ExtractedPost parsePinterestHtml(String html, String sourceUrl) {
    final items = <ExtractedMediaItem>[];
    final seenUrls = <String>{};
    String? author;
    String? title;

    void addItem(ExtractedMediaItem item) {
      final key = item.bestVariant.url;
      if (!seenUrls.add(key)) return;
      items.add(item);
    }

    // Strategy A1: __PWS_DATA__
    for (final match in _pwsScriptRegex.allMatches(html)) {
      final raw = match.group(1)?.trim();
      if (raw == null || raw.isEmpty) continue;
      final decoded = _tryJsonDecode(raw);
      if (decoded != null) {
        final meta = _walkJsonForMedia(decoded, addItem);
        author ??= meta.author;
        title ??= meta.title;
      }
    }

    // Strategy A2: Relay hydration scripts
    for (final match in _relayScriptRegex.allMatches(html)) {
      final raw = match.group(1)?.trim();
      if (raw == null || raw.isEmpty) continue;
      final decoded = _tryJsonDecode(raw);
      if (decoded != null) {
        final meta = _walkJsonForMedia(decoded, addItem);
        author ??= meta.author;
        title ??= meta.title;
      }
    }

    // Strategy A3: JSON-LD
    for (final match in _ldJsonRegex.allMatches(html)) {
      final raw = match.group(1)?.trim();
      if (raw == null || raw.isEmpty) continue;
      final decoded = _tryJsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        title ??= (decoded['headline'] as String?) ?? (decoded['name'] as String?);
        final contentUrl = decoded['contentUrl'] as String?;
        if (contentUrl != null && contentUrl.startsWith('https://')) {
          final isMp4 = contentUrl.toLowerCase().contains('.mp4');
          if (isMp4) {
            addItem(
              ExtractedMediaItem(
                id: 'ld_${items.length}',
                kind: DownloadedMediaKind.video,
                thumbnailUrl: decoded['thumbnailUrl'] as String?,
                likelyHasAudio: true,
                variants: [
                  MediaVariant(url: contentUrl, label: 'MP4', extension: 'mp4', mimeType: 'video/mp4'),
                ],
              ),
            );
          }
        }
      }
    }

    // Strategy B: OpenGraph + direct CDN URL regex fallback
    title ??= _decodeHtmlEntities(_extractMeta(html, 'og:title') ?? _extractTitleTag(html));
    final ogVideo = _extractMeta(html, 'og:video:secure_url') ?? _extractMeta(html, 'og:video');
    final ogImage = _extractMeta(html, 'og:image') ?? _extractMeta(html, 'twitter:image');

    if (items.isEmpty) {
      if (ogVideo != null && ogVideo.toLowerCase().contains('.mp4')) {
        addItem(
          ExtractedMediaItem(
            id: 'og_video',
            kind: DownloadedMediaKind.video,
            thumbnailUrl: ogImage,
            likelyHasAudio: true,
            variants: [
              MediaVariant(url: ogVideo, label: 'MP4', extension: 'mp4', mimeType: 'video/mp4'),
            ],
          ),
        );
      } else {
        final directMp4s = _directVideoUrlRegex.allMatches(html).map((m) => m.group(0)!).toSet().toList();
        if (directMp4s.isNotEmpty) {
          directMp4s.sort((a, b) => _videoUrlScore(b).compareTo(_videoUrlScore(a)));
          addItem(
            ExtractedMediaItem(
              id: 'html_video',
              kind: DownloadedMediaKind.video,
              thumbnailUrl: ogImage,
              likelyHasAudio: true,
              variants: directMp4s
                  .map(
                    (u) => MediaVariant(
                      url: u,
                      label: _videoLabelFromUrl(u),
                      extension: 'mp4',
                      mimeType: 'video/mp4',
                    ),
                  )
                  .toList(),
            ),
          );
        }
      }
    }

    if (items.isEmpty) {
      final directGifs = _directGifUrlRegex.allMatches(html).map((m) => m.group(0)!).toSet();
      for (final gifUrl in directGifs) {
        addItem(
          ExtractedMediaItem(
            id: 'html_gif_${items.length}',
            kind: DownloadedMediaKind.gif,
            thumbnailUrl: gifUrl,
            variants: [
              MediaVariant(url: gifUrl, label: 'GIF', extension: 'gif', mimeType: 'image/gif'),
            ],
          ),
        );
      }
    }

    if (items.isEmpty && ogImage != null && ogImage.startsWith('https://')) {
      final upgraded = upgradePinimgUrl(ogImage);
      final isGif = upgraded.toLowerCase().endsWith('.gif');
      final ext = isGif ? 'gif' : (upgraded.toLowerCase().endsWith('.png') ? 'png' : 'jpg');
      addItem(
        ExtractedMediaItem(
          id: 'og_img',
          kind: isGif ? DownloadedMediaKind.gif : DownloadedMediaKind.image,
          thumbnailUrl: ogImage,
          variants: [
            MediaVariant(
              url: upgraded,
              label: 'Original',
              extension: ext,
              mimeType: isGif ? 'image/gif' : (ext == 'png' ? 'image/png' : 'image/jpeg'),
            ),
          ],
        ),
      );
    }

    if (items.isEmpty) {
      throw const SocialMediaException(
        SocialMediaErrorCode.noMediaFound,
        'Could not find downloadable images, GIFs, or videos on this Pinterest pin',
      );
    }

    return ExtractedPost(
      platform: SocialPlatform.pinterest,
      sourceUrl: sourceUrl,
      author: author,
      title: _cleanTitle(title),
      items: items,
    );
  }

  static dynamic _tryJsonDecode(String raw) {
    try {
      return jsonDecode(raw);
    } catch (_) {
      return null;
    }
  }

  static ({String? author, String? title}) _walkJsonForMedia(
    dynamic node,
    void Function(ExtractedMediaItem item) onItem,
  ) {
    String? author;
    String? title;
    int counter = 0;

    void visit(dynamic current) {
      if (current is List) {
        for (final elem in current) {
          visit(elem);
        }
        return;
      }
      if (current is! Map<String, dynamic>) return;

      // Capture pin author / title if present.
      if (title == null) {
        final t =
            (current['grid_title'] as String?) ?? (current['title'] as String?) ?? (current['seo_title'] as String?);
        if (t != null && t.trim().isNotEmpty) title = t.trim();
      }
      if (author == null && current['pinner'] is Map<String, dynamic>) {
        final pinner = current['pinner'] as Map<String, dynamic>;
        author = (pinner['username'] as String?) ?? (pinner['full_name'] as String?);
      }

      // 1. Story / Idea Pin carousel pages
      final storyData = current['story_pin_data'];
      if (storyData is Map<String, dynamic> && storyData['pages'] is List) {
        for (final page in storyData['pages'] as List) {
          if (page is! Map<String, dynamic>) continue;
          final blocks = page['blocks'];
          if (blocks is List) {
            for (final block in blocks) {
              if (block is! Map<String, dynamic>) continue;
              final blockVideo = block['video'];
              if (blockVideo is Map<String, dynamic>) {
                final item = _videoObjectToItem(blockVideo, 'story_vid_${counter++}', null);
                if (item != null) onItem(item);
              }
              final blockImage = block['image'];
              if (blockImage is Map<String, dynamic>) {
                final item = _imagesMapToItem(blockImage['images'] ?? blockImage, 'story_img_${counter++}');
                if (item != null) onItem(item);
              }
            }
          }
        }
      }

      // 2. Pin-level video (`videos.video_list`)
      final videos = current['videos'];
      if (videos is Map<String, dynamic>) {
        final images = current['images'];
        final thumb = _extractBestThumbUrl(images);
        final item = _videoObjectToItem(videos, 'pin_vid_${counter++}', thumb);
        if (item != null) onItem(item);
      }

      // 3. Pin-level original image/GIF (`images.orig` or `image_spec_orig`)
      if (videos == null) {
        final images = current['images'];
        if (images is Map<String, dynamic>) {
          final item = _imagesMapToItem(images, 'pin_img_${counter++}');
          if (item != null) onItem(item);
        } else if (current['image_spec_orig'] is Map<String, dynamic>) {
          final spec = current['image_spec_orig'] as Map<String, dynamic>;
          final item = _specToImageItem(spec, 'pin_orig_${counter++}');
          if (item != null) onItem(item);
        }
      }

      for (final value in current.values) {
        if (value is Map || value is List) {
          visit(value);
        }
      }
    }

    visit(node);
    return (author: author, title: title);
  }

  static ExtractedMediaItem? _videoObjectToItem(
    Map<String, dynamic> videosObj,
    String id,
    String? fallbackThumb,
  ) {
    final videoList = videosObj['video_list'];
    if (videoList is! Map<String, dynamic>) return null;

    final variants = <MediaVariant>[];
    final seenUrls = <String>{};
    String? thumb = fallbackThumb;
    int? durationMs;

    for (final entry in videoList.entries) {
      final val = entry.value;
      if (val is! Map<String, dynamic>) continue;
      thumb ??= val['thumbnail'] as String?;
      durationMs ??= (val['duration'] as num?)?.toInt();
      final url = val['url'] as String?;
      if (url == null || url.isEmpty) continue;
      if (!url.toLowerCase().contains('.mp4')) continue;
      if (!seenUrls.add(url)) continue;

      final w = (val['width'] as num?)?.toInt();
      final h = (val['height'] as num?)?.toInt();
      variants.add(
        MediaVariant(
          url: url,
          label: _videoLabel(entry.key, w, h),
          extension: 'mp4',
          mimeType: 'video/mp4',
          width: w,
          height: h,
        ),
      );
    }

    if (variants.isEmpty) return null;
    variants.sort((a, b) {
      final bPx = (b.width ?? 0) * (b.height ?? 0);
      final aPx = (a.width ?? 0) * (a.height ?? 0);
      return bPx.compareTo(aPx);
    });

    return ExtractedMediaItem(
      id: id,
      kind: DownloadedMediaKind.video,
      thumbnailUrl: thumb,
      durationMs: durationMs,
      likelyHasAudio: true,
      variants: variants,
    );
  }

  static ExtractedMediaItem? _imagesMapToItem(dynamic imagesObj, String id) {
    if (imagesObj is! Map<String, dynamic>) return null;
    final orig = imagesObj['orig'] ?? imagesObj['originals'] ?? imagesObj['736x'] ?? imagesObj['564x'];
    if (orig is Map<String, dynamic>) {
      return _specToImageItem(orig, id, thumbUrl: _extractBestThumbUrl(imagesObj));
    }
    return null;
  }

  static ExtractedMediaItem? _specToImageItem(
    Map<String, dynamic> spec,
    String id, {
    String? thumbUrl,
  }) {
    final rawUrl = spec['url'] as String?;
    if (rawUrl == null || !rawUrl.startsWith('https://')) return null;
    final url = upgradePinimgUrl(rawUrl);
    final lower = url.toLowerCase();
    final isGif = lower.endsWith('.gif');
    final ext = isGif ? 'gif' : (lower.endsWith('.png') ? 'png' : 'jpg');
    return ExtractedMediaItem(
      id: id,
      kind: isGif ? DownloadedMediaKind.gif : DownloadedMediaKind.image,
      thumbnailUrl: thumbUrl ?? rawUrl,
      variants: [
        MediaVariant(
          url: url,
          label: isGif ? 'GIF' : 'Original',
          extension: ext,
          mimeType: isGif ? 'image/gif' : (ext == 'png' ? 'image/png' : 'image/jpeg'),
          width: (spec['width'] as num?)?.toInt(),
          height: (spec['height'] as num?)?.toInt(),
        ),
      ],
    );
  }

  static String? _extractBestThumbUrl(dynamic imagesObj) {
    if (imagesObj is! Map<String, dynamic>) return null;
    for (final key in const ['736x', '564x', '474x', '236x', 'orig']) {
      final entry = imagesObj[key];
      if (entry is Map<String, dynamic> && entry['url'] is String) {
        return entry['url'] as String;
      }
    }
    return null;
  }

  static String _videoLabel(String key, int? w, int? h) {
    if (w != null && h != null && w > 0 && h > 0) {
      final shortSide = w < h ? w : h;
      if (shortSide >= 1080) return 'Full HD ${shortSide}p';
      if (shortSide >= 720) return 'HD ${shortSide}p';
      if (shortSide >= 480) return 'SD ${shortSide}p';
      return '${shortSide}p';
    }
    return key.replaceFirst('V_', '');
  }

  static int _videoUrlScore(String url) {
    if (url.contains('1080')) return 1080;
    if (url.contains('720')) return 720;
    if (url.contains('480')) return 480;
    if (url.contains('360')) return 360;
    return 0;
  }

  static String _videoLabelFromUrl(String url) {
    if (url.contains('1080')) return 'Full HD 1080p';
    if (url.contains('720')) return 'HD 720p';
    if (url.contains('480')) return 'SD 480p';
    return 'MP4';
  }

  static String? _extractMeta(String html, String property) {
    final p1 = RegExp(
      '<meta[^>]+(?:property|name)=["\']${RegExp.escape(property)}["\'][^>]+content=["\']([^"\']+)["\']',
      caseSensitive: false,
    ).firstMatch(html);
    if (p1 != null) return p1.group(1);
    final p2 = RegExp(
      '<meta[^>]+content=["\']([^"\']+)["\'][^>]+(?:property|name)=["\']${RegExp.escape(property)}["\']',
      caseSensitive: false,
    ).firstMatch(html);
    return p2?.group(1);
  }

  static String? _extractTitleTag(String html) {
    return RegExp(r'<title[^>]*>([^<]+)</title>', caseSensitive: false).firstMatch(html)?.group(1);
  }

  static String? _decodeHtmlEntities(String? input) {
    if (input == null) return null;
    return input
        .replaceAll('&amp;', '&')
        .replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'")
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .trim();
  }

  static String? _cleanTitle(String? raw) {
    if (raw == null) return null;
    final cleaned = raw
        .replaceAll(RegExp(r'\s*[-|]\s*Pinterest.*$', caseSensitive: false), '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (cleaned.isEmpty || cleaned.toLowerCase() == 'pinterest') return null;
    return cleaned.length > 90 ? '${cleaned.substring(0, 90)}...' : cleaned;
  }

  static Future<Uri> _resolvePinIt(Uri initial, HttpClient client) async {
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
        if (!isPinterestUrl(next)) {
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

  static Future<String> _fetchHtml(HttpClient client, Uri initialUri) async {
    Uri current = initialUri;
    for (int i = 0; i < _maxRedirects; i++) {
      final request = await client.getUrl(current).timeout(_timeout);
      request.followRedirects = false;
      request.headers.set(HttpHeaders.userAgentHeader, _browserUserAgent);
      request.headers.set(HttpHeaders.acceptHeader, 'text/html,application/xhtml+xml');
      request.headers.set(HttpHeaders.acceptLanguageHeader, 'es-ES,es;q=0.9,en;q=0.8');
      final response = await request.close().timeout(_timeout);

      if (response.isRedirect) {
        final loc = response.headers.value(HttpHeaders.locationHeader);
        await response.drain<void>();
        if (loc == null) break;
        final next = current.resolve(loc);
        if (!isPinterestUrl(next)) {
          throw SocialMediaException(
            SocialMediaErrorCode.unsupportedHost,
            'Blocked redirect to ${next.host}',
          );
        }
        current = next;
        continue;
      }

      if (response.statusCode == 404) {
        await response.drain<void>();
        throw const SocialMediaException(SocialMediaErrorCode.notFound, 'Pin not found');
      }
      if (response.statusCode < 200 || response.statusCode >= 300) {
        await response.drain<void>();
        throw SocialMediaException(
          SocialMediaErrorCode.networkError,
          'Pinterest returned HTTP ${response.statusCode}',
        );
      }

      final bytes = <int>[];
      await for (final chunk in response.timeout(_timeout)) {
        bytes.addAll(chunk);
        if (bytes.length > _maxHtmlBytes) break;
      }
      return utf8.decode(bytes, allowMalformed: true);
    }
    throw const SocialMediaException(SocialMediaErrorCode.networkError, 'Too many redirects');
  }
}
