import 'package:flutter_test/flutter_test.dart';
import 'package:stickers/src/downloader/instagram_extractor.dart';
import 'package:stickers/src/downloader/pinterest_extractor.dart';
import 'package:stickers/src/downloader/social_media_models.dart';
import 'package:stickers/src/downloader/social_media_service.dart';
import 'package:stickers/src/downloader/tiktok_extractor.dart';
import 'package:stickers/src/downloader/twitter_extractor.dart';

void main() {
  group('SocialMediaService URL extraction & platform detection', () {
    test('extracts X / Twitter URLs from raw URLs and share text', () {
      expect(
        SocialMediaService.extractSupportedUrl('https://x.com/user_1/status/1234567890?s=20'),
        'https://x.com/user_1/status/1234567890?s=20',
      );
      expect(
        SocialMediaService.extractSupportedUrl('Mira este video https://twitter.com/nasa/status/98765!'),
        'https://twitter.com/nasa/status/98765',
      );
      expect(
        SocialMediaService.extractSupportedUrl('http://mobile.x.com/i/status/555'),
        'https://mobile.x.com/i/status/555',
      );
      expect(
        SocialMediaService.detectPlatform('https://t.co/abcDEF123'),
        SocialPlatform.twitter,
      );
    });

    test('extracts Pinterest URLs including regional domains and pin.it', () {
      expect(
        SocialMediaService.detectPlatform('https://es.pinterest.com/pin/123456789/'),
        SocialPlatform.pinterest,
      );
      expect(
        SocialMediaService.detectPlatform('Check this out: https://pin.it/4xYz9Ab.'),
        SocialPlatform.pinterest,
      );
      expect(
        SocialMediaService.detectPlatform('https://i.pinimg.com/originals/aa/bb/cc/aabbcc.gif'),
        SocialPlatform.pinterest,
      );
      expect(
        SocialMediaService.detectPlatform('https://www.tiktok.com/@creator/video/7300000000000000000'),
        SocialPlatform.tiktok,
      );
      expect(
        SocialMediaService.detectPlatform('Mira este TikTok https://vm.tiktok.com/ZM12345/'),
        SocialPlatform.tiktok,
      );
      expect(
        SocialMediaService.detectPlatform('https://www.instagram.com/reel/CxYz123AbC/'),
        SocialPlatform.instagram,
      );
      expect(
        SocialMediaService.detectPlatform('https://instagram.com/p/ABC123xyz/?igsh=123'),
        SocialPlatform.instagram,
      );
    });

    test('rejects unsupported hosts and non-URLs', () {
      expect(SocialMediaService.extractSupportedUrl('https://example.com/foo'), isNull);
      expect(SocialMediaService.extractSupportedUrl('https://evilx.com/user/status/1'), isNull);
      expect(SocialMediaService.extractSupportedUrl('not a url at all'), isNull);
    });

    test('validates allowed CDN hosts strictly', () {
      expect(SocialMediaService.isAllowedMediaHost(Uri.parse('https://video.twimg.com/ext_tw_video/1.mp4')), isTrue);
      expect(SocialMediaService.isAllowedMediaHost(Uri.parse('https://pbs.twimg.com/media/abc.jpg')), isTrue);
      expect(SocialMediaService.isAllowedMediaHost(Uri.parse('https://i.pinimg.com/originals/a.png')), isTrue);
      expect(SocialMediaService.isAllowedMediaHost(Uri.parse('https://v1.pinimg.com/videos/720p/a.mp4')), isTrue);
      expect(
        SocialMediaService.isAllowedMediaHost(Uri.parse('https://v16-webapp-prime.tiktokcdn.com/v/1.mp4')),
        isTrue,
      );
      expect(SocialMediaService.isAllowedMediaHost(Uri.parse('https://scontent.cdninstagram.com/v/t51.jpg')), isTrue);
      expect(SocialMediaService.isAllowedMediaHost(Uri.parse('https://video-ord5-1.xx.fbcdn.net/v/1.mp4')), isTrue);
      expect(SocialMediaService.isAllowedMediaHost(Uri.parse('http://pbs.twimg.com/media/abc.jpg')), isFalse);
      expect(SocialMediaService.isAllowedMediaHost(Uri.parse('https://evil.com/video.mp4')), isFalse);
    });
  });

  group('TwitterExtractor', () {
    test('parses tweet IDs from standard and web status paths', () {
      final p1 = TwitterExtractor.parseTweetId(Uri.parse('https://x.com/jack/status/20?s=19'));
      expect(p1?.user, 'jack');
      expect(p1?.tweetId, '20');

      final p2 = TwitterExtractor.parseTweetId(Uri.parse('https://x.com/i/web/status/1800000000'));
      expect(p2?.user, 'i');
      expect(p2?.tweetId, '1800000000');

      expect(TwitterExtractor.parseTweetId(Uri.parse('https://x.com/jack')), isNull);
    });

    test('parses FxTwitter JSON with multi-photo and multi-bitrate video', () {
      final json = {
        'code': 200,
        'tweet': {
          'url': 'https://x.com/testuser/status/123',
          'text': 'Hello world',
          'author': {'screen_name': 'testuser'},
          'media': {
            'all': [
              {
                'type': 'photo',
                'url': 'https://pbs.twimg.com/media/photo1.jpg',
                'width': 1200,
                'height': 800,
              },
              {
                'type': 'video',
                'thumbnail_url': 'https://pbs.twimg.com/ext_tw_video_thumb/1/pu/img/thumb.jpg',
                'duration': 8.5,
                'variants': [
                  {
                    'content_type': 'application/x-mpegURL',
                    'url': 'https://video.twimg.com/ext_tw_video/1/pu/pl/playlist.m3u8',
                  },
                  {
                    'content_type': 'video/mp4',
                    'bitrate': 632000,
                    'url': 'https://video.twimg.com/ext_tw_video/1/pu/vid/avc1/320x568/low.mp4',
                  },
                  {
                    'content_type': 'video/mp4',
                    'bitrate': 2176000,
                    'url': 'https://video.twimg.com/ext_tw_video/1/pu/vid/avc1/720x1280/hd.mp4',
                  },
                ],
              },
            ],
          },
        },
      };

      final post = TwitterExtractor.parseFxTwitterJson(json, 'https://x.com/testuser/status/123');
      expect(post.platform, SocialPlatform.twitter);
      expect(post.author, '@testuser');
      expect(post.items, hasLength(2));
      expect(post.items[0].kind, DownloadedMediaKind.image);
      expect(post.items[0].bestVariant.extension, 'jpg');

      expect(post.items[1].kind, DownloadedMediaKind.video);
      expect(post.items[1].likelyHasAudio, isTrue);
      expect(post.items[1].durationMs, 8500);
      expect(post.items[1].variants, hasLength(2));
      expect(post.items[1].bestVariant.url, contains('720x1280/hd.mp4'));
      expect(post.items[1].recommendedForSticker.label, contains('720p'));
    });

    test('parses FxTwitter GIF and quote tweet fallback', () {
      final json = {
        'code': 200,
        'tweet': {
          'url': 'https://x.com/a/status/1',
          'text': 'Look at this',
          'author': {'screen_name': 'a'},
          'quote': {
            'text': 'Original gif',
            'author': {'screen_name': 'b'},
            'media': {
              'videos': [
                {
                  'type': 'gif',
                  'url': 'https://video.twimg.com/tweet_video/abc.mp4',
                  'thumbnail_url': 'https://pbs.twimg.com/tweet_video_thumb/abc.jpg',
                },
              ],
            },
          },
        },
      };

      final post = TwitterExtractor.parseFxTwitterJson(json, 'https://x.com/a/status/1');
      expect(post.items, hasLength(1));
      expect(post.items.first.kind, DownloadedMediaKind.gif);
      expect(post.items.first.likelyHasAudio, isFalse);
      expect(post.items.first.bestVariant.extension, 'mp4');
    });

    test('parses vxTwitter and Syndication fallbacks', () {
      final vx = TwitterExtractor.parseVxTwitterJson({
        'user_screen_name': 'vxuser',
        'text': 'VX post',
        'media_extended': [
          {
            'type': 'image',
            'url': 'https://pbs.twimg.com/media/img.png',
            'size': {'width': 800, 'height': 600},
          },
        ],
      }, 'https://x.com/vxuser/status/9');
      expect(vx.items.single.kind, DownloadedMediaKind.image);
      expect(vx.items.single.bestVariant.extension, 'png');

      final syn = TwitterExtractor.parseSyndicationJson({
        'text': 'Syn post',
        'user': {'screen_name': 'synuser'},
        'mediaDetails': [
          {
            'type': 'animated_gif',
            'media_url_https': 'https://pbs.twimg.com/tweet_video_thumb/z.jpg',
            'video_info': {
              'duration_millis': 2400,
              'variants': [
                {'content_type': 'video/mp4', 'bitrate': 0, 'url': 'https://video.twimg.com/tweet_video/z.mp4'},
              ],
            },
          },
        ],
      }, 'https://x.com/synuser/status/10');
      expect(syn.items.single.kind, DownloadedMediaKind.gif);
      expect(syn.items.single.durationMs, 2400);
    });
  });

  group('PinterestExtractor', () {
    test('upgrades sized pinimg URLs to /originals/', () {
      expect(
        PinterestExtractor.upgradePinimgUrl('https://i.pinimg.com/236x/aa/bb/cc/pic.jpg'),
        'https://i.pinimg.com/originals/aa/bb/cc/pic.jpg',
      );
      expect(
        PinterestExtractor.upgradePinimgUrl('https://i.pinimg.com/736x/aa/bb/cc/anim.gif'),
        'https://i.pinimg.com/originals/aa/bb/cc/anim.gif',
      );
    });

    test('parses __PWS_DATA__ video pin', () {
      const html = '''
      <html><head><title>Cool Pin - Pinterest</title></head><body>
      <script id="__PWS_DATA__" type="application/json">
      {
        "props": {
          "initialReduxState": {
            "pins": {
              "12345": {
                "grid_title": "Funny Cat Video",
                "pinner": {"username": "catlover"},
                "images": {"736x": {"url": "https://i.pinimg.com/736x/11/22/thumb.jpg"}},
                "videos": {
                  "video_list": {
                    "V_HLSV4": {"url": "https://v1.pinimg.com/videos/hls/cat.m3u8"},
                    "V_720P": {
                      "url": "https://v1.pinimg.com/videos/mc/720p/11/22/cat720.mp4",
                      "width": 720,
                      "height": 1280,
                      "duration": 6400
                    },
                    "V_480P": {
                      "url": "https://v1.pinimg.com/videos/mc/480p/11/22/cat480.mp4",
                      "width": 480,
                      "height": 854,
                      "duration": 6400
                    }
                  }
                }
              }
            }
          }
        }
      }
      </script>
      </body></html>
      ''';

      final post = PinterestExtractor.parsePinterestHtml(html, 'https://www.pinterest.com/pin/12345/');
      expect(post.platform, SocialPlatform.pinterest);
      expect(post.author, 'catlover');
      expect(post.title, 'Funny Cat Video');
      expect(post.items, hasLength(1));
      expect(post.items.first.kind, DownloadedMediaKind.video);
      expect(post.items.first.variants, hasLength(2));
      expect(post.items.first.bestVariant.url, contains('cat720.mp4'));
      expect(post.items.first.durationMs, 6400);
    });

    test('parses __PWS_DATA__ GIF pin preserving /originals/ .gif', () {
      const html = '''
      <html><body>
      <script id="__PWS_DATA__" type="application/json">
      {
        "pin": {
          "title": "Dancing Duck",
          "images": {
            "236x": {"url": "https://i.pinimg.com/236x/dd/ee/duck.jpg"},
            "orig": {"url": "https://i.pinimg.com/originals/dd/ee/duck.gif", "width": 400, "height": 400}
          }
        }
      }
      </script>
      </body></html>
      ''';

      final post = PinterestExtractor.parsePinterestHtml(html, 'https://www.pinterest.com/pin/999/');
      expect(post.items.single.kind, DownloadedMediaKind.gif);
      expect(post.items.single.bestVariant.url, 'https://i.pinimg.com/originals/dd/ee/duck.gif');
      expect(post.items.single.bestVariant.extension, 'gif');
    });

    test('falls back to OpenGraph tags and upgrades image resolution', () {
      const html = '''
      <html><head>
        <meta property="og:title" content="Cute Sticker Art | Pinterest" />
        <meta property="og:image" content="https://i.pinimg.com/474x/aa/bb/art.png" />
      </head><body></body></html>
      ''';

      final post = PinterestExtractor.parsePinterestHtml(html, 'https://www.pinterest.com/pin/777/');
      expect(post.title, 'Cute Sticker Art');
      expect(post.items.single.kind, DownloadedMediaKind.image);
      expect(post.items.single.bestVariant.url, 'https://i.pinimg.com/originals/aa/bb/art.png');
      expect(post.items.single.bestVariant.extension, 'png');
    });
  });

  group('TikTokExtractor', () {
    test('parses TikWM JSON for >1 min HD/SD video without watermark', () {
      final json = {
        'code': 0,
        'msg': 'success',
        'data': {
          'title': 'Long comedy skit',
          'duration': 135,
          'cover': 'https://p16-sign.tiktokcdn.com/cover.jpg',
          'hdplay': 'https://v16-webapp-prime.tiktokcdn.com/hd.mp4',
          'play': 'https://v16-webapp-prime.tiktokcdn.com/sd.mp4',
          'wmplay': 'https://v16-webapp-prime.tiktokcdn.com/wm.mp4',
          'author': {'unique_id': 'funnycreator'},
        },
      };

      final post = TikTokExtractor.parseTikWmJson(json, 'https://www.tiktok.com/@funnycreator/video/1');
      expect(post.platform, SocialPlatform.tiktok);
      expect(post.author, '@funnycreator');
      expect(post.items.single.kind, DownloadedMediaKind.video);
      expect(post.items.single.durationMs, 135000);
      expect(post.items.single.variants, hasLength(2));
      expect(post.items.single.bestVariant.url, 'https://v16-webapp-prime.tiktokcdn.com/hd.mp4');
    });

    test('parses TikWM JSON photo carousel slideshow', () {
      final json = {
        'code': 0,
        'data': {
          'title': 'Photo dump',
          'duration': 0,
          'play': 'https://sf16-ies-music.tiktokcdn.com/audio.mp3',
          'images': [
            'https://p16-sign-useast2a.tiktokcdn.com/slide1.jpeg',
            'https://p16-sign-useast2a.tiktokcdn.com/slide2.webp',
          ],
          'author': {'unique_id': 'photouser'},
        },
      };

      final post = TikTokExtractor.parseTikWmJson(json, 'https://www.tiktok.com/@photouser/photo/2');
      expect(post.items, hasLength(2));
      expect(post.items[0].kind, DownloadedMediaKind.image);
      expect(post.items[0].bestVariant.extension, 'jpg');
      expect(post.items[1].bestVariant.extension, 'webp');
    });

    test('parses TikTok HTML rehydration JSON fallback', () {
      const html = '''
      <html><body>
      <script id="__UNIVERSAL_DATA_FOR_REHYDRATION__" type="application/json">
      {
        "__DEFAULT_SCOPE__": {
          "webapp.video-detail": {
            "itemInfo": {
              "itemStruct": {
                "desc": "Fallback video",
                "author": {"uniqueId": "fbuser"},
                "video": {
                  "playAddr": "https://v16-webapp-prime.tiktokcdn.com/fallback.mp4",
                  "cover": "https://p16-sign.tiktokcdn.com/c.jpg",
                  "duration": 18,
                  "width": 720,
                  "height": 1280
                }
              }
            }
          }
        }
      }
      </script>
      </body></html>
      ''';

      final post = TikTokExtractor.parseTikTokHtml(html, 'https://www.tiktok.com/@fbuser/video/3');
      expect(post.author, '@fbuser');
      expect(post.items.single.kind, DownloadedMediaKind.video);
      expect(post.items.single.durationMs, 18000);
    });
  });

  group('InstagramExtractor', () {
    test('parses shortcodes from posts, reels, and user-prefixed links', () {
      expect(InstagramExtractor.parseShortcode(Uri.parse('https://www.instagram.com/p/C9xYz12AbC/')), 'C9xYz12AbC');
      expect(InstagramExtractor.parseShortcode(Uri.parse('https://instagram.com/reel/Dr123_ab/')), 'Dr123_ab');
      expect(
        InstagramExtractor.parseShortcode(Uri.parse('https://www.instagram.com/some.user/reels/Zz9988/')),
        'Zz9988',
      );
      expect(InstagramExtractor.parseShortcode(Uri.parse('https://www.instagram.com/some.user/')), isNull);
    });

    test('decodes shortcodes to numeric media IDs (including >28-char private suffixes)', () {
      expect(InstagramExtractor.shortcodeToMediaId('Cop84x6u7CP'), BigInt.parse('3038227208318201999'));
      expect(InstagramExtractor.shortcodeToMediaId('CDUMkliABpa'), BigInt.parse('2365570995034528346'));
      expect(
        InstagramExtractor.shortcodeToMediaId('Cop84x6u7CP1234567890123456789012345678'),
        BigInt.parse('3038227208318201999'),
      );
    });

    test('parses Polaris xig_polaris_media.if_not_gated_logged_out for video, photo, and carousel', () {
      final videoPayload = {
        '__typename': 'XIGPolarisVideoMedia',
        'if_not_gated_logged_out': {
          '__typename': 'XIGPolarisVideoMedia',
          'user': {'username': 'enbiggen'},
          'caption': {'text': 'Live video test'},
          'has_audio': true,
          'display_uri': 'https://scontent.cdninstagram.com/v/thumb640.jpg',
          'image_versions2': {
            'candidates': [
              {'url': 'https://scontent.cdninstagram.com/v/thumb640.jpg', 'width': 640, 'height': 640},
              {'url': 'https://scontent.cdninstagram.com/v/thumb1080.jpg', 'width': 1080, 'height': 1920},
            ],
          },
          'video_versions': [
            {'url': 'https://instagram.fcnq4-1.fna.fbcdn.net/v/hd.mp4'},
            {'url': 'https://instagram.fcnq4-1.fna.fbcdn.net/v/sd.mp4'},
          ],
        },
      };
      final vidPost = InstagramExtractor.parseGraphQlMedia(videoPayload, 'https://www.instagram.com/p/Cop84x6u7CP/');
      expect(vidPost.author, '@enbiggen');
      expect(vidPost.items.single.kind, DownloadedMediaKind.video);
      expect(vidPost.items.single.likelyHasAudio, isTrue);
      expect(vidPost.items.single.thumbnailUrl, 'https://scontent.cdninstagram.com/v/thumb1080.jpg');
      expect(vidPost.items.single.variants, hasLength(2));
      expect(vidPost.items.single.variants[0].label, 'HD');
      expect(vidPost.items.single.variants[1].label, 'MP4 #2');

      final photoPayload = {
        'if_not_gated_logged_out': {
          '__typename': 'XIGPolarisImageMedia',
          'user': {'username': 'photouser'},
          'display_uri': 'https://scontent.cdninstagram.com/v/small640.jpg',
          'image_versions2': {
            'candidates': [
              {'url': 'https://scontent.cdninstagram.com/v/small640.jpg', 'width': 640, 'height': 640},
              {'url': 'https://scontent.cdninstagram.com/v/full1440.jpg', 'width': 1440, 'height': 1800},
            ],
          },
        },
      };
      final photoPost = InstagramExtractor.parseGraphQlMedia(photoPayload, 'https://www.instagram.com/p/TestImg/');
      expect(photoPost.items.single.kind, DownloadedMediaKind.image);
      expect(photoPost.items.single.bestVariant.url, 'https://scontent.cdninstagram.com/v/full1440.jpg');

      final carouselPayload = {
        'if_not_gated_logged_out': {
          '__typename': 'XIGPolarisCarouselMedia',
          'user': {'username': 'caruser'},
          'carousel_media': [
            {
              '__typename': 'XIGPolarisImageMedia',
              'image_versions2': {
                'candidates': [
                  {'url': 'https://scontent.cdninstagram.com/v/c1.jpg', 'width': 1080, 'height': 1080},
                ],
              },
            },
            {
              '__typename': 'XIGPolarisVideoMedia',
              'has_audio': false,
              'video_versions': [
                {'url': 'https://instagram.fcnq4-1.fna.fbcdn.net/v/c2.mp4', 'width': 720, 'height': 1280},
              ],
            },
          ],
        },
      };
      final carPost = InstagramExtractor.parseGraphQlMedia(carouselPayload, 'https://www.instagram.com/p/BQ0eAlwhDrw/');
      expect(carPost.items, hasLength(2));
      expect(carPost.items[0].kind, DownloadedMediaKind.image);
      expect(carPost.items[1].kind, DownloadedMediaKind.video);
      expect(carPost.items[1].likelyHasAudio, isFalse);
    });

    test('parses classic GraphQL mixed photo+video sidecar carousel', () {
      final mediaNode = {
        'owner': {'username': 'igcreator'},
        'edge_media_to_caption': {
          'edges': [
            {
              'node': {'text': 'Carousel caption'},
            },
          ],
        },
        'edge_sidecar_to_children': {
          'edges': [
            {
              'node': {
                'is_video': false,
                'display_url': 'https://scontent.cdninstagram.com/v/slide1.jpg',
                'dimensions': {'width': 1080, 'height': 1080},
              },
            },
            {
              'node': {
                'is_video': true,
                'video_url': 'https://video-ord5-1.xx.fbcdn.net/v/slide2.mp4',
                'display_url': 'https://scontent.cdninstagram.com/v/slide2_thumb.jpg',
                'video_duration': 74.2,
                'dimensions': {'width': 1080, 'height': 1920},
              },
            },
          ],
        },
      };

      final post = InstagramExtractor.parseGraphQlMedia(mediaNode, 'https://www.instagram.com/p/C9xYz12AbC/');
      expect(post.platform, SocialPlatform.instagram);
      expect(post.author, '@igcreator');
      expect(post.title, 'Carousel caption');
      expect(post.items, hasLength(2));
      expect(post.items[0].kind, DownloadedMediaKind.image);
      expect(post.items[1].kind, DownloadedMediaKind.video);
      expect(post.items[1].durationMs, 74200);
    });

    test('parses embed HTML with gql_data and OpenGraph fallback', () {
      const gqlHtml = '''
      <html><body><script>
      window.__additionalDataLoaded('/p/ABC/', {"gql_data":{"shortcode_media":{"is_video":true,"video_url":"https:\\/\\/video-ord5-1.xx.fbcdn.net\\/v\\/reel.mp4?a=1\\u0026b=2","display_url":"https:\\/\\/scontent.cdninstagram.com\\/t.jpg","video_duration":12.5,"owner":{"username":"reeluser"}}}});
      </script></body></html>
      ''';

      final gqlPost = InstagramExtractor.parseEmbedHtml(gqlHtml, 'https://www.instagram.com/reel/ABC/');
      expect(gqlPost.author, '@reeluser');
      expect(gqlPost.items.single.kind, DownloadedMediaKind.video);
      expect(gqlPost.items.single.bestVariant.url, 'https://video-ord5-1.xx.fbcdn.net/v/reel.mp4?a=1&b=2');

      const ogHtml = '''
      <html><head>
        <meta property="og:title" content="Nice photo on Instagram" />
        <meta property="og:image" content="https://scontent.cdninstagram.com/v/pic.jpg?a=1&amp;b=2" />
      </head><body></body></html>
      ''';
      final ogPost = InstagramExtractor.parseEmbedHtml(ogHtml, 'https://www.instagram.com/p/XYZ/');
      expect(ogPost.items.single.kind, DownloadedMediaKind.image);
      expect(ogPost.items.single.bestVariant.url, 'https://scontent.cdninstagram.com/v/pic.jpg?a=1&b=2');
    });
  });
}
