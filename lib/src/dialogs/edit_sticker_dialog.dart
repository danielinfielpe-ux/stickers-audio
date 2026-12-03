import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:stickers/generated/intl/app_localizations.dart';
import 'package:stickers/src/audio/audio_service.dart';
import 'package:stickers/src/checker_painter.dart';
import 'package:stickers/src/data/load_store.dart';
import 'package:stickers/src/data/sticker.dart';
import 'package:stickers/src/data/sticker_pack.dart';
import 'package:stickers/src/dialogs/export_sticker_dialog.dart';
import 'package:stickers/src/dialogs/whatsapp_sound_pack_sheet.dart';
import 'package:stickers/src/pages/crop_page.dart';
import 'package:stickers/src/util.dart';

class EditStickerDialog extends StatefulWidget {
  final StickerPack pack;
  final int index;

  const EditStickerDialog(this.pack, this.index, {super.key});

  @override
  State<EditStickerDialog> createState() => _EditStickerDialogState();
}

class _EditStickerDialogState extends State<EditStickerDialog> {
  final formKey = GlobalKey<FormState>();
  final controller = TextEditingController();
  bool valid = true;
  AudioPlaybackState _playback = const AudioPlaybackState();
  StreamSubscription<AudioPlaybackState>? _playbackSub;

  Sticker get _sticker => widget.pack.stickers[widget.index];

  @override
  void initState() {
    super.initState();
    controller.text = _sticker.emojis.join();
    _playbackSub = AudioService.playerStream.listen((state) {
      if (!mounted) return;
      setState(() => _playback = state);
    });
  }

  @override
  void dispose() {
    _playbackSub?.cancel();
    if (_sticker.audioSource != null && _playback.path == _sticker.audioSource) {
      AudioService.stop();
    }
    controller.dispose();
    super.dispose();
  }

  bool get _isPlaying =>
      _playback.isPlaying && _sticker.audioSource != null && _playback.path == _sticker.audioSource;

