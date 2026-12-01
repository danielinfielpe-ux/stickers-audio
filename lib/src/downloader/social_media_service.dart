import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:stickers/src/downloader/instagram_extractor.dart';
import 'package:stickers/src/downloader/pinterest_extractor.dart';
import 'package:stickers/src/downloader/social_media_models.dart';
import 'package:stickers/src/downloader/tiktok_extractor.dart';
import 'package:stickers/src/downloader/twitter_extractor.dart';
import 'package:stickers/src/globals.dart';
import 'package:stickers/src/util.dart';

const _methodsChannel = MethodChannel('de.loicezt.stickers/methods');

/// Coordinates URL detection, extraction, secure media download, native device saving,
/// video probing/frame capture, and recent link persistence for X/Twitter, Pinterest, TikTok & Instagram.
class SocialMediaService {
  static const int maxDownloadBytes = 80 * 1024 * 1024;
  static const int maxSoundStickerDurationMs = 60000;
  static const int maxSilentStickerDurationMs = 10000;
  static const int maxStickerSourceVideoDurationMs = 10 * 60 * 1000;

  static const Duration _timeout = Duration(seconds: 25);
  static const int _maxRedirects = 4;
  static const String _recentLinksKey = 'recent_downloader_links';
  static const String _userAgent =
      'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/126.0.0.0 Mobile Safari/537.36';

  static const Set<String> _allowedCdnHosts = {
    'pbs.twimg.com',
    'video.twimg.com',
    'ton.twimg.com',
    'fxtwitter.com',
    'd.fxtwitter.com',
    'vxtwitter.com',
    'i.pinimg.com',
    'v1.pinimg.com',
    'v.pinimg.com',
    'tikwm.com',
    'www.tikwm.com',
    'instagram.com',
    'www.instagram.com',
  };

  static const List<String> _allowedCdnSuffixes = [
    '.pinimg.com',
    '.tiktokcdn.com',
    '.tiktokcdn-us.com',
    '.tiktokcdn-eu.com',
    '.tiktokv.com',
    '.tikwm.com',
    '.ibytedtos.com',
    '.byteoversea.com',
    '.muscdn.com',
    '.cdninstagram.com',
    '.fbcdn.net',
  ];

  static final RegExp _urlInTextRegex = RegExp(
    r'https?://[^\s<>"{}|\\^`\[\]]+',
    caseSensitive: false,
  );

  /// Extracts the first supported social URL from arbitrary text (e.g. share text).
  static String? extractSupportedUrl(String rawText) {
    final trimmed = rawText.trim();
    if (trimmed.isEmpty) return null;

    for (final match in _urlInTextRegex.allMatches(trimmed)) {
      final candidate = _cleanTrailingPunctuation(match.group(0)!);
      final normalized = _normalizeHttpsUri(candidate);
      if (normalized == null) continue;
      if (TwitterExtractor.isTwitterUrl(normalized) ||
          PinterestExtractor.isPinterestUrl(normalized) ||
          TikTokExtractor.isTikTokUrl(normalized) ||
          InstagramExtractor.isInstagramUrl(normalized)) {
        return normalized.toString();
      }
    }
    return null;
  }

  /// Detects which supported platform a URL (or shared text) belongs to.
  static SocialPlatform? detectPlatform(String rawText) {
    final extracted = extractSupportedUrl(rawText);
    if (extracted == null) return null;
    final uri = Uri.tryParse(extracted);
    if (uri == null) return null;
    if (TwitterExtractor.isTwitterUrl(uri)) return SocialPlatform.twitter;
    if (PinterestExtractor.isPinterestUrl(uri)) return SocialPlatform.pinterest;
    if (TikTokExtractor.isTikTokUrl(uri)) return SocialPlatform.tiktok;
    if (InstagramExtractor.isInstagramUrl(uri)) return SocialPlatform.instagram;
    return null;
  }

