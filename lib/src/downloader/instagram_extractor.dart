import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:stickers/src/downloader/social_media_models.dart';

/// Extracts photos, Reels/videos, and multi-slide carousels from Instagram links
/// using Instagram's logged-out Polaris GraphQL API (`PolarisLoggedOutDesktopWWWPostRootContentQuery`)
/// with HTML hydration JSON and OpenGraph fallbacks.
class InstagramExtractor {
  static const Set<String> _instagramHosts = {
    'instagram.com',
    'www.instagram.com',
    'm.instagram.com',
    'ddinstagram.com',
    'www.ddinstagram.com',
    'kkinstagram.com',
    'www.kkinstagram.com',
    'eeinstagram.com',
    'www.eeinstagram.com',
    'instagramez.com',
    'www.instagramez.com',
  };

  static const String _browserUserAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';
  static const String _igAppId = '936619743392459';
  static const String _asbdId = '359341';
  static const String _polarisDocId = '27130156389949648';
  static const String _polarisFriendlyName = 'PolarisLoggedOutDesktopWWWPostRootContentQuery';
  static const String _shortcodeAlphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';
  static const Duration _timeout = Duration(seconds: 25);
  static const int _maxHtmlBytes = 6 * 1024 * 1024;
  static const int _maxRedirects = 5;

  static final RegExp _shortcodeRegex = RegExp(
    r'^/(?:[A-Za-z0-9._]+/)?(?:p|reel|reels|tv)/([A-Za-z0-9_-]+)',
    caseSensitive: false,
  );
  static final RegExp _lsdTokenRegex = RegExp(r'"LSD",\[\],\{"token":"([^"]+)"');
  static final RegExp _eqmcRegex = RegExp(
    r'''<script[^>]*id=["']__eqmc["'][^>]*>([\s\S]*?)</script>''',
    caseSensitive: false,
  );
  static final RegExp _sjsScriptRegex = RegExp(
    r'''<script[^>]*type=["']application/json["'][^>]*>([\s\S]*?)</script>''',
    caseSensitive: false,
  );
  static final RegExp _embedImgRegex = RegExp(
    r'''<img[^>]*class=["'][^"']*EmbeddedMediaImage[^"']*["'][^>]*src=["']([^"']+)["']''',
    caseSensitive: false,
  );
  static final RegExp _videoSrcRegex = RegExp(
    r'''<video[^>]*src=["']([^"']+)["']''',
    caseSensitive: false,
  );

  static bool isInstagramUrl(Uri uri) {
    if (uri.scheme.toLowerCase() != 'https') return false;
    return _instagramHosts.contains(uri.host.toLowerCase());
  }

  static String? parseShortcode(Uri uri) {
    final match = _shortcodeRegex.firstMatch(uri.path);
    return match?.group(1);
  }

  /// Decodes an Instagram shortcode into its numeric 64-bit media ID (`pk`).
  /// Private/long shortcodes (>28 chars) carry a 28-character suffix that is stripped first.
  static BigInt shortcodeToMediaId(String shortcode) {
    var code = shortcode.trim();
    if (code.length > 28) {
      code = code.substring(0, code.length - 28);
    }
    var id = BigInt.zero;
    final base = BigInt.from(64);
    for (int i = 0; i < code.length; i++) {
      final idx = _shortcodeAlphabet.indexOf(code[i]);
      if (idx < 0) {
        throw SocialMediaException(
          SocialMediaErrorCode.invalidUrl,
          'Invalid character in Instagram shortcode: ${code[i]}',
        );
      }
      id = id * base + BigInt.from(idx);
    }
    return id;
  }