  Future<void> _toggleAudio() async {
    final path = _sticker.audioSource;
    if (path == null || !File(path).existsSync()) return;
    if (_isPlaying) {
      await AudioService.stop();
    } else {
      await AudioService.play(path, loop: false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final sticker = _sticker;
    final hasAudioFile = sticker.hasAudio && File(sticker.audioSource!).existsSync();
    final scheme = Theme.of(context).colorScheme;

    return AlertDialog(
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(0, 4, 0, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      AppLocalizations.of(context)!.editSticker,
                      style: Theme.of(context).textTheme.headlineMedium,
                    ),
                  ),
                  IconButton(
                    tooltip: AppLocalizations.of(context)!.exportSticker,
                    icon: const Icon(Icons.share),
                    onPressed: _exportSticker,
                  ),
                ],
              ),
            ),
            Text('Tamaño WebP: ${(File(sticker.source).lengthSync() / 1000000).toStringAsFixed(2)} MB', textAlign: TextAlign.center),
            const SizedBox(height: 8),
            Container(
              decoration: BoxDecoration(borderRadius: BorderRadius.circular(8)),
              clipBehavior: Clip.antiAlias,
              child: Stack(
                children: [
                  CustomPaint(
                    painter: CheckerPainter(context),
                    child: Image.file(File(sticker.source)),
                  ),
                  Positioned(
                    // FIXME this is ugly
                    top: 0,
                    bottom: 0,
                    left: 0,
                    right: 0,
                    child: Center(
                      child: FilledButton(
                        onPressed: () {
                          AudioService.stop();
                          // The sticker image is the background when there is
                          // no editor data, or when it can't be loaded.
                          Navigator.of(context).pushNamed(
                            "/edit",
                            arguments: EditArguments(
                              pack: widget.pack,
                              index: widget.index,
                              type: widget.pack.animated ? .video : .picture,
                              mediaPath: sticker.source,
                              editorData: sticker.editorData,
                            ),
                          );
                        },
                        child: Text(AppLocalizations.of(context)!.edit),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            if (hasAudioFile) ...[
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                decoration: BoxDecoration(
                  color: scheme.secondaryContainer.withAlpha(150),
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Row(
                  children: [
                    IconButton.filledTonal(
                      visualDensity: VisualDensity.compact,
                      onPressed: _toggleAudio,
                      icon: Icon(_isPlaying ? Icons.stop : Icons.volume_up),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: SizedBox(
                        height: 28,
                        child: CustomPaint(
                          painter: _MiniWaveformPainter(
                            waveform: sticker.audioWaveform ?? List.filled(32, 35),
                            progress: _isPlaying && _playback.durationMs > 0
                                ? (_playback.positionMs / _playback.durationMs).clamp(0.0, 1.0)
                                : 0.0,
                            activeColor: scheme.primary,
                            inactiveColor: scheme.onSurfaceVariant.withAlpha(110),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      '${((sticker.audioDurationMs ?? _playback.durationMs) / 1000.0).toStringAsFixed(1)}s',
                      style: Theme.of(context).textTheme.labelMedium?.copyWith(
                            fontWeight: FontWeight.bold,
                            color: scheme.primary,
                          ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 10),
              FilledButton.icon(
                style: FilledButton.styleFrom(
                  backgroundColor: const Color(0xFF25D366),
                  foregroundColor: const Color(0xFF0A2416),
                ),
                onPressed: _sendSoundToWhatsApp,
                icon: const Icon(Icons.send_rounded, size: 18),
                label: Text(AppLocalizations.of(context)!.sendSoundToWhatsapp),
              ),
            ],
            Form(
              key: formKey,
              autovalidateMode: AutovalidateMode.onUserInteraction,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextFormField(
                    decoration: InputDecoration(label: Text(AppLocalizations.of(context)!.associatedEmojis)),
                    textAlign: TextAlign.center,
                    validator: validator,
                    controller: controller,
                    onChanged: (value) {
                      setState(() {
                        valid = validator(value) == null;
                      });
                    },
                  ),
                  Padding(
                    padding: const EdgeInsets.only(top: 24),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        TextButton(
                          onPressed: () async {
                            await deleteSticker();
                            if (context.mounted) Navigator.of(context).pop();
                          },
                          child: Text(
                            AppLocalizations.of(context)!.deleteSticker,
                            style: TextStyle(color: Theme.of(context).colorScheme.error),
                          ),
                        ),
                        FilledButton(
                          onPressed: valid
                              ? () {
                                  if (formKey.currentState?.validate() == false) return;
                                  widget.pack.stickers[widget.index].emojis = controller.value.text.characters.toList();
                                  widget.pack.onEdit();
                                  Navigator.of(context).pop();
                                }
                              : null,
                          child: Text(AppLocalizations.of(context)!.done),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _sendSoundToWhatsApp() async {
    final sticker = _sticker;
    final audioPath = sticker.audioSource;
    if (audioPath == null || !File(audioPath).existsSync()) return;
    await AudioService.stop();
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => WhatsAppSoundPackSheet(
        pack: widget.pack,
        singleSticker: sticker,
      ),
    );
  }

  Future<void> _exportSticker() async {
    await AudioService.stop();
    if (!mounted) return;
    final choice = await showDialog<ExportStickerChoice>(
      context: context,
      builder: (context) => ExportStickerDialog(hasAudio: _sticker.hasAudio),
    );
    if (choice == null || !mounted) return;
    await exportStickersWithProgress(
      context,
      [_sticker],
      choice.format,
      packTitle: widget.pack.title,
      mp4BackgroundColor: choice.mp4BackgroundColor,
    );
  }

  Future<void> deleteSticker() async {
    await AudioService.stop();
    final sticker = widget.pack.stickers.removeAt(widget.index);
    // Older versions used a sticker as tray icon.
    if (sticker.source == widget.pack.trayIcon) widget.pack.trayIcon = null;
    // Only deleted once packs.json no longer refers to them.
    await widget.pack.onEdit();
    await deleteStickerFiles(sticker);
  }

  String? validator(String? value) {
    if (value == null || value.isEmpty) {
      return AppLocalizations.of(context)!.pleaseProvideAtLeastOneEmoji;
    } else if (value.characters.length > 3) {
      return AppLocalizations.of(context)!.pleaseProvideAtmost3Emojis;
    }
    final emojiRegex = RegExp(
      r"(\u00a9|\u00ae|[\u2000-\u3300]|\ud83c[\ud000-\udfff]|\ud83d[\ud000-\udfff]|\ud83e[\ud000-\udfff])",
    );
    for (final char in value.characters) {
      if (emojiRegex.allMatches(char).isEmpty) {
        return AppLocalizations.of(context)!.pleaseEnterOnlyEmojis;
      }
    }
    return null;
  }
}

class _MiniWaveformPainter extends CustomPainter {
  final List<int> waveform;
  final double progress;
  final Color activeColor;
  final Color inactiveColor;

  _MiniWaveformPainter({
    required this.waveform,
    required this.progress,
    required this.activeColor,
    required this.inactiveColor,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (waveform.isEmpty) return;
    final step = size.width / waveform.length;
    final strokeW = math.max(1.5, step * 0.6);
    final midY = size.height / 2;
    final maxH = size.height / 2 - 2;
    final activePaint = Paint()
      ..color = activeColor
      ..strokeWidth = strokeW
      ..strokeCap = StrokeCap.round;
    final inactivePaint = Paint()
      ..color = inactiveColor
      ..strokeWidth = strokeW
      ..strokeCap = StrokeCap.round;

    for (int i = 0; i < waveform.length; i++) {
      final frac = (i + 0.5) / waveform.length;
      final x = frac * size.width;
      final h = math.max(2.0, (waveform[i].clamp(0, 100) / 100.0) * maxH);
      canvas.drawLine(
        Offset(x, midY - h),
        Offset(x, midY + h),
        frac <= progress ? activePaint : inactivePaint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _MiniWaveformPainter old) =>
      old.progress != progress || old.waveform != waveform;
}