  static Uri? _normalizeHttpsUri(String raw) {
    final parsed = Uri.tryParse(raw.trim());
    if (parsed == null || !parsed.isAbsolute) return null;
    final scheme = parsed.scheme.toLowerCase();
    if (scheme != 'https' && scheme != 'http') return null;
    if (parsed.userInfo.isNotEmpty) return null;
    if (parsed.hasPort && parsed.port != 443 && parsed.port != 80) return null;
    final host = parsed.host.toLowerCase();
    if (host.isEmpty) return null;
    return parsed.replace(scheme: 'https', port: parsed.hasPort ? 443 : null);
  }

  static String _cleanTrailingPunctuation(String url) {
    return url.replaceFirst(RegExp(r'[),.;!?]+$'), '');
  }

  static bool isAllowedMediaHost(Uri uri) {
    if (uri.scheme.toLowerCase() != 'https') return false;
    final host = uri.host.toLowerCase();
    return _allowedCdnHosts.contains(host) || _allowedCdnSuffixes.any(host.endsWith);
  }

  static String? _refererForMediaHost(String host) {
    final lower = host.toLowerCase();
    if (lower.contains('tiktok') || lower.contains('tikwm') || lower.contains('byted') || lower.contains('muscdn')) {
      return 'https://www.tiktok.com/';
    }
    if (lower.contains('instagram') || lower.contains('fbcdn')) {
      return 'https://www.instagram.com/';
    }
    return null;
  }

  /// Parses and fetches media metadata from an X/Twitter, Pinterest, TikTok, or Instagram URL.
  static Future<ExtractedPost> fetchPost(String rawInput) async {
    final extracted = extractSupportedUrl(rawInput);
    if (extracted == null) {
      final anyUri = Uri.tryParse(rawInput.trim());
      if (anyUri != null && anyUri.isAbsolute) {
        throw const SocialMediaException(
          SocialMediaErrorCode.unsupportedHost,
          'Only X / Twitter, Pinterest, TikTok, and Instagram links are supported',
        );
      }
      throw const SocialMediaException(
        SocialMediaErrorCode.invalidUrl,
        'Enter a valid X, Pinterest, TikTok, or Instagram URL',
      );
    }

    final uri = Uri.parse(extracted);
    final client = HttpClient()..connectionTimeout = _timeout;
    try {
      if (TwitterExtractor.isTwitterUrl(uri)) {
        return await TwitterExtractor.extract(uri, client);
      }
      if (PinterestExtractor.isPinterestUrl(uri)) {
        return await PinterestExtractor.extract(uri, client);
      }
      if (TikTokExtractor.isTikTokUrl(uri)) {
        return await TikTokExtractor.extract(uri, client);
      }
      if (InstagramExtractor.isInstagramUrl(uri)) {
        return await InstagramExtractor.extract(uri, client);
      }
      throw const SocialMediaException(
        SocialMediaErrorCode.unsupportedHost,
        'Only X / Twitter, Pinterest, TikTok, and Instagram links are supported',
      );
    } on TimeoutException {
      throw const SocialMediaException(SocialMediaErrorCode.timeout, 'Connection timed out');
    } on SocketException catch (e) {
      throw SocialMediaException(SocialMediaErrorCode.networkError, e.message);
    } finally {
      client.close(force: true);
    }
  }

