import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:stickers/generated/intl/app_localizations.dart';
import 'package:stickers/src/audio/audio_service.dart';
import 'package:stickers/src/audio/myinstants_service.dart';
import 'package:stickers/src/data/storage.dart';
import 'package:stickers/src/widgets/audio_waveform_trim_bar.dart';

/// Audio attachment configuration returned by [AudioAttachSheet].
class AttachedAudioDraft {
  /// Local path to the source audio or video file.
  final String sourcePath;

  /// Human-friendly display title (file name, MyInstants title, or "Video audio").
  final String title;

  /// Total duration of [sourcePath] in ms.
  final int totalDurationMs;

  /// Selected trim range in ms (0 <= startMs < endMs <= totalDurationMs, span <= 60000).
  final int startMs;
  final int endMs;

  /// Optional lead-in offset in ms (0 or 100ms for WhatsApp playback sync).
  final int leadMs;

  /// Preview waveform for UI display.
  final List<int> waveform;

  /// Whether [sourcePath] is a temporary file owned by this draft (e.g., downloaded from MyInstants).
  final bool isTemporary;

  const AttachedAudioDraft({
    required this.sourcePath,
    required this.title,
    required this.totalDurationMs,
    required this.startMs,
    required this.endMs,
    required this.waveform,
    this.leadMs = 0,
    this.isTemporary = false,
  });

  int get selectedDurationMs => math.max(minSoundStickerMs, endMs - startMs);

  AttachedAudioDraft copyWith({
    String? sourcePath,
    String? title,
    int? totalDurationMs,
    int? startMs,
    int? endMs,
    int? leadMs,
    List<int>? waveform,
    bool? isTemporary,
  }) {
    return AttachedAudioDraft(
      sourcePath: sourcePath ?? this.sourcePath,
      title: title ?? this.title,
      totalDurationMs: totalDurationMs ?? this.totalDurationMs,
      startMs: startMs ?? this.startMs,
      endMs: endMs ?? this.endMs,
      leadMs: leadMs ?? this.leadMs,
      waveform: waveform ?? this.waveform,
      isTemporary: isTemporary ?? this.isTemporary,
    );
  }
}

/// Sentinel returned when the user removes attached audio.
class RemoveAudioResult {
  const RemoveAudioResult();
}

/// Bottom sheet allowing the user to attach audio to any sticker (up to 60s),
/// import from local files / video track / MyInstants URL, trim with a waveform, and preview playback.
class AudioAttachSheet extends StatefulWidget {
  final AttachedAudioDraft? initialDraft;
  final String? originalVideoPath;
  final int? originalVideoStartMs;
  final int? originalVideoEndMs;

  const AudioAttachSheet({
    super.key,
    this.initialDraft,
    this.originalVideoPath,
    this.originalVideoStartMs,
    this.originalVideoEndMs,
  });

  @override
  State<AudioAttachSheet> createState() => _AudioAttachSheetState();
}

class _AudioAttachSheetState extends State<AudioAttachSheet> {
  static const List<int> _presetLimitsSec = [5, 10, 25, 60];

  AttachedAudioDraft? _draft;
  int _maxLimitSec = 60;
  bool _loading = false;
  String? _error;

  final TextEditingController _myInstantsController = TextEditingController();
  bool _showMyInstantsInput = false;

  AudioPlaybackState _playback = const AudioPlaybackState();
  StreamSubscription<AudioPlaybackState>? _playbackSub;

  @override
  void initState() {
    super.initState();
    _draft = widget.initialDraft;
    if (_draft != null) {
      final durSec = (_draft!.selectedDurationMs / 1000.0).ceil();
      _maxLimitSec = _presetLimitsSec.firstWhere((s) => durSec <= s, orElse: () => 60);
    }
    _playbackSub = AudioService.playerStream.listen((state) {
      if (!mounted) return;
      setState(() => _playback = state);
    });
  }

  @override
  void dispose() {
    _playbackSub?.cancel();
    AudioService.stop();
    _myInstantsController.dispose();
    super.dispose();
  }

  bool get _isPlayingCurrent =>
      _playback.isPlaying && _draft != null && _playback.path == _draft!.sourcePath;

  String _fmtMs(int ms) {
    final totalTenths = (ms / 100).round();
    final seconds = totalTenths ~/ 10;
    final tenths = totalTenths % 10;
    if (seconds >= 60) {
      final m = seconds ~/ 60;
      final s = seconds % 60;
      return '$m:${s.toString().padLeft(2, '0')}.$tenths';
    }
    return '$seconds.${tenths}s';
  }

