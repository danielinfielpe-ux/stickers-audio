import 'package:stickers/src/data/storage.dart';
import 'package:stickers/src/globals.dart';
import 'package:whatsapp_stickers_plus/whatsapp_stickers.dart';

class Sticker {
  /// Absolute path of the source file
  String source;

  /// Absolute path of the editor data file, holding the original media and
  /// layers of the sticker. Used to allow editing
  String? editorData;
  List<String> emojis;

  /// Absolute path of the attached audio clip (.ogg or .m4a), if this is a sound sticker.
  String? audioSource;

  /// Duration of [audioSource] in milliseconds (100..60000).
  int? audioDurationMs;

  /// 64-bar normalized (0..100) amplitude waveform of [audioSource].
  List<int>? audioWaveform;

  Sticker(
    this.source,
    this.emojis,
    this.editorData, {
    this.audioSource,
    this.audioDurationMs,
    this.audioWaveform,
  });

  bool get hasAudio => audioSource != null && audioSource!.isNotEmpty;

  /// Paths are stored relative to [packsDir].
  Map<String, dynamic> toJson() {
    return {
      "source": relativePath(source, packsDir),
      "emojis": emojis,
      "editorData": editorData == null ? null : relativePath(editorData!, packsDir),
      if (audioSource != null) "audioSource": relativePath(audioSource!, packsDir),
      if (audioDurationMs != null) "audioDurationMs": audioDurationMs,
      if (audioWaveform != null) "audioWaveform": audioWaveform,
    };
  }

  /// Resolves the stored paths against [root], [packsDir] by default.
  factory Sticker.fromJson(Map<String, dynamic> json, {String? root}) {
    root ??= packsDir;
    final editorData = json["editorData"] as String?;
    final audioSource = json["audioSource"] as String?;
    final rawWaveform = json["audioWaveform"] as List<dynamic>?;
    return Sticker(
      resolvePath(json["source"], root),
      (json["emojis"] as List<dynamic>? ?? []).map<String>((e) => e as String).toList(),
      editorData == null ? null : resolvePath(editorData, root),
      audioSource: audioSource == null ? null : resolvePath(audioSource, root),
      audioDurationMs: (json["audioDurationMs"] as num?)?.toInt(),
      audioWaveform: rawWaveform?.map((e) => (e as num).toInt()).toList(),
    );
  }

  WhatsappStickerImage getWhatsappStickerImage() {
    return WhatsappStickerImage.fromFile(source);
  }
}
