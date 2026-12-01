# Stickers Audio

Simple android sticker maker for WhatsApp without ads — fork of [lolocomotive/stickers](https://github.com/lolocomotive/stickers) adding **sound stickers up to 60 seconds** and native on-device WhatsApp delivery.

Download from the latest [GitHub Release](https://github.com/oktanon/stickers-audio/releases).

The original upstream app (without audio support) is available on Google Play:

[![](https://upload.wikimedia.org/wikipedia/commons/7/78/Google_Play_Store_badge_EN.svg)](https://play.google.com/store/apps/details?id=de.loicezt.stickers)

## Features

- Quick mode: sharing an image to the app automatically adds it to WhatsApp
- Editor
    - Crop your sticker to your heart's content
    - Add texts with different sizes, fonts and colors
    - Draw with different colors and brush sizes, with undo/redo support
    - Every element has its own layer under the hood, so you can draw above and below texts
- Sound Stickers (up to 60s)
    - Extract audio directly from video, attach a local audio file, or import from a MyInstants URL
    - Waveform audio trim bar (up to 60 seconds), mono/stereo RFC 7845 Ogg/Opus encoding, and audio sync offset
    - Collapsible **Options Map** (`Resolution × FPS` matrix) that estimates WebP payload sizes under WhatsApp's 500 KB limit, automatically picks the recommended (`★`) preset, and lets you override it manually
    - Fit modes when audio and video lengths differ (`Independent`, `Repeat video`, `Freeze last frame`)
    - Native on-device WhatsApp sound delivery using an embedded Go `whatsmeow` client paired via an 8-digit phone linking code (no QR code, PC, or external server required), alongside the standard silent sticker pack fallback
    - Export sound stickers as `.mp4` or `.zip` Sound Bundles
- Import/Export
    - Export to `.zip` (including `.zip` Sound Bundles) or `.mp4` to share or backup your packs
    - Import from various formats (own `.zip` format, `.wastickers`, `.stickify`, shouldn't be too
      hard to add more because most of them are just a ZIP file with pictures and a simple manifest)
- Create, edit and delete multiple packs and their metadata (author, title, tray icon and more)
- Localized in English, Spanish (`es`), and existing upstream languages

## Screenshots

| Home                              | Pack view                         | Editor                                |
|-----------------------------------|-----------------------------------|---------------------------------------|
| ![home.png](screenshots/home.png) | ![pack.png](screenshots/pack.png) | ![editor.png](screenshots/editor.png) |

## Sound Stickers: How It Works

WhatsApp's official `ENABLE_STICKER_PACK` intent strips audio tracks from imported animated packs. To preserve audio, this fork embeds a `sound-sha256` tag inside the WebP `"WA"` EXIF chunk, encodes the trimmed soundtrack to RFC 7845 Ogg/Opus via a pure-Kotlin `OggOpusWriter`, and delivers the `AudioStickerMessage` (proto fields 134/26) directly from your phone through an embedded native Go `whatsmeow` library (`libwa_native.so`) and foreground `WaPairingService`.

## Building

`flutter run` should work just fine. If you want to build the release version of the app, `android/app/build.gradle` will automatically fall back to `signingConfigs.debug` for local testing if `android/key.properties` is absent, or you can use your own signing key:

<details>
<summary>Use your own signing key</summary>

In `android/` create `key.properties` with

```properties
storeFile=path/to/keystore.jks
keyAlias=your key alias
storePassword=your store password
keyPassword=your key password
```

More details: https://docs.flutter.dev/deployment/android#sign-the-app

</details>

Then just run:

```
flutter build apk
```

### Native WhatsApp Bridge (Go + Android NDK)
Prebuilt `libwa_native.so` shared libraries (`arm64-v8a`, `armeabi-v7a`, `x86_64`) are already checked into `android/app/src/main/jniLibs/`, so normal Flutter and Gradle builds work out of the box without installing Go. If you modify the Go code in `android/wa-native/`, rebuild the `.so` binaries using Go and the Android NDK (`29.0.14206865`) via:

```powershell
android\wa-native\build_android.ps1
```

### API Keys
Because the Google Fonts API key is kept out of Git, you will need to create a stub file to compile the app locally:
Create `lib/src/api_keys.dart` with the following content:
```dart
String fontsKey = ""; // Or place your real API key here
```

## Credits

- [lolocomotive/stickers](https://github.com/lolocomotive/stickers) — Upstream open-source sticker maker app
- [WA-audio-stickers](https://github.com/WA-audio-stickers), `StikSound`, and `whatsapp-sound-sticker-bot` — Reference implementations for sound stickers, EXIF `sound-sha256`, and the Resolution × FPS options map
- [whatsmeow](https://github.com/tulir/whatsmeow) — Multi-device WhatsApp protocol library used in the embedded native bridge

## Contributing

Any contributions (Pull requests, feature requests and bug reports) are very welcome!
Be aware that I set my line width to 120 instead of 80, so be careful before reformatting entire
files. If you're using vscode put the following in `.vscode/settings.json` .

```json
{
  "dart.lineLength": 120,
  "[dart]": {
    "editor.rulers": [
      120
    ]
  }
}
```

Also the code is not very well documented yet so sorry in advance to anyone trying to read it.

## TODO

Some features I plan to work on in the future

- [ ] Selecting multiple packs at once in the home screen
- [ ] Add option to add a background to texts
- [ ] Image layers on stickers
- [ ] Start with an existing sticker
- [x] Create animated stickers from gifs
- [x] Crop and rotate videos

## iOS Support

I don't own any Apple devices, therefore I can't build for iOS nor test the iOS app. It's a flutter
app so it should more or less work, though note that `libwa_native.so` is currently built for Android only.
If you want to add iOS support, you're welcome! Here's some things to look out for:

- `image_editor` would have to be modified to support WEBP on iOS (I only added support for WEBP on
  Android)
- `whatsapp_stickers_plus` package might not work (it didn't on Android).
- Many widgets would have to be replaced with their `.adaptive` equivalent if you want it to look
  like an iOS app
