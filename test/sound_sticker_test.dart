import 'package:flutter_test/flutter_test.dart';
import 'package:stickers/src/audio/myinstants_service.dart';
import 'package:stickers/src/audio/sound_encoding_planner.dart';
import 'package:stickers/src/audio/sticker_options_model.dart';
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

  group('StickerOptionsModel (WA-audio-stickers port)', () {
    test('captureFpsFor matches duration thresholds', () {
      expect(StickerOptionsModel.captureFpsFor(5.0), 30);
      expect(StickerOptionsModel.captureFpsFor(10.0), 30);
      expect(StickerOptionsModel.captureFpsFor(15.0), 25);
      expect(StickerOptionsModel.captureFpsFor(30.0), 20);
      expect(StickerOptionsModel.captureFpsFor(60.0), 15);
      expect(StickerOptionsModel.captureFpsFor(90.0), 12);
    });

    test('score penalizes sides below 192px and favors fluid fps', () {
      expect(StickerOptionsModel.score(512, 25), greaterThan(StickerOptionsModel.score(512, 20)));
      expect(StickerOptionsModel.score(256, 20), greaterThan(StickerOptionsModel.score(512, 10)));
      expect(StickerOptionsModel.score(192, 15), greaterThan(StickerOptionsModel.score(128, 15)));
    });

    test('pickRecommended prefers <= 25 fps ok over 30 fps ok, then baja <= 25 fps', () {
      final cells = [
        StickerOptionCell(
          side: 512,
          fps: 30,
          est: 700000,
          estMin: 300000,
          status: StickerOptionStatus.ok,
          score: StickerOptionsModel.score(512, 30),
        ),
        StickerOptionCell(
          side: 512,
          fps: 25,
          est: 650000,
          estMin: 280000,
          status: StickerOptionStatus.ok,
          score: StickerOptionsModel.score(512, 25),
        ),
        StickerOptionCell(
          side: 384,
          fps: 20,
          est: 450000,
          estMin: 200000,
          status: StickerOptionStatus.ok,
          score: StickerOptionsModel.score(384, 20),
        ),
      ];
      final rec = StickerOptionsModel.pickRecommended(cells);
      expect(rec, isNotNull);
      expect(rec!.side, 512);
      expect(rec.fps, 25);

      final lowOnly = [
        StickerOptionCell(
          side: 192,
          fps: 10,
          est: 800000,
          estMin: 750000,
          status: StickerOptionStatus.baja,
          score: StickerOptionsModel.score(192, 10),
        ),
        StickerOptionCell(
          side: 256,
          fps: 10,
          est: 1200000,
          estMin: 1100000,
          status: StickerOptionStatus.no,
          score: StickerOptionsModel.score(256, 10),
        ),
      ];
      final recLow = StickerOptionsModel.pickRecommended(lowOnly);
      expect(recLow, isNotNull);
      expect(recLow!.side, 192);
      expect(recLow.status, StickerOptionStatus.baja);
    });

    test('audioPlan adapts bitrate within mono and stereo bounds', () {
      final monoShort = StickerOptionsModel.audioPlan(10.0, channels: 1);
      expect(monoShort.bitrateBps, 32000);
      expect(monoShort.fits, isTrue);

      final stereoShort = StickerOptionsModel.audioPlan(10.0, channels: 2);
      expect(stereoShort.bitrateBps, 64000);
      expect(stereoShort.fits, isTrue);

      final stereoLong = StickerOptionsModel.audioPlan(60.0, channels: 2);
      expect(stereoLong.bitrateBps, 64000);
      expect(stereoLong.fits, isTrue);

      final stereoTooLong = StickerOptionsModel.audioPlan(400.0, channels: 2);
      expect(stereoTooLong.bitrateBps, 24000);
      expect(stereoTooLong.fits, isFalse);
    });
  });
}