  /// Extracts post, Reel, or carousel media from an Instagram URL (including `/share/` links).
  static Future<ExtractedPost> extract(Uri uri, HttpClient client) async {
    final cookies = <String, String>{};
    var resolved = uri;

    if (parseShortcode(resolved) == null && resolved.path.toLowerCase().startsWith('/share/')) {
      resolved = await _resolveShareRedirects(resolved, client, cookies);
    }

    final shortcode = parseShortcode(resolved);
    if (shortcode == null || shortcode.isEmpty) {
      throw const SocialMediaException(
        SocialMediaErrorCode.invalidUrl,
        'Could not find a post or Reel shortcode in this Instagram URL',
      );
    }

    final mediaId = shortcodeToMediaId(shortcode).toString();
    final canonicalUrl = 'https://www.instagram.com/p/$shortcode/';
    Object? lastError;

    // 1. Primary: Logged-out Polaris GraphQL API (works for photos, Reels, videos, and carousels).
    try {
      final post = await _extractViaPolarisGraphQl(
        client: client,
        cookies: cookies,
        shortcode: shortcode,
        mediaId: mediaId,
        canonicalUrl: canonicalUrl,
      );
      return post;
    } on SocialMediaException catch (e) {
      if (e.code == SocialMediaErrorCode.notFound) rethrow;
      lastError = e;
    } catch (e) {
      lastError = e;
    }

    // 2. Fallback: Main post HTML page (`data-sjs` JSON / OpenGraph).
    try {
      final html = await _getText(client, Uri.parse(canonicalUrl), cookies: cookies);
      return parseEmbedHtml(html, canonicalUrl);
    } on SocialMediaException catch (e) {
      lastError = e;
    } catch (e) {
      lastError = e;
    }

    // 3. Fallback: Embed endpoint HTML.
    try {
      final html = await _getText(client, Uri.parse('${canonicalUrl}embed/captioned/'), cookies: cookies);
      return parseEmbedHtml(html, canonicalUrl);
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

  static Future<ExtractedPost> _extractViaPolarisGraphQl({
    required HttpClient client,
    required Map<String, String> cookies,
    required String shortcode,
    required String mediaId,
    required String canonicalUrl,
  }) async {
    // Phase 1: Initialize session cookies & extract LSD token from homepage.
    final homeHtml = await _getText(
      client,
      Uri.parse('https://www.instagram.com/'),
      cookies: cookies,
    );
    var lsd = _extractLsdToken(homeHtml);

    // Phase 2: Accessibility check & csrftoken cookie setup.
    final rulingUri = Uri.parse(
      'https://www.instagram.com/api/v1/web/get_ruling_for_content/'
      '?content_type=MEDIA&target_id=$mediaId',
    );
    final rulingBody = await _getText(
      client,
      rulingUri,
      cookies: cookies,
      accept: '*/*',
      extraHeaders: const {
        'X-IG-App-ID': _igAppId,
        'X-ASBD-ID': _asbdId,
        'X-IG-WWW-Claim': '0',
        'Origin': 'https://www.instagram.com',
      },
    );
    if (rulingBody.trimLeft().startsWith('{')) {
      final rulingJson = jsonDecode(rulingBody);
      if (rulingJson is Map<String, dynamic> && rulingJson['status'] == 'fail') {
        final msg = (rulingJson['message'] as String?) ?? '';
        if (msg.toLowerCase().contains('cannot be found')) {
          throw const SocialMediaException(
            SocialMediaErrorCode.notFound,
            'Instagram post not found or private',
          );
        }
      }
    }

    // If LSD wasn't found on homepage, fetch post page once to extract it.
    if (lsd == null || lsd.isEmpty) {
      final postHtml = await _getText(client, Uri.parse(canonicalUrl), cookies: cookies);
      lsd = _extractLsdToken(postHtml);
    }

    final csrf = cookies['csrftoken'] ?? '';
    final variablesJson = jsonEncode({'media_id': mediaId});

    // Phase 3: POST PolarisLoggedOutDesktopWWWPostRootContentQuery to /api/graphql.
    final formBody = [
      if (lsd != null && lsd.isNotEmpty) 'lsd=${Uri.encodeQueryComponent(lsd)}',
      'fb_api_caller_class=RelayModern',
      'fb_api_req_friendly_name=$_polarisFriendlyName',
      'server_timestamps=true',
      'variables=${Uri.encodeQueryComponent(variablesJson)}',
      'doc_id=$_polarisDocId',
    ].join('&');

    final request = await client.postUrl(Uri.parse('https://www.instagram.com/api/graphql')).timeout(_timeout);
    request.headers.set(HttpHeaders.userAgentHeader, _browserUserAgent);
    request.headers.set(HttpHeaders.contentTypeHeader, 'application/x-www-form-urlencoded');
    request.headers.set(HttpHeaders.acceptHeader, '*/*');
    request.headers.set('X-IG-App-ID', _igAppId);
    request.headers.set('X-ASBD-ID', _asbdId);
    request.headers.set('X-IG-WWW-Claim', '0');
    request.headers.set('Origin', 'https://www.instagram.com');
    request.headers.set('Referer', canonicalUrl);
    request.headers.set('Sec-Fetch-Dest', 'empty');
    request.headers.set('Sec-Fetch-Mode', 'cors');
    request.headers.set('Sec-Fetch-Site', 'same-origin');
    request.headers.set('X-FB-Friendly-Name', _polarisFriendlyName);
    request.headers.set('X-Requested-With', 'XMLHttpRequest');
    if (csrf.isNotEmpty) request.headers.set('X-CSRFToken', csrf);
    if (lsd != null && lsd.isNotEmpty) request.headers.set('X-FB-LSD', lsd);
    if (cookies.isNotEmpty) {
      request.headers.set(HttpHeaders.cookieHeader, _formatCookies(cookies));
    }
    request.write(formBody);

    final response = await request.close().timeout(_timeout);
    _mergeCookies(cookies, response.cookies);
    final raw = await _readResponseUtf8(response);

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw SocialMediaException(
        SocialMediaErrorCode.networkError,
        'Instagram GraphQL returned HTTP ${response.statusCode}',
      );
    }

    if (!raw.trimLeft().startsWith('{')) {
      throw const SocialMediaException(
        SocialMediaErrorCode.networkError,
        'Instagram GraphQL returned non-JSON response',
      );
    }

    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic>) {
      throw const SocialMediaException(SocialMediaErrorCode.noMediaFound, 'Invalid Instagram JSON');
    }

    final data = decoded['data'];
    final xigMedia = data is Map<String, dynamic> ? data['xig_polaris_media'] : null;
    if (xigMedia is Map<String, dynamic>) {
      final inner = xigMedia['if_not_gated_logged_out'];
      if (inner is Map<String, dynamic>) {
        return parseGraphQlMedia(inner, canonicalUrl);
      }
      return parseGraphQlMedia(xigMedia, canonicalUrl);
    }

    final fallbackNode = _findMediaNode(decoded);
    if (fallbackNode != null) {
      return parseGraphQlMedia(fallbackNode, canonicalUrl);
    }

    throw const SocialMediaException(
      SocialMediaErrorCode.notFound,
      'Instagram post is unavailable or requires login',
    );
  }

