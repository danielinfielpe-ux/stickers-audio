import 'package:flutter/cupertino.dart';
import 'package:stickers/src/data/storage.dart';
import 'package:stickers/src/globals.dart';
import 'package:stickers/src/pages/edit_page.dart';

class EditorData {
  /// Absolute path of the background image or video.
  String background;
  List<EditorLayer> layers;

  /// Optional audio metadata saved with the sticker for re-editing.
  String? audioSource;
  String? audioTitle;
  int? audioStartMs;
  int? audioEndMs;

  EditorData({
    required this.background,
    required this.layers,
    this.audioSource,
    this.audioTitle,
    this.audioStartMs,
    this.audioEndMs,
  });

  /// Paths are stored relative to [packsDir].
  Map<String, dynamic> toJson() {
    return {
      'background': relativePath(background, packsDir),
      'layers': layers.map((layer) => layer.toJson()).toList(),
      if (audioSource != null) 'audioSource': relativePath(audioSource!, packsDir),
      if (audioTitle != null) 'audioTitle': audioTitle,
      if (audioStartMs != null) 'audioStartMs': audioStartMs,
      if (audioEndMs != null) 'audioEndMs': audioEndMs,
    };
  }

  factory EditorData.fromJson(Map<String, dynamic> map, GlobalKey rbKey) {
    final audioSource = map['audioSource'] as String?;
    return EditorData(
      background: resolvePath(map['background'] as String, packsDir),
      layers: (map['layers'] as List? ?? []).map((layer) => EditorLayer.fromJson(layer, rbKey)).toList(),
      audioSource: audioSource == null ? null : resolvePath(audioSource, packsDir),
      audioTitle: map['audioTitle'] as String?,
      audioStartMs: (map['audioStartMs'] as num?)?.toInt(),
      audioEndMs: (map['audioEndMs'] as num?)?.toInt(),
    );
  }
}
