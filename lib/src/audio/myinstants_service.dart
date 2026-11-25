import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:stickers/src/globals.dart';
import 'package:stickers/src/util.dart';

class MyInstantsDownload {
  final String? title;
  final String filePath;
  final String mediaUrl;

  const MyInstantsDownload({
    required this.title,
    required this.filePath,
    required this.mediaUrl,
  });
}

/// Safe MyInstants URL validator and downloader ported from StikSound's provider policy:
/// - HTTPS only, port 443, no userinfo
/// - Host allowlist: myinstants.com and www.myinstants.com
/// - Maximum 2 redirects (re-validated against the allowlist)
/// - Maximum 25 MB download size and 20s timeout
class MyInstantsService {
  static const Set<String> _allowedHosts = {'myinstants.com', 'www.myinstants.com'};
  static const int _maxRedirects = 2;
  static const int _maxBytes = 25 * 1024 * 1024;
  static const Duration _timeout = Duration(seconds: 20);

  static final RegExp _primaryButtonRegex = RegExp(
    r'''id=["']instant-page-button(?:-element)?["'][^>]*?(?:data-url|onclick)=["'][^"']*?(/media/sounds/[A-Za-z0-9._~!$&'()*+,;=:@%/-]+\.(?:mp3|wav|ogg|m4a))''',
    caseSensitive: false,
  );
  static final RegExp _downloadLinkRegex = RegExp(
    r'''href=["'](/media/sounds/[A-Za-z0-9._~!$&'()*+,;=:@%/-]+\.(?:mp3|wav|ogg|m4a))["'][^>]*?download''',
    caseSensitive: false,
  );
  static final RegExp _mediaPathRegex = RegExp(
    r'''(?:https://(?:www\.)?myinstants\.com)?(/media/sounds/[A-Za-z0-9._~!$&'()*+,;=:@%/-]+\.(?:mp3|wav|ogg|m4a))(?:\?[^"'\s<>)]*)?''',
    caseSensitive: false,
  );
  static final RegExp _ogTitleRegex = RegExp(
    r'''<meta\s+[^>]*property=["']og:title["'][^>]*content=["']([^"']+)["'][^>]*>''',
    caseSensitive: false,
  );
  static final RegExp _ogTitleRevRegex = RegExp(
    r'''<meta\s+[^>]*content=["']([^"']+)["'][^>]*property=["']og:title["'][^>]*>''',
    caseSensitive: false,
  );
  static final RegExp _titleTagRegex = RegExp(r'<title[^>]*>([^<]+)</title>', caseSensitive: false);
  static final RegExp _directAudioPath = RegExp(r'^/media/sounds/.+\.(mp3|wav|ogg|m4a)$', caseSensitive: false);

  static Uri validateUrl(String rawUrl) {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) {
      throw const FormatException('Empty URL');
    }
    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.isAbsolute) {
      throw const FormatException('Invalid URL');
    }
    if (uri.scheme.toLowerCase() != 'https') {
      throw const FormatException('Only HTTPS MyInstants URLs are allowed');
    }
    if (uri.userInfo.isNotEmpty) {
      throw const FormatException('Credentials in URL are not allowed');
    }
    if (uri.hasPort && uri.port != 443) {
      throw const FormatException('Only port 443 is allowed');
    }
    final host = uri.host.toLowerCase();
    if (!_allowedHosts.contains(host)) {
      throw FormatException('Host "$host" is not a valid MyInstants domain');
    }
    return uri;
  }

  static ({String? title, Uri mediaUrl}) extractFromHtml(String html) {
    final match = _primaryButtonRegex.firstMatch(html) ??
        _downloadLinkRegex.firstMatch(html) ??
        _mediaPathRegex.firstMatch(html);
    if (match == null || match.group(1) == null) {
      throw const FormatException('Could not find a sound file on this MyInstants page');
    }
    final mediaUri = validateUrl('https://www.myinstants.com${match.group(1)}');
    final rawTitle = _ogTitleRegex.firstMatch(html)?.group(1) ??
        _ogTitleRevRegex.firstMatch(html)?.group(1) ??
        _titleTagRegex.firstMatch(html)?.group(1);
    return (title: _cleanTitle(rawTitle), mediaUrl: mediaUri);
  }

  static Future<MyInstantsDownload> downloadSound(String rawUrl) async {
    final uri = validateUrl(rawUrl);
    final client = HttpClient()..connectionTimeout = _timeout;
    try {
      Uri mediaUri;
      String? title;

      if (_directAudioPath.hasMatch(uri.path)) {
        mediaUri = uri;
        title = uri.pathSegments.isNotEmpty ? uri.pathSegments.last : null;
      } else {
        final htmlBytes = await _fetchBytes(client, uri);
        final html = utf8.decode(htmlBytes, allowMalformed: true);
        final extracted = extractFromHtml(html);
        mediaUri = extracted.mediaUrl;
        title = extracted.title;
      }

      final audioBytes = await _fetchBytes(client, mediaUri);
      if (audioBytes.isEmpty) {
        throw const HttpException('Downloaded audio file is empty');
      }
      final extMatch = RegExp(r'\.(mp3|wav|ogg|m4a)$', caseSensitive: false).firstMatch(mediaUri.path);
      final ext = extMatch?.group(1)?.toLowerCase() ?? 'mp3';
      await Directory(mediaCacheDir).create(recursive: true);
      final file = File('$mediaCacheDir/myinstants_${uid()}.$ext');
      await file.writeAsBytes(audioBytes, flush: true);

      return MyInstantsDownload(
        title: title,
        filePath: file.path,
        mediaUrl: mediaUri.toString(),
      );
    } finally {
      client.close(force: true);
    }
  }

  static Future<List<int>> _fetchBytes(HttpClient client, Uri initialUri) async {
    Uri current = initialUri;
    for (int redirects = 0; redirects <= _maxRedirects; redirects++) {
      final request = await client.getUrl(current).timeout(_timeout);
      request.followRedirects = false;
      request.headers.set(HttpHeaders.userAgentHeader, 'StickersApp/1.4 (Android)');
      final response = await request.close().timeout(_timeout);

      if (response.isRedirect && response.headers.value(HttpHeaders.locationHeader) != null) {
        await response.drain<void>();
        if (redirects == _maxRedirects) {
          throw const HttpException('Too many redirects');
        }
        final location = response.headers.value(HttpHeaders.locationHeader)!;
        current = validateUrl(current.resolve(location).toString());
        continue;
      }

      if (response.statusCode < 200 || response.statusCode >= 300) {
        await response.drain<void>();
        throw HttpException('MyInstants returned HTTP ${response.statusCode}');
      }

      final contentLength = response.contentLength;
      if (contentLength > _maxBytes) {
        await response.drain<void>();
        throw const FormatException('Audio file exceeds 25 MB limit');
      }

      final chunks = <int>[];
      await for (final chunk in response.timeout(_timeout)) {
        chunks.addAll(chunk);
        if (chunks.length > _maxBytes) {
          throw const FormatException('Audio file exceeds 25 MB limit');
        }
      }
      return chunks;
    }
    throw const HttpException('Failed to fetch from MyInstants');
  }

  static String? _cleanTitle(String? rawTitle) {
    if (rawTitle == null) return null;
    final decoded = rawTitle
        .replaceAll('&amp;', '&')
        .replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'")
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll(RegExp(r'\s*[-|]\s*(?:Myinstants|Bot[oó]n de sonido|Instant Sound Button|Sound Button).*$', caseSensitive: false), '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (decoded.isEmpty) return null;
    return decoded.length > 120 ? decoded.substring(0, 120) : decoded;
  }
}