  /// Parses an Instagram `shortcode_media`, `xdt_shortcode_media`, or `xig_polaris_media` node
  /// (supports single photos, Reels/videos, and mixed photo+video carousels).
  static ExtractedPost parseGraphQlMedia(Map<String, dynamic> rawNode, String sourceUrl) {
    final mediaNode = (rawNode['if_not_gated_logged_out'] is Map<String, dynamic>)
        ? rawNode['if_not_gated_logged_out'] as Map<String, dynamic>
        : rawNode;

    final owner = (mediaNode['owner'] as Map<String, dynamic>?) ?? (mediaNode['user'] as Map<String, dynamic>?);
    final username = owner?['username'] as String?;
    final author = (username != null && username.isNotEmpty) ? '@$username' : null;
    final title = _extractCaption(mediaNode);

    final items = <ExtractedMediaItem>[];

    // Classic sidecar carousel (`edge_sidecar_to_children.edges[].node`)
    final sidecar = mediaNode['edge_sidecar_to_children'];
    if (sidecar is Map<String, dynamic> && sidecar['edges'] is List) {
      final edges = sidecar['edges'] as List;
      for (int i = 0; i < edges.length; i++) {
        final edge = edges[i];
        final node = edge is Map<String, dynamic> ? edge['node'] : null;
        if (node is Map<String, dynamic>) {
          final item = _singleMediaNodeToItem(node, 'ig_sidecar_$i');
          if (item != null) items.add(item);
        }
      }
    }

    // Newer xdt / xig carousel schema (`carousel_media[]`)
    if (items.isEmpty && mediaNode['carousel_media'] is List) {
      final carousel = mediaNode['carousel_media'] as List;
      for (int i = 0; i < carousel.length; i++) {
        final slide = carousel[i];
        if (slide is Map<String, dynamic>) {
          final item = _singleMediaNodeToItem(slide, 'ig_carousel_$i');
          if (item != null) items.add(item);
        }
      }
    }

    // Single post or Reel
    if (items.isEmpty) {
      final single = _singleMediaNodeToItem(mediaNode, 'ig_single_0');
      if (single != null) items.add(single);
    }

    if (items.isEmpty) {
      throw const SocialMediaException(
        SocialMediaErrorCode.noMediaFound,
        'No downloadable photos or videos found in this Instagram post',
      );
    }

    return ExtractedPost(
      platform: SocialPlatform.instagram,
      sourceUrl: sourceUrl,
      author: author,
      title: title,
      items: items,
    );
  }

