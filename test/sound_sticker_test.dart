import 'package:flutter_test/flutter_test.dart';
import 'package:stickers/src/audio/myinstants_service.dart';
import 'package:stickers/src/audio/sound_encoding_planner.dart';
import 'package:stickers/src/audio/whatsapp_bridge_service.dart';
import 'package:stickers/src/data/sticker.dart';
import 'package:stickers/src/globals.dart';

void main() {
  group('SoundEncodingPlanner', () {
    test('short clips start at high fps and quality', () {
      final s = SoundEncodingPlanner.initialSetting(4.0);
      expect(s.fps, 24);
      expect(s.quality, 60);
    });

    test('25s and 60s clips cap frame count to maxFrames', () {
      final s25 = SoundEncodingPlanner.initialSetting(25.0);
      expect(s25.fps * 25.0, lessThanOrEqualTo(SoundEncodingPlanner.maxFrames));
      expect(s25.fps, 10);

      final s60 = SoundEncodingPlanner.initialSetting(60.0);
      expect(s60.fps * 60.0, lessThanOrEqualTo(SoundEncodingPlanner.maxFrames));
      expect(s60.fps, 4);
    });

    test('nextLighterSetting steps down cleanly all the way to minimum', () {
      StickerEncodeSetting? cur = SoundEncodingPlanner.initialSetting(60.0);
      int steps = 0;
      while (cur != null) {
        final next = SoundEncodingPlanner.nextLighterSetting(
          cur,
          actualBytes: SoundEncodingPlanner.maxStickerBytes * 2,
          durationSeconds: 60.0,
        );
        if (next != null) {
          expect(next, isNot(equals(cur)));
          expect(next.fps <= cur.fps && next.quality <= cur.quality, isTrue);
        }
        cur = next;
        steps++;
        expect(steps, lessThan(20));
      }
      expect(steps, greaterThan(1));
    });

    test('planFromCosts chooses highest fps keeping quality >= 30 when possible', () {
      final costs = {
        75: 5000.0,
        60: 4000.0,
        45: 3000.0,
        30: 1800.0,
        20: 1200.0,
        12: 900.0,
      };
      final plan = SoundEncodingPlanner.planFromCosts(durationSeconds: 60.0, bytesPerFrame: costs);
      expect(plan.fps * 60.0, lessThanOrEqualTo(SoundEncodingPlanner.maxFrames));
      expect(plan.quality, greaterThanOrEqualTo(30));
    });
  });

  group('MyInstantsService', () {
    test('validates allowed HTTPS hosts and rejects unsafe URLs', () {
      expect(
        MyInstantsService.validateUrl('https://www.myinstants.com/en/instant/vine-boom/').host,
        'www.myinstants.com',
      );
      expect(
        MyInstantsService.validateUrl('https://myinstants.com/media/sounds/test.mp3').host,
        'myinstants.com',
      );
      expect(() => MyInstantsService.validateUrl('http://www.myinstants.com/test'), throwsFormatException);
      expect(() => MyInstantsService.validateUrl('https://example.com/sound.mp3'), throwsFormatException);
      expect(() => MyInstantsService.validateUrl('https://user:pass@myinstants.com/a'), throwsFormatException);
      expect(() => MyInstantsService.validateUrl('https://myinstants.com:8443/a'), throwsFormatException);
    });

    test('extracts media URL and cleaned title from HTML', () {
      const html = '''
        <html>
          <head><meta property="og:title" content="Vine Boom - Sound Button | Myinstants"></head>
          <body>
            <button id="instant-page-button-element" onclick="play('/media/sounds/vine-boom.mp3')"></button>
          </body>
        </html>
      ''';
      final extracted = MyInstantsService.extractFromHtml(html);
      expect(extracted.title, 'Vine Boom');
      expect(extracted.mediaUrl.toString(), 'https://www.myinstants.com/media/sounds/vine-boom.mp3');
    });
  });

  group('Sticker audio serialization', () {
    test('round-trips sticker with and without audio metadata', () {
      packsDir = '/tmp/packs';
      final plain = Sticker('/tmp/packs/p1/0.webp', ['❤'], null);
      final plainJson = plain.toJson();
      expect(plainJson.containsKey('audioSource'), isFalse);
      final plainBack = Sticker.fromJson(plainJson);
      expect(plainBack.hasAudio, isFalse);

      final sound = Sticker(
        '/tmp/packs/p1/1.webp',
        ['🔊'],
        null,
        audioSource: '/tmp/packs/p1/1_audio.ogg',
        audioDurationMs: 58500,
        audioWaveform: List.generate(64, (i) => i),
      );
      final soundJson = sound.toJson();
      expect(soundJson['audioSource'], 'p1/1_audio.ogg');
      expect(soundJson['audioDurationMs'], 58500);
      final soundBack = Sticker.fromJson(soundJson);
      expect(soundBack.hasAudio, isTrue);
      expect(soundBack.audioSource, '/tmp/packs/p1/1_audio.ogg');
      expect(soundBack.audioDurationMs, 58500);
      expect(soundBack.audioWaveform?.length, 64);
    });
  });

  group('WhatsAppBridgeService', () {
    test('normalizes bridge URLs cleanly', () {
      expect(WhatsAppBridgeService.normalizeBaseUrl('192.168.1.50:3847/'), 'http://192.168.1.50:3847');
      expect(WhatsAppBridgeService.normalizeBaseUrl('https://bridge.local:8443///'), 'https://bridge.local:8443');
      expect(() => WhatsAppBridgeService.normalizeBaseUrl('   '), throwsFormatException);
    });
  });
}
