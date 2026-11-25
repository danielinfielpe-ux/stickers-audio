import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:stickers/src/audio/audio_service.dart';
import 'package:stickers/src/data/sticker.dart';
import 'package:stickers/src/data/storage.dart';
import 'package:stickers/src/globals.dart';
import 'package:stickers/src/util.dart';

class BridgeStatus {
  final bool connected;
  final String status;
  final String? phone;
  final bool hasQr;
  final String? pairingCode;
  final String? lastError;

  const BridgeStatus({
    required this.connected,
    required this.status,
    this.phone,
    this.hasQr = false,
    this.pairingCode,
    this.lastError,
  });

  factory BridgeStatus.fromJson(Map<String, dynamic> json) {
    return BridgeStatus(
      connected: (json['connected'] as bool?) ?? false,
      status: (json['status'] as String?) ?? 'unknown',
      phone: json['phone'] as String?,
      hasQr: (json['hasQr'] as bool?) ?? false,
      pairingCode: json['pairingCode'] as String?,
      lastError: json['lastError'] as String?,
    );
  }
}

class BridgeSendResult {
  final String messageId;
  final String chatJid;
  final int seconds;
  final int embeddedAudioBytes;

  const BridgeSendResult({
    required this.messageId,
    required this.chatJid,
    required this.seconds,
    required this.embeddedAudioBytes,
  });

  factory BridgeSendResult.fromJson(Map<String, dynamic> json) {
    return BridgeSendResult(
      messageId: (json['messageId'] as String?) ?? '',
      chatJid: (json['chatJid'] as String?) ?? '',
      seconds: (json['seconds'] as num?)?.toInt() ?? 1,
      embeddedAudioBytes: (json['embeddedAudioBytes'] as num?)?.toInt() ?? 0,
    );
  }
}

/// Client for the local `sound-bridge/` Baileys server that sends native WhatsApp
/// sound stickers (StickerMessage protobuf field 26) up to 60 seconds.
class WhatsAppBridgeService {
  static const Duration _timeout = Duration(seconds: 45);

  static String normalizeBaseUrl(String rawUrl) {
    var trimmed = rawUrl.trim();
    if (trimmed.isEmpty) {
      throw const FormatException('Bridge URL is empty');
    }
    if (!trimmed.startsWith('http://') && !trimmed.startsWith('https://')) {
      trimmed = 'http://$trimmed';
    }
    while (trimmed.endsWith('/')) {
      trimmed = trimmed.substring(0, trimmed.length - 1);
    }
    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.isAbsolute || uri.host.isEmpty) {
      throw const FormatException('Invalid bridge URL');
    }
    return trimmed;
  }

  static Future<BridgeStatus> getStatus(String rawBaseUrl, {String? token}) async {
    final baseUrl = normalizeBaseUrl(rawBaseUrl);
    final json = await _requestJson('GET', '$baseUrl/api/status', token: token);
    return BridgeStatus.fromJson(json);
  }

  static Future<String> requestPairingCode(
    String rawBaseUrl,
    String phoneNumber, {
    String? token,
  }) async {
    final baseUrl = normalizeBaseUrl(rawBaseUrl);
    final json = await _requestJson(
      'POST',
      '$baseUrl/api/pair',
      token: token,
      body: {'phoneNumber': phoneNumber.trim()},
    );
    if (json['alreadyConnected'] == true) {
      return '';
    }
    final code = json['pairingCode'] as String?;
    if (code == null || code.isEmpty) {
      throw Exception(json['error'] ?? 'Could not obtain pairing code');
    }
    return code;
  }

  static Future<BridgeSendResult> sendSoundSticker({
    required String rawBaseUrl,
    required Sticker sticker,
    String? token,
    String? targetPhone,
  }) async {
    if (!sticker.hasAudio || sticker.audioSource == null) {
      throw Exception('This sticker does not have audio attached');
    }
    final audioFile = File(sticker.audioSource!);
    if (!await audioFile.exists()) {
      throw FileSystemException('Audio file not found', sticker.audioSource);
    }

    final baseUrl = normalizeBaseUrl(rawBaseUrl);
    final durationMs = (sticker.audioDurationMs ?? 3000).clamp(100, maxSoundStickerMs);
    final seconds = (durationMs / 1000.0).ceil().clamp(1, 60);

    // Ensure static stickers are wrapped as 2-frame animated WebP so WhatsApp plays the audio cleanly
    final tempWebpPath = '$mediaCacheDir/bridge_${uid()}.webp';
    String webpToSend = sticker.source;
    try {
      webpToSend = await AudioService.prepareBridgeWebp(
        sourcePath: sticker.source,
        outputPath: tempWebpPath,
        durationMs: durationMs,
      );
      final webpBytes = await File(webpToSend).readAsBytes();
      final audioBytes = await audioFile.readAsBytes();
      final ext = extensionOf(audioFile.path).toLowerCase();
      final audioMimeType = ext == 'ogg' ? 'audio/ogg; codecs=opus' : 'audio/mp4';

      final json = await _requestJson(
        'POST',
        '$baseUrl/api/send-sound-sticker',
        token: token,
        body: {
          'webpBase64': base64Encode(webpBytes),
          'audioBase64': base64Encode(audioBytes),
          'audioMimeType': audioMimeType,
          'seconds': seconds,
          'waveform': sticker.audioWaveform ?? List.filled(64, 35),
          'isAnimated': true,
          if (targetPhone != null && targetPhone.trim().isNotEmpty) 'targetPhone': targetPhone.trim(),
        },
      );
      return BridgeSendResult.fromJson(json);
    } finally {
      if (webpToSend == tempWebpPath) {
        await deleteTemporaryFile(tempWebpPath);
      }
    }
  }

  static Future<Map<String, dynamic>> _requestJson(
    String method,
    String url, {
    String? token,
    Map<String, dynamic>? body,
  }) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    try {
      final uri = Uri.parse(url);
      final request = method == 'POST'
          ? await client.postUrl(uri).timeout(_timeout)
          : await client.getUrl(uri).timeout(_timeout);
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      if (token != null && token.trim().isNotEmpty) {
        request.headers.set(HttpHeaders.authorizationHeader, 'Bearer ${token.trim()}');
      }
      if (body != null) {
        final encoded = utf8.encode(jsonEncode(body));
        request.headers.contentType = ContentType.json;
        request.headers.contentLength = encoded.length;
        request.add(encoded);
      }
      final response = await request.close().timeout(_timeout);
      final responseBody = await response.transform(utf8.decoder).join().timeout(_timeout);
      Map<String, dynamic> decoded;
      try {
        decoded = jsonDecode(responseBody) as Map<String, dynamic>;
      } catch (_) {
        decoded = {'ok': false, 'error': 'HTTP ${response.statusCode}: $responseBody'};
      }
      if (response.statusCode < 200 || response.statusCode >= 300 || decoded['ok'] == false) {
        throw Exception(decoded['error'] ?? 'Bridge returned HTTP ${response.statusCode}');
      }
      return decoded;
    } finally {
      client.close(force: true);
    }
  }
}