  /// Parses Instagram embed or post HTML (`gql_data`, `data-sjs` JSON, DOM tags, and OpenGraph).
  static ExtractedPost parseEmbedHtml(String html, String sourceUrl) {
    // Strategy A: Locate embedded `"shortcode_media": { ... }` or `"xdt_shortcode_media": { ... }`
    for (final marker in const ['"shortcode_media":', '"xdt_shortcode_media":', '"xig_polaris_media":']) {
      final extractedJson = _extractJsonObjectAfterMarker(html, marker);
      if (extractedJson != null) {
        try {
          final decoded = jsonDecode(extractedJson);
          if (decoded is Map<String, dynamic>) {
            return parseGraphQlMedia(decoded, sourceUrl);
          }
        } catch (_) {}
      }
    }

    // Strategy B: Scan <script type="application/json"> hydration blocks
    for (final match in _sjsScriptRegex.allMatches(html)) {
      final raw = match.group(1)?.trim();
      if (raw == null || raw.isEmpty) continue;
      if (!raw.contains('shortcode_media') &&
          !raw.contains('xig_polaris_media') &&
          !raw.contains('carousel_media') &&
          !raw.contains('video_versions')) {
        continue;
      }
      try {
        final decoded = jsonDecode(raw);
        final mediaNode = _findMediaNode(decoded);
        if (mediaNode != null) {
          return parseGraphQlMedia(mediaNode, sourceUrl);
        }
      } catch (_) {}
    }

    // Strategy C: DOM / OpenGraph fallback (embed HTML tags + og:video / og:image)
    final title = _cleanTitle(_decodeHtmlEntities(_extractMeta(html, 'og:title') ?? _extractTitleTag(html)));
    final ogVideo = _cleanMediaUrl(_extractMeta(html, 'og:video:secure_url') ?? _extractMeta(html, 'og:video'));
    final tagVideo = _cleanMediaUrl(_videoSrcRegex.firstMatch(html)?.group(1));
    final videoUrl = ogVideo ?? tagVideo;

    final ogImage = _cleanMediaUrl(_extractMeta(html, 'og:image'));
    final embedImg = _cleanMediaUrl(_embedImgRegex.firstMatch(html)?.group(1));
    final imageUrl = embedImg ?? ogImage;

    final items = <ExtractedMediaItem>[];
    if (videoUrl != null) {
      items.add(
        ExtractedMediaItem(
          id: 'ig_embed_vid',
          kind: DownloadedMediaKind.video,
          thumbnailUrl: imageUrl,
          likelyHasAudio: true,
          variants: [
            MediaVariant(
              url: videoUrl,
              label: 'MP4',
              extension: 'mp4',
              mimeType: 'video/mp4',
            ),
          ],
        ),
      );
    } else if (imageUrl != null) {
      final ext = _imageExtFromUrl(imageUrl);
      items.add(
        ExtractedMediaItem(
          id: 'ig_embed_img',
          kind: DownloadedMediaKind.image,
          thumbnailUrl: imageUrl,
          variants: [
            MediaVariant(
              url: imageUrl,
              label: 'Original',
              extension: ext,
              mimeType: ext == 'png' ? 'image/png' : (ext == 'webp' ? 'image/webp' : 'image/jpeg'),
            ),
          ],
        ),
      );
    }

    if (items.isEmpty) {
      throw const SocialMediaException(
        SocialMediaErrorCode.noMediaFound,
        'Could not extract media from this Instagram post (it may be private or require login)',
      );
    }

    return ExtractedPost(
      platform: SocialPlatform.instagram,
      sourceUrl: sourceUrl,
      title: title,
      items: items,
    );
  }