  Future<void> _loadAudioFile(
    String path, {
    required String title,
    int? initialStartMs,
    int? initialEndMs,
    bool isTemporary = false,
  }) async {
    await AudioService.stop();
    setState(() {
      _loading = true;
      _error = null;
    });
    final noAudioMsg = AppLocalizations.of(context)!.noAudioTrackFound;
    try {
      final probe = await AudioService.probeAudio(path);
      if (!probe.hasAudio || probe.durationMs < minSoundStickerMs) {
        throw Exception(noAudioMsg);
      }
      final analysis = await AudioService.analyzeWaveform(path, bars: 128);
      final totalMs = math.max(probe.durationMs, analysis.durationMs);
      final maxMs = _maxLimitSec * 1000;
      final startMs = (initialStartMs ?? 0).clamp(0, math.max(0, totalMs - minSoundStickerMs)).toInt();
      final desiredEnd = initialEndMs ?? math.min(totalMs, startMs + maxMs);
      final endMs = desiredEnd
          .clamp(
            math.min(totalMs, startMs + minSoundStickerMs),
            math.min(totalMs, startMs + maxMs),
          )
          .toInt();

      if (!mounted) return;
      setState(() {
        _draft = AttachedAudioDraft(
          sourcePath: path,
          title: title,
          totalDurationMs: totalMs,
          startMs: startMs,
          endMs: endMs,
          waveform: analysis.waveform,
          leadMs: _draft?.leadMs ?? 0,
          isTemporary: isTemporary,
        );
        _showMyInstantsInput = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = e.toString().replaceFirst('Exception: ', ''));
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _pickLocalAudio() async {
    final picked = await FilePicker.pickFile(
      type: FileType.custom,
      allowedExtensions: supportedAudioExtensions.toList(),
      dialogTitle: AppLocalizations.of(context)!.selectAudioFile,
    );
    final path = picked?.path;
    if (path == null || !mounted) return;
    await _loadAudioFile(path, title: baseName(path));
  }

  Future<void> _importFromMyInstants() async {
    final url = _myInstantsController.text.trim();
    if (url.isEmpty) return;
    await AudioService.stop();
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final dl = await MyInstantsService.downloadSound(url);
      if (!mounted) return;
      await _loadAudioFile(
        dl.filePath,
        title: dl.title ?? 'MyInstants',
        isTemporary: true,
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = e.toString().replaceFirst('FormatException: ', '').replaceFirst('HttpException: ', '');
      });
    }
  }

  Future<void> _useOriginalVideoAudio() async {
    final path = widget.originalVideoPath;
    if (path == null || !File(path).existsSync()) return;
    await _loadAudioFile(
      path,
      title: AppLocalizations.of(context)!.videoAudio,
      initialStartMs: widget.originalVideoStartMs,
      initialEndMs: widget.originalVideoEndMs,
    );
  }

  void _applyLimitSec(int limitSec) {
    setState(() {
      _maxLimitSec = limitSec;
      if (_draft != null) {
        final maxMs = limitSec * 1000;
        if (_draft!.endMs - _draft!.startMs > maxMs) {
          _draft = _draft!.copyWith(endMs: _draft!.startMs + maxMs);
        }
      }
    });
    if (_isPlayingCurrent && _draft != null) {
      AudioService.play(
        _draft!.sourcePath,
        startMs: _draft!.startMs,
        endMs: _draft!.endMs,
        loop: true,
      );
    }
  }

  Future<void> _togglePlay() async {
    final draft = _draft;
    if (draft == null) return;
    if (_isPlayingCurrent) {
      await AudioService.pause();
    } else {
      await AudioService.play(
        draft.sourcePath,
        startMs: draft.startMs,
        endMs: draft.endMs,
        loop: true,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    return Padding(
      padding: EdgeInsets.only(
        left: 16,
        right: 16,
        top: 8,
        bottom: MediaQuery.viewInsetsOf(context).bottom + 16,
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(Icons.audiotrack, color: scheme.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(l10n.stickerAudio, style: theme.textTheme.titleLarge),
                ),
                if (_draft != null)
                  TextButton.icon(
                    onPressed: _loading
                        ? null
                        : () {
                            AudioService.stop();
                            Navigator.of(context).pop(const RemoveAudioResult());
                          },
                    icon: Icon(Icons.volume_off, color: scheme.error, size: 18),
                    label: Text(l10n.removeAudio, style: TextStyle(color: scheme.error)),
                  ),
              ],
            ),
            const SizedBox(height: 8),

            // Source picker buttons
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.tonalIcon(
                  onPressed: _loading ? null : _pickLocalAudio,
                  icon: const Icon(Icons.audio_file, size: 18),
                  label: Text(l10n.pickAudioFile),
                ),
                FilledButton.tonalIcon(
                  onPressed: _loading
                      ? null
                      : () => setState(() => _showMyInstantsInput = !_showMyInstantsInput),
                  icon: const Icon(Icons.link, size: 18),
                  label: const Text('MyInstants'),
                ),
                if (widget.originalVideoPath != null && File(widget.originalVideoPath!).existsSync())
                  OutlinedButton.icon(
                    onPressed: _loading ? null : _useOriginalVideoAudio,
                    icon: const Icon(Icons.movie, size: 18),
                    label: Text(l10n.videoAudio),
                  ),
              ],
            ),

            if (_showMyInstantsInput) ...[
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _myInstantsController,
                      decoration: InputDecoration(
                        isDense: true,
                        border: const OutlineInputBorder(),
                        labelText: l10n.myInstantsUrl,
                        hintText: 'https://www.myinstants.com/en/instant/...',
                      ),
                      keyboardType: TextInputType.url,
                      onSubmitted: (_) => _importFromMyInstants(),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: _loading ? null : _importFromMyInstants,
                    child: Text(l10n.download),
                  ),
                ],
              ),
            ],

            if (_loading) ...[
              const SizedBox(height: 16),
              const LinearProgressIndicator(),
            ],

            if (_error != null) ...[
              const SizedBox(height: 10),
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: scheme.errorContainer,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Text(
                  _error!,
                  style: TextStyle(color: scheme.onErrorContainer),
                ),
              ),
            ],

            if (_draft != null) ...[
              const SizedBox(height: 14),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerLow,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: scheme.outlineVariant),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        IconButton.filledTonal(
                          onPressed: _togglePlay,
                          icon: Icon(_isPlayingCurrent ? Icons.pause : Icons.play_arrow),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                _draft!.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.titleSmall,
                              ),
                              Text(
                                '${_fmtMs(_draft!.startMs)} – ${_fmtMs(_draft!.endMs)}  (${_fmtMs(_draft!.selectedDurationMs)} / ${_maxLimitSec}s)',
                                style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    AudioWaveformTrimBar(
                      waveform: _draft!.waveform,
                      totalDurationMs: _draft!.totalDurationMs,
                      startMs: _draft!.startMs,
                      endMs: _draft!.endMs,
                      maxDurationMs: _maxLimitSec * 1000,
                      playheadMs: _isPlayingCurrent ? _playback.positionMs : null,
                      onChangeStart: () {
                        if (_isPlayingCurrent) AudioService.pause();
                      },
                      onChanged: (range) {
                        setState(() {
                          _draft = _draft!.copyWith(startMs: range.$1, endMs: range.$2);
                        });
                      },
                      onChangeEnd: () {
                        if (_draft != null) {
                          AudioService.play(
                            _draft!.sourcePath,
                            startMs: _draft!.startMs,
                            endMs: _draft!.endMs,
                            loop: true,
                          );
                        }
                      },
                    ),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        Text(l10n.maxAudioDuration, style: theme.textTheme.labelMedium),
                        const SizedBox(width: 8),
                        Expanded(
                          child: SingleChildScrollView(
                            scrollDirection: Axis.horizontal,
                            child: Row(
                              children: _presetLimitsSec.map((sec) {
                                final selected = _maxLimitSec == sec;
                                return Padding(
                                  padding: const EdgeInsets.only(right: 6),
                                  child: ChoiceChip(
                                    label: Text('${sec}s'),
                                    selected: selected,
                                    onSelected: (_) => _applyLimitSec(sec),
                                    visualDensity: VisualDensity.compact,
                                  ),
                                );
                              }).toList(),
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Expanded(
                          child: Text(
                            l10n.audioLeadSync,
                            style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                          ),
                        ),
                        Switch(
                          value: (_draft!.leadMs) > 0,
                          onChanged: (enabled) {
                            setState(() {
                              _draft = _draft!.copyWith(leadMs: enabled ? 100 : 0);
                            });
                          },
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],

            const SizedBox(height: 14),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: () {
                      AudioService.stop();
                      Navigator.of(context).pop();
                    },
                    child: Text(l10n.cancel),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  flex: 2,
                  child: FilledButton.icon(
                    onPressed: (_loading || _draft == null)
                        ? null
                        : () {
                            AudioService.stop();
                            Navigator.of(context).pop(_draft);
                          },
                    icon: const Icon(Icons.check),
                    label: Text(l10n.done),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