  /// Downloads [variant] into [mediaCacheDir] with streaming progress and host allowlist checks.
  static Future<DownloadedMediaFile> downloadVariant(
    MediaVariant variant,
    DownloadedMediaKind kind, {
    void Function(int received, int? total)? onProgress,
  }) async {
    final initialUri = _normalizeHttpsUri(variant.url);
    if (initialUri == null || !isAllowedMediaHost(initialUri)) {
      throw SocialMediaException(
        SocialMediaErrorCode.unsupportedHost,
        'Media host not allowed: ${initialUri?.host ?? variant.url}',
      );
    }

    final client = HttpClient()..connectionTimeout = _timeout;
    try {
      Uri current = initialUri;
      for (int redirects = 0; redirects <= _maxRedirects; redirects++) {
        final request = await client.getUrl(current).timeout(_timeout);
        request.followRedirects = false;
        request.headers.set(HttpHeaders.userAgentHeader, _userAgent);
        final referer = _refererForMediaHost(current.host);
        if (referer != null) {
          request.headers.set(HttpHeaders.refererHeader, referer);
        }
        final response = await request.close().timeout(_timeout);

        if (response.isRedirect && response.headers.value(HttpHeaders.locationHeader) != null) {
          final loc = response.headers.value(HttpHeaders.locationHeader)!;
          await response.drain<void>();
          if (redirects == _maxRedirects) {
            throw const SocialMediaException(SocialMediaErrorCode.networkError, 'Too many redirects');
          }
          final next = _normalizeHttpsUri(current.resolve(loc).toString());
          if (next == null || !isAllowedMediaHost(next)) {
            throw const SocialMediaException(SocialMediaErrorCode.unsupportedHost, 'Redirect host blocked');
          }
          current = next;
          continue;
        }

        if (response.statusCode < 200 || response.statusCode >= 300) {
          await response.drain<void>();
          throw SocialMediaException(
            SocialMediaErrorCode.networkError,
            'Media CDN returned HTTP ${response.statusCode}',
          );
        }

        final contentLength = response.contentLength;
        if (contentLength > maxDownloadBytes) {
          await response.drain<void>();
          throw const SocialMediaException(
            SocialMediaErrorCode.fileTooLarge,
            'Media file exceeds 80 MB limit',
          );
        }

        await Directory(mediaCacheDir).create(recursive: true);
        final tempPath = '$mediaCacheDir/dl_${uid()}.${variant.extension}';
        final tempFile = File(tempPath);
        final sink = tempFile.openWrite();
        int received = 0;
        try {
          await for (final chunk in response.timeout(_timeout)) {
            received += chunk.length;
            if (received > maxDownloadBytes) {
              throw const SocialMediaException(
                SocialMediaErrorCode.fileTooLarge,
                'Media file exceeds 80 MB limit',
              );
            }
            sink.add(chunk);
            onProgress?.call(received, contentLength > 0 ? contentLength : null);
          }
          await sink.flush();
          await sink.close();
        } catch (e) {
          await sink.close();
          try {
            if (await tempFile.exists()) await tempFile.delete();
          } catch (_) {}
          rethrow;
        }

        if (received == 0) {
          try {
            await tempFile.delete();
          } catch (_) {}
          throw const SocialMediaException(SocialMediaErrorCode.networkError, 'Downloaded file is empty');
        }

        final header = await _readMagicHeader(tempFile);
        final resolved = _resolveActualFormat(header, variant.extension, variant.mimeType, kind);
        var finalPath = tempPath;
        if (resolved.ext != variant.extension) {
          final renamed = '$mediaCacheDir/dl_${uid()}.${resolved.ext}';
          await tempFile.rename(renamed);
          finalPath = renamed;
        }

        final id = uid();
        return DownloadedMediaFile(
          filePath: finalPath,
          kind: kind,
          extension: resolved.ext,
          mimeType: resolved.mime,
          fileName: 'sticker_${id.substring(0, 8)}.${resolved.ext}',
          sizeBytes: received,
        );
      }
      throw const SocialMediaException(SocialMediaErrorCode.networkError, 'Download failed');
    } on TimeoutException {
      throw const SocialMediaException(SocialMediaErrorCode.timeout, 'Download timed out');
    } on SocketException catch (e) {
      throw SocialMediaException(SocialMediaErrorCode.networkError, e.message);
    } finally {
      client.close(force: true);
    }
  }

  static Future<List<int>> _readMagicHeader(File file) async {
    final raf = await file.open();
    try {
      return await raf.read(16);
    } finally {
      await raf.close();
    }
  }