  static ExtractedMediaItem? _singleMediaNodeToItem(Map<String, dynamic> node, String id) {
    final dims = node['dimensions'] as Map<String, dynamic>?;
    final dimW = (dims?['width'] as num?)?.toInt() ?? (node['original_width'] as num?)?.toInt();
    final dimH = (dims?['height'] as num?)?.toInt() ?? (node['original_height'] as num?)?.toInt();

    final rawDurSec = (node['video_duration'] as num?)?.toDouble();
    final durationMs = rawDurSec != null && rawDurSec > 0 ? (rawDurSec * 1000).round() : null;

    // Video check: classic `video_url` or newer `video_versions` list.
    final videoVariants = <MediaVariant>[];
    final seenVideoUrls = <String>{};

    final videoVersions = node['video_versions'];
    if (videoVersions is List) {
      for (int i = 0; i < videoVersions.length; i++) {
        final v = videoVersions[i];
        if (v is! Map<String, dynamic>) continue;
        final url = _cleanMediaUrl(v['url'] as String?);
        if (url == null || !seenVideoUrls.add(url)) continue;
        final w = (v['width'] as num?)?.toInt() ?? dimW;
        final h = (v['height'] as num?)?.toInt() ?? dimH;
        final baseLabel = _videoLabel(w, h);
        final label = (baseLabel == 'MP4' && videoVersions.length > 1) ? (i == 0 ? 'HD' : 'MP4 #${i + 1}') : baseLabel;
        videoVariants.add(
          MediaVariant(
            url: url,
            label: label,
            extension: 'mp4',
            mimeType: 'video/mp4',
            width: w,
            height: h,
          ),
        );
      }
      videoVariants.sort((a, b) => ((b.width ?? 0) * (b.height ?? 0)).compareTo((a.width ?? 0) * (a.height ?? 0)));
    }

    final videoUrl = _cleanMediaUrl(node['video_url'] as String?);
    if (videoVariants.isEmpty && videoUrl != null) {
      videoVariants.add(
        MediaVariant(
          url: videoUrl,
          label: _videoLabel(dimW, dimH),
          extension: 'mp4',
          mimeType: 'video/mp4',
          width: dimW,
          height: dimH,
        ),
      );
    }

    final thumbUrl = _bestImageUrlFromNode(node);
    final typeName = (node['__typename'] as String?) ?? '';
    final isVideo =
        (node['is_video'] as bool?) == true ||
        (node['media_type'] as num?)?.toInt() == 2 ||
        typeName == 'XIGPolarisVideoMedia' ||
        videoVariants.isNotEmpty;

    if (isVideo && videoVariants.isNotEmpty) {
      return ExtractedMediaItem(
        id: id,
        kind: DownloadedMediaKind.video,
        thumbnailUrl: thumbUrl,
        durationMs: durationMs,
        likelyHasAudio: (node['has_audio'] as bool?) ?? true,
        variants: videoVariants,
      );
    }

    if (thumbUrl != null) {
      final ext = _imageExtFromUrl(thumbUrl);
      return ExtractedMediaItem(
        id: id,
        kind: DownloadedMediaKind.image,
        thumbnailUrl: thumbUrl,
        variants: [
          MediaVariant(
            url: thumbUrl,
            label: 'Original',
            extension: ext,
            mimeType: ext == 'png' ? 'image/png' : (ext == 'webp' ? 'image/webp' : 'image/jpeg'),
            width: dimW,
            height: dimH,
          ),
        ],
      );
    }
    return null;
  }

  static String? _bestImageUrlFromNode(Map<String, dynamic> node) {
    final displayUrl = _cleanMediaUrl(node['display_url'] as String?);
    if (displayUrl != null) return displayUrl;

    final resources = node['display_resources'];
    if (resources is List && resources.isNotEmpty) {
      Map<String, dynamic>? best;
      int bestWidth = -1;
      for (final r in resources) {
        if (r is! Map<String, dynamic>) continue;
        final w = (r['config_width'] as num?)?.toInt() ?? 0;
        if (w > bestWidth) {
          bestWidth = w;
          best = r;
        }
      }
      final src = _cleanMediaUrl(best?['src'] as String?);
      if (src != null) return src;
    }

    // Prefer largest candidate in `image_versions2.candidates` before `display_uri` (which is often 640px).
    final imageVersions = node['image_versions2'] as Map<String, dynamic>?;
    final candidates = imageVersions?['candidates'];
    if (candidates is List && candidates.isNotEmpty) {
      Map<String, dynamic>? best;
      int bestPx = -1;
      for (final c in candidates) {
        if (c is! Map<String, dynamic>) continue;
        final px = ((c['width'] as num?)?.toInt() ?? 0) * ((c['height'] as num?)?.toInt() ?? 0);
        if (px > bestPx) {
          bestPx = px;
          best = c;
        }
      }
      final candidateUrl = _cleanMediaUrl(best?['url'] as String?);
      if (candidateUrl != null) return candidateUrl;
    }

    return _cleanMediaUrl(node['display_uri'] as String?) ?? _cleanMediaUrl(node['thumbnail_src'] as String?);
  }

  static Map<String, dynamic>? _findMediaNode(dynamic node) {
    if (node is List) {
      for (final elem in node) {
        final found = _findMediaNode(elem);
        if (found != null) return found;
      }
      return null;
    }
    if (node is! Map<String, dynamic>) return null;

    if (node['xig_polaris_media'] is Map<String, dynamic>) {
      return node['xig_polaris_media'] as Map<String, dynamic>;
    }
    if (node['if_not_gated_logged_out'] is Map<String, dynamic>) {
      return node['if_not_gated_logged_out'] as Map<String, dynamic>;
    }
    if (node['shortcode_media'] is Map<String, dynamic>) {
      return node['shortcode_media'] as Map<String, dynamic>;
    }
    if (node['xdt_shortcode_media'] is Map<String, dynamic>) {
      return node['xdt_shortcode_media'] as Map<String, dynamic>;
    }
    if (node['carousel_media'] is List || node['video_versions'] is List || node['display_url'] is String) {
      return node;
    }
    for (final value in node.values) {
      if (value is Map || value is List) {
        final found = _findMediaNode(value);
        if (found != null) return found;
      }
    }
    return null;
  }

  static String? _extractLsdToken(String html) {
    final eqmcMatch = _eqmcRegex.firstMatch(html);
    if (eqmcMatch != null && eqmcMatch.group(1) != null) {
      try {
        final json = jsonDecode(eqmcMatch.group(1)!.trim());
        if (json is Map<String, dynamic> && json['l'] is String && (json['l'] as String).isNotEmpty) {
          return json['l'] as String;
        }
      } catch (_) {}
    }
    return _lsdTokenRegex.firstMatch(html)?.group(1);
  }

  static String? _extractJsonObjectAfterMarker(String html, String marker) {
    final markerIdx = html.indexOf(marker);
    if (markerIdx < 0) return null;
    final start = html.indexOf('{', markerIdx + marker.length);
    if (start < 0) return null;

    int depth = 0;
    bool inString = false;
    bool escaped = false;
    for (int i = start; i < html.length; i++) {
      final ch = html.codeUnitAt(i);
      if (escaped) {
        escaped = false;
        continue;
      }
      if (ch == 0x5C /* \ */ && inString) {
        escaped = true;
        continue;
      }
      if (ch == 0x22 /* " */ ) {
        inString = !inString;
        continue;
      }
      if (inString) continue;
      if (ch == 0x7B /* { */ ) {
        depth++;
      } else if (ch == 0x7D /* } */ ) {
        depth--;
        if (depth == 0) {
          return html.substring(start, i + 1);
        }
      }
    }
    return null;
  }

  static String? _extractCaption(Map<String, dynamic> mediaNode) {
    String? raw;
    final edgeCaption = mediaNode['edge_media_to_caption'];
    if (edgeCaption is Map<String, dynamic> && edgeCaption['edges'] is List) {
      final edges = edgeCaption['edges'] as List;
      if (edges.isNotEmpty && edges.first is Map<String, dynamic>) {
        final node = (edges.first as Map<String, dynamic>)['node'];
        if (node is Map<String, dynamic>) {
          raw = node['text'] as String?;
        }
      }
    }
    if (raw == null && mediaNode['caption'] is Map<String, dynamic>) {
      raw = (mediaNode['caption'] as Map<String, dynamic>)['text'] as String?;
    }
    if (raw == null && mediaNode['accessibility_caption'] is String) {
      raw = mediaNode['accessibility_caption'] as String?;
    }
    final cleaned = raw?.trim();
    if (cleaned == null || cleaned.isEmpty) return null;
    return cleaned.length > 90 ? '${cleaned.substring(0, 90)}...' : cleaned;
  }