  static ({String ext, String mime}) _resolveActualFormat(
    List<int> header,
    String defaultExt,
    String defaultMime,
    DownloadedMediaKind kind,
  ) {
    if (header.length >= 6) {
      final ascii6 = String.fromCharCodes(header.take(6));
      if (ascii6 == 'GIF87a' || ascii6 == 'GIF89a') {
        return (ext: 'gif', mime: 'image/gif');
      }
    }
    if (header.length >= 12) {
      final ftyp = String.fromCharCodes(header.sublist(4, 8));
      if (ftyp == 'ftyp') {
        return (ext: 'mp4', mime: 'video/mp4');
      }
      if (String.fromCharCodes(header.take(4)) == 'RIFF' && String.fromCharCodes(header.sublist(8, 12)) == 'WEBP') {
        return (ext: 'webp', mime: 'image/webp');
      }
    }
    if (header.length >= 4 && header[0] == 0x89 && header[1] == 0x50 && header[2] == 0x4E && header[3] == 0x47) {
      return (ext: 'png', mime: 'image/png');
    }
    if (header.length >= 3 && header[0] == 0xFF && header[1] == 0xD8 && header[2] == 0xFF) {
      return (ext: 'jpg', mime: 'image/jpeg');
    }
    return (ext: defaultExt, mime: defaultMime);
  }

  /// Saves [file] to Android MediaStore (Gallery/Downloads on API 29+) or falls back to Share sheet.
  static Future<bool> saveToDevice(DownloadedMediaFile file) async {
    try {
      final res = await _methodsChannel.invokeMapMethod<String, dynamic>('saveMediaToDownloads', {
        'sourcePath': file.filePath,
        'fileName': file.fileName,
        'mimeType': file.mimeType,
      });
      if (res?['saved'] == true) {
        return true;
      }
    } on MissingPluginException {
      // Fall through to share sheet fallback.
    }
    await SharePlus.instance.share(ShareParams(files: [XFile(file.filePath)]));
    return false;
  }

  /// Probes duration and dimensions of a local video via Android MediaMetadataRetriever.
  static Future<({int durationMs, int width, int height})> probeVideoInfo(String path) async {
    final res = await _methodsChannel.invokeMapMethod<String, dynamic>('probeVideoInfo', {'path': path});
    return (
      durationMs: (res?['durationMs'] as num?)?.toInt() ?? 0,
      width: (res?['width'] as num?)?.toInt() ?? 0,
      height: (res?['height'] as num?)?.toInt() ?? 0,
    );
  }

  /// Extracts a single PNG frame from a video at [timeMs] into [mediaCacheDir].
  static Future<String> extractVideoFrame(String path, {int timeMs = 0}) async {
    await Directory(mediaCacheDir).create(recursive: true);
    final outPath = '$mediaCacheDir/frame_${uid()}.png';
    final res = await _methodsChannel.invokeMethod<String>('extractVideoFrame', {
      'path': path,
      'outputPath': outPath,
      'timeMs': timeMs,
    });
    if (res == null || res.isEmpty) {
      throw Exception('Failed to extract video frame');
    }
    return res;
  }

  static Future<List<RecentDownloaderLink>> loadRecentLinks() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_recentLinksKey);
      if (raw == null || raw.isEmpty) return const [];
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      return decoded
          .whereType<Map<String, dynamic>>()
          .map(RecentDownloaderLink.fromJson)
          .where((e) => e.url.isNotEmpty)
          .toList();
    } catch (_) {
      return const [];
    }
  }

  static Future<void> saveRecentLink(ExtractedPost post) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final current = await loadRecentLinks();
      final entry = RecentDownloaderLink(
        url: post.sourceUrl,
        platform: post.platform,
        title: post.title ?? post.author,
        timestampMs: DateTime.now().millisecondsSinceEpoch,
      );
      final updated = [
        entry,
        ...current.where((e) => e.url != post.sourceUrl),
      ].take(5).toList();
      await prefs.setString(_recentLinksKey, jsonEncode(updated.map((e) => e.toJson()).toList()));
    } catch (_) {}
  }
}