  static String? _cleanMediaUrl(String? raw) {
    if (raw == null) return null;
    final unescaped = _decodeHtmlEntities(raw)!.replaceAll(r'\/', '/').replaceAll(r'\u0026', '&').trim();
    if (!unescaped.startsWith('http')) return null;
    return unescaped.startsWith('http://') ? 'https://${unescaped.substring(7)}' : unescaped;
  }

  static String _videoLabel(int? w, int? h) {
    if (w != null && h != null && w > 0 && h > 0) {
      final shortSide = w < h ? w : h;
      if (shortSide >= 1080) return 'Full HD ${shortSide}p';
      if (shortSide >= 720) return 'HD ${shortSide}p';
      if (shortSide >= 480) return 'SD ${shortSide}p';
      return '${shortSide}p';
    }
    return 'MP4';
  }

  static String _imageExtFromUrl(String url) {
    final path = (Uri.tryParse(url)?.path ?? url).toLowerCase();
    if (path.endsWith('.png')) return 'png';
    if (path.endsWith('.webp')) return 'webp';
    return 'jpg';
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
        .replaceAll(RegExp(r'\s*[-|•]\s*Instagram.*$', caseSensitive: false), '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (cleaned.isEmpty || cleaned.toLowerCase() == 'instagram') return null;
    return cleaned.length > 90 ? '${cleaned.substring(0, 90)}...' : cleaned;
  }

  static Future<Uri> _resolveShareRedirects(
    Uri initial,
    HttpClient client,
    Map<String, String> cookies,
  ) async {
    Uri current = initial;
    for (int i = 0; i < _maxRedirects; i++) {
      final request = await client.getUrl(current).timeout(_timeout);
      request.followRedirects = false;
      request.headers.set(HttpHeaders.userAgentHeader, _browserUserAgent);
      if (cookies.isNotEmpty) {
        request.headers.set(HttpHeaders.cookieHeader, _formatCookies(cookies));
      }
      final response = await request.close().timeout(_timeout);
      _mergeCookies(cookies, response.cookies);
      await response.drain<void>();
      if (response.isRedirect) {
        final loc = response.headers.value(HttpHeaders.locationHeader);
        if (loc == null) break;
        final next = current.resolve(loc);
        if (!isInstagramUrl(next)) break;
        current = next;
        if (parseShortcode(current) != null) return current;
        continue;
      }
      break;
    }
    return current;
  }

  static void _mergeCookies(Map<String, String> jar, List<Cookie> incoming) {
    for (final c in incoming) {
      if (c.value.isNotEmpty) {
        jar[c.name] = c.value;
      }
    }
  }

  static String _formatCookies(Map<String, String> jar) {
    return jar.entries.map((e) => '${e.key}=${e.value}').join('; ');
  }

  static Future<String> _readResponseUtf8(HttpClientResponse response) async {
    final bytes = <int>[];
    await for (final chunk in response.timeout(_timeout)) {
      bytes.addAll(chunk);
      if (bytes.length > _maxHtmlBytes) break;
    }
    return utf8.decode(bytes, allowMalformed: true);
  }

  static Future<String> _getText(
    HttpClient client,
    Uri uri, {
    required Map<String, String> cookies,
    String accept = 'text/html,application/xhtml+xml',
    Map<String, String> extraHeaders = const {},
  }) async {
    final request = await client.getUrl(uri).timeout(_timeout);
    request.headers.set(HttpHeaders.userAgentHeader, _browserUserAgent);
    request.headers.set(HttpHeaders.acceptHeader, accept);
    request.headers.set(HttpHeaders.acceptLanguageHeader, 'es-ES,es;q=0.9,en;q=0.8');
    if (cookies.isNotEmpty) {
      request.headers.set(HttpHeaders.cookieHeader, _formatCookies(cookies));
    }
    extraHeaders.forEach(request.headers.set);

    final response = await request.close().timeout(_timeout);
    _mergeCookies(cookies, response.cookies);
    if (response.statusCode == 404) {
      await response.drain<void>();
      throw const SocialMediaException(SocialMediaErrorCode.notFound, 'Instagram post not found');
    }
    final text = await _readResponseUtf8(response);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw SocialMediaException(
        SocialMediaErrorCode.networkError,
        'Instagram returned HTTP ${response.statusCode}',
      );
    }
    return text;
  }
}
