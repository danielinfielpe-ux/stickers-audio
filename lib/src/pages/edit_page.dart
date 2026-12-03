import 'dart:async';
import 'dart:convert';
import 'dart:developer';
import 'dart:io';
import 'dart:math' hide log;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:image_editor/image_editor.dart';
import 'package:matrix_gesture_detector/matrix_gesture_detector.dart';
import 'package:stickers/generated/intl/app_localizations.dart';
import 'package:stickers/src/audio/audio_service.dart';
import 'package:stickers/src/audio/sound_encoding_planner.dart';
import 'package:stickers/src/audio/sticker_options_model.dart';
import 'package:stickers/src/checker_painter.dart';
import 'package:stickers/src/data/editor_data.dart';
import 'package:stickers/src/data/load_store.dart';
import 'package:stickers/src/data/sticker_render.dart';
import 'package:stickers/src/data/sticker_pack.dart';
import 'package:stickers/src/data/storage.dart';
import 'package:stickers/src/dialogs/audio_attach_sheet.dart';
import 'package:stickers/src/dialogs/confirm_leave_dialog.dart';
import 'package:stickers/src/dialogs/edit_text_dialog.dart';
import 'package:stickers/src/dialogs/error_dialog.dart';
import 'package:stickers/src/dialogs/eyedropper_dialog.dart';
import 'package:stickers/src/fonts_api/fonts_registry.dart';
import 'package:stickers/src/globals.dart';
import 'package:stickers/src/pages/crop_page.dart';
import 'package:stickers/src/pages/default_page.dart';
import 'package:stickers/src/video/common.dart';
import 'package:stickers/src/video/gif_transcoder.dart';
import 'package:stickers/src/video/overlay_encode.dart';
import 'package:stickers/src/widgets/draw_layer.dart';
import 'package:stickers/src/widgets/sticker_options_map_tab.dart';
import 'package:stickers/src/widgets/text_layer.dart';
import 'package:vector_math/vector_math_64.dart' hide Colors;
import 'package:video_player/video_player.dart';

import '../util.dart';

class EditPage extends StatefulWidget {
  /// Path of the temporary image to edit
  final String? mediaPath;
  final StickerPack pack;
  final int index;
  final String? editorData;
  final bool returnResult;
  final String? originalAudioSource;
  final int? originalAudioStartMs;
  final int? originalAudioEndMs;
  final bool autoAttachAudio;
  final bool openAudioSheetOnStart;

  const EditPage(
    this.pack,
    this.index,
    this.mediaType, {
    super.key,
    this.mediaPath,
    this.editorData,
    this.returnResult = false,
    this.originalAudioSource,
    this.originalAudioStartMs,
    this.originalAudioEndMs,
    this.autoAttachAudio = false,
    this.openAudioSheetOnStart = false,
  });

  static const routeName = "/edit";

  final StickerMediaType mediaType;

  @override
  State<EditPage> createState() => _EditPageState();
}

class _EditPageState extends State<EditPage> {
  late final File _source;
  Size imageSize = const Size(0, 0);
  bool _drawing = false;
  Color _brushColor = Colors.white;
  double _brushSize = 15;
  Offset _brushPos = Offset(0, 0);
  Color? _pickedColor;
  final Curve _curve = Curves.ease;
  final List<UndoEntry> _undo = [];

  /// Draw layers removed by the last clear, with their index, so the clear can be undone.
  List<(int, DrawLayer)>? _clearedLayers;
  final double maxWidth = 200;
  String? _message;
  double? _exportProgress;
  bool _isWebpVideo = false;
  AttachedAudioDraft? _audioDraft;
  bool _loadingAudio = false;
  AudioPlaybackState _audioPlayback = const AudioPlaybackState();
  StreamSubscription<AudioPlaybackState>? _audioSub;

  // WA-audio-stickers Resolution × FPS options map state
  StickerOptionsAnalysis? _optionsAnalysis;
  StickerOptionCell? _selectedOption;
  bool _analyzingOptions = false;
  String? _optionsError;
  bool _stereoAudio = false;
  double _audioGain = 1.0;
  double _cornerRoundness = 0.0;
  String _qualityMode = 'HD';
  int _qualitySide = 384;
  int _qualityFps = 20;
  int _qualityQ = 85;
  bool _manualMap = false;
  int _maxImageMb = 1;
  int get _imageBudget => _maxImageMb * 1000000 - 8192;
  int get _animationBudget => _maxImageMb == 1 ? SoundEncodingPlanner.maxStickerBytes : _imageBudget;
  int _syncMs = 0;
  StickerFitMode _fitMode = StickerFitMode.independiente;
  int _analysisGen = 0;
  Future<void>? _analysisFuture;

  bool get _supportsOptionsMap =>
      widget.mediaType == StickerMediaType.video && widget.index != trayIndex && !widget.returnResult;

  /// The sticker is 512x512 as opposed to the canvas, which is why we need a scale factor
  double scaleFactor = 0;
  final List<EditorLayer> _layers = [];

  Iterable<EditorText> get _texts => _layers.whereType<TextLayer>().map((layer) => layer.text);

  TextLayer? _currentTextLayer;

  @override
  void initState() {
    super.initState();
    final data = widget.editorData == null ? null : _loadEditorData(widget.editorData!);
    if (data != null) {
      _source = File(data.background);
      for (final layer in data.layers) {
        _layers.add(layer is TextLayer ? _createTextLayer(layer.text, openEditor: false) : layer);
      }
    } else {
      // Without usable editor data, the sticker itself is the background.
      _source = File(widget.mediaPath ?? widget.pack.stickers[widget.index].source);
    }
    _isWebpVideo = widget.mediaType == StickerMediaType.video && _source.path.toLowerCase().endsWith('.webp');
    if (widget.mediaType == StickerMediaType.video && !_isWebpVideo) {
      final controller = VideoPlayerController.file(
        _source,
        viewType: VideoViewType.textureView,
        videoPlayerOptions: VideoPlayerOptions(mixWithOthers: true),
      );
      _controller = controller;
      controller.setLooping(true);
      controller.setVolume(0);
      controller.initialize().then((_) {
        if (!mounted) return;
        controller.play();
        setState(() {});
      });
    }
    _audioSub = AudioService.playerStream.listen((state) {
      if (!mounted) return;
      setState(() => _audioPlayback = state);
    });
    _initAudioAndOptions(data);
  }

  Future<void> _initAudioAndOptions(EditorData? data) async {
    await _initAudio(data);
    if (mounted && _supportsOptionsMap) {
      _triggerAnalyzeOptions();
    }
    if (mounted && widget.openAudioSheetOnStart && _audioDraft == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _audioDraft == null) {
          _openAudioSheet();
        }
      });
    }
  }

  void _triggerAnalyzeOptions() {
    _analysisFuture = _analyzeOptions();
  }

  Future<void> _analyzeOptions() async {
    if (!_supportsOptionsMap) return;
    final gen = ++_analysisGen;
    if (mounted) {
      setState(() {
        _analyzingOptions = true;
        _optionsError = null;
      });
    }
    try {
      final fitMode = _audioDraft != null ? _fitMode : StickerFitMode.independiente;
      final audioDurationMs = _audioDraft?.selectedDurationMs;
      final analysis = await AudioService.analyzeStickerOptions(
        mediaPath: _source.path,
        fitMode: fitMode,
        audioDurationMs: audioDurationMs,
        maxBytes: _imageBudget,
      );
      if (!mounted || gen != _analysisGen) return;
      setState(() {
        _optionsAnalysis = analysis;
        if (!_manualMap) _selectedOption = analysis.auto;
        _analyzingOptions = false;
        _optionsError = null;
      });
    } catch (e) {
      debugPrint("Could not analyze sticker options: $e");
      if (!mounted || gen != _analysisGen) return;
      setState(() {
        _analyzingOptions = false;
        _optionsError = e.toString();
      });
    }
  }

  Future<void> _initAudio(EditorData? data) async {
    if (widget.index == trayIndex || widget.returnResult) return;

    String? audioPath;
    String title = 'Audio';
    int? startMs;
    int? endMs;

    if (data?.audioSource != null && File(data!.audioSource!).existsSync()) {
      audioPath = data.audioSource!;
      title = data.audioTitle ?? baseName(audioPath);
      startMs = data.audioStartMs;
      endMs = data.audioEndMs;
    } else if (_editsExistingSticker) {
      final existing = widget.pack.stickers[widget.index];
      if (existing.audioSource != null && File(existing.audioSource!).existsSync()) {
        audioPath = existing.audioSource!;
        title = baseName(audioPath);
        startMs = 0;
        endMs = existing.audioDurationMs;
      }
    } else if (widget.autoAttachAudio &&
        widget.originalAudioSource != null &&
        File(widget.originalAudioSource!).existsSync()) {
      audioPath = widget.originalAudioSource!;
      title = baseName(audioPath);
      startMs = widget.originalAudioStartMs;
      endMs = widget.originalAudioEndMs;
    }

    if (audioPath == null) return;
    if (mounted) setState(() => _loadingAudio = true);
    try {
      final probe = await AudioService.probeAudio(audioPath);
      if (!probe.hasAudio || probe.durationMs < minSoundStickerMs) return;
      final analysis = await AudioService.analyzeWaveform(audioPath, bars: 128);
      final totalMs = max(probe.durationMs, analysis.durationMs);
      final safeStart = (startMs ?? 0).clamp(0, max(0, totalMs - minSoundStickerMs)).toInt();
      final desiredEnd = endMs ?? min(totalMs, safeStart + maxSoundStickerMs);
      final safeEnd = desiredEnd
          .clamp(
            min(totalMs, safeStart + minSoundStickerMs),
            min(totalMs, safeStart + maxSoundStickerMs),
          )
          .toInt();
      if (!mounted) return;
      setState(() {
        _audioDraft = AttachedAudioDraft(
          sourcePath: audioPath!,
          title: title,
          totalDurationMs: totalMs,
          startMs: safeStart,
          endMs: safeEnd,
          waveform: analysis.waveform,
        );
      });
    } catch (e) {
      debugPrint("Could not initialize audio: $e");
    } finally {
      if (mounted) setState(() => _loadingAudio = false);
    }
  }

  /// Returns null when the saved data can't be used.
  EditorData? _loadEditorData(String path) {
    try {
      final data = EditorData.fromJson(jsonDecode(File(path).readAsStringSync()), _rbKey);
      if (!File(data.background).existsSync()) {
        throw FileSystemException("Background not found", data.background);
      }
      return data;
    } catch (e) {
      debugPrint("Couldn't load editor data $path: $e");
      return null;
    }
  }

  TextLayer _createTextLayer(EditorText text, {bool openEditor = true}) {
    return TextLayer(
      text,
      rbKey: _rbKey,
      openNextFrame: openEditor,
      onDelete: (layer) {
        _layers.remove(layer);
        if (_currentTextLayer == layer) _currentTextLayer = null;
        setState(() {});
      },
    );
  }

  /// Whether this edits a sticker already in the pack, which can be replaced.
  bool get _editsExistingSticker => !widget.returnResult && widget.index < widget.pack.stickers.length;

  @override
  void dispose() {
    _audioSub?.cancel();
    AudioService.stop();
    if (_audioDraft?.isTemporary == true) {
      deleteTemporaryFile(_audioDraft!.sourcePath);
    }
    _controller?.dispose();
    super.dispose();
  }

  final GlobalKey _rbKey = GlobalKey();
  final GlobalKey _layersKey = GlobalKey();
  bool _exporting = false;
  VideoPlayerController? _controller;

  void _setQualityMode(String mode) {
    _qualityMode = mode;
    _manualMap = false;
    if (mode == 'Normal') {
      _qualitySide = 256; _qualityFps = 15; _qualityQ = 60;
    } else if (mode == 'HD') {
      _qualitySide = 384; _qualityFps = 20; _qualityQ = 85;
    } else if (mode == 'Ultra HD') {
      _qualitySide = 512; _qualityFps = 30; _qualityQ = 100;
    }
  }

  List<StickerOptionCell> _auraCandidates() {
    final cells = _optionsAnalysis?.cells ?? const <StickerOptionCell>[];
    StickerOptionCell make(int side, int fps) => StickerOptionCell(
      side: side, fps: fps, est: 0, estMin: 0,
      status: StickerOptionStatus.ok, score: 0,
    );
    if (_manualMap && _selectedOption != null) return [_selectedOption!];
    if (_maxImageMb > 1) {
      return [make(_qualitySide, _qualityFps), if (_qualityFps > 15) make(_qualitySide, 15), if (_qualityFps > 8) make(_qualitySide, 8)];
    }
    final fitting = cells.where((c) => c.selectable &&
        c.side <= _qualitySide && c.fps <= _qualityFps &&
        c.fps >= 5).toList();
    fitting.sort((a, b) {
      final status = (a.status == StickerOptionStatus.ok ? 0 : 1)
          .compareTo(b.status == StickerOptionStatus.ok ? 0 : 1);
      if (status != 0) return status;
      final resolution = b.side.compareTo(a.side);
      if (resolution != 0) return resolution;
      return b.fps.compareTo(a.fps);
    });
    final result = <StickerOptionCell>[];
    void add(StickerOptionCell c) {
      if (!result.any((x) => x.side == c.side && x.fps == c.fps)) result.add(c);
    }
    // Use the size estimates to avoid attempting an obviously oversized target.
    if (fitting.isNotEmpty) {
      add(fitting.first);
      final lowerFps = fitting.where((c) => c.side == result.first.side && c.fps < result.first.fps).toList();
      if (lowerFps.isNotEmpty) add(lowerFps.last);
      final lowerSide = fitting.where((c) => c.side < result.first.side && c.status == StickerOptionStatus.ok).toList();
      if (lowerSide.isNotEmpty) add(lowerSide.first);
    } else {
      add(make(_qualitySide, _qualityFps));
      add(make(_qualitySide, min(_qualityFps, 5)));
    }
    if (_selectedOption != null) add(_selectedOption!);
    if (result.isEmpty) add(make(_qualitySide, _qualityFps));
    return result;
  }

  Future<void> _showAuraControls() async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) => StatefulBuilder(
        builder: (context, refresh) => SafeArea(
          child: SingleChildScrollView(
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('AURA V3 · MAX QUALITY', style: Theme.of(context).textTheme.titleLarge),
                  const SizedBox(height: 12),
                  const Text('Tamaño máximo de imagen (WebP)'),
                  Wrap(spacing: 6, children: [
                    for (final mb in [1, 2, 5, 10, 50])
                      ChoiceChip(label: Text(mb == 50 ? 'Local 50 MB' : '$mb MB'),
                        selected: _maxImageMb == mb,
                        onSelected: (_) {
                          setState(() { _maxImageMb = mb; _manualMap = false; });
                          refresh(() {});
                          _triggerAnalyzeOptions();
                        }),
                  ]),
                  Text(_maxImageMb == 50
                    ? 'Modo local: hasta 50 MB. El envío directo sigue limitado a 10 MB.'
                    : _maxImageMb > 1
                      ? 'Experimental: WhatsApp puede rechazar el sticker. El audio sigue limitado a 1 MB.'
                      : 'Modo compatible: presupuesto de imagen de 1 MB.'),
                  const SizedBox(height: 12),
                  const Text('Calidad de exportación'),
                  Wrap(spacing: 6, children: [
                    for (final mode in ['Normal', 'HD', 'Ultra HD', 'Personalizado'])
                      ChoiceChip(label: Text(mode), selected: _qualityMode == mode,
                        onSelected: (_) { setState(() => _setQualityMode(mode)); refresh(() {}); }),
                  ]),
                  Text('$_qualitySide × $_qualitySide · Q$_qualityQ · hasta $_qualityFps FPS'),
                  if (_qualityMode == 'Personalizado') ...[
                    DropdownButton<int>(value: _qualitySide, isExpanded: true,
                      items: [256, 384, 512].map((v) => DropdownMenuItem(value: v, child: Text('$v × $v'))).toList(),
                      onChanged: (v) { if (v != null) { setState(() { _qualitySide = v; _manualMap = false; }); refresh(() {}); } }),
                    Text('Calidad WebP inicial: $_qualityQ'),
                    Slider(min: 10, max: 100, divisions: 90, value: _qualityQ.toDouble(),
                      onChanged: (v) { setState(() { _qualityQ = v.round(); _manualMap = false; }); refresh(() {}); }),
                    Text('FPS objetivo: $_qualityFps'),
                    Slider(min: 5, max: 30, divisions: 25, value: _qualityFps.toDouble(),
                      onChanged: (v) { setState(() { _qualityFps = v.round(); _manualMap = false; }); refresh(() {}); }),
                  ],
                  const Text('Objetivos adaptativos: la nitidez y los FPS dependen del tamaño máximo. Las fotos conservan 512 × 512.'),
                  if (_manualMap) const Text('La selección manual de la tabla tiene prioridad.'),
                  SwitchListTile(contentPadding: EdgeInsets.zero, title: const Text('Audio estéreo (si está disponible)'),
                    value: _stereoAudio, onChanged: (v) { setState(() => _stereoAudio = v); refresh(() {}); }),
                  const SizedBox(height: 12),
                  Text('Volumen exportado: ${(_audioGain * 100).round()}%'),
                  Slider(min: 0, max: 5, divisions: 50, value: _audioGain,
                    label: '${(_audioGain * 100).round()}%',
                    onChanged: (v) { setState(() => _audioGain = v); refresh(() {}); }),
                  const Text('Amplificación con limitador suave al exportar.'),
                  const SizedBox(height: 12),
                  Text('Redondeado: ${(_cornerRoundness * 100).round()}%'),
                  Slider(min: 0, max: 1, divisions: 20, value: _cornerRoundness,
                    label: '${(_cornerRoundness * 100).round()}%',
                    onChanged: (v) { setState(() => _cornerRoundness = v); refresh(() {}); }),
                  Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
                    for (final v in [0.0, 0.35, 1.0])
                      TextButton(onPressed: () { setState(() => _cornerRoundness = v); refresh(() {}); },
                        child: Text(v == 0 ? 'Original' : v == 1 ? 'Circular' : 'Redondo')),
                  ]),
                  FilledButton(onPressed: () => Navigator.pop(sheetContext), child: const Text('Listo')),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) {
          return;
        }
        if (_exporting || _message != null) {
          return;
        }
        bool shouldPop =
            await showDialog<bool>(
              context: context,
              builder: (builderContext) => ConfirmLeaveDialog(),
            ) ??
            false;
        if (shouldPop && context.mounted) Navigator.of(context).pop();
      },
      child: Stack(
        children: [
          DefaultActivity(
            resizeToAvoidBottomInset: false,
            appBar: AppBar(
              title: Text(AppLocalizations.of(context)!.editYourSticker),
              actions: [IconButton(tooltip: 'Volumen y forma', icon: const Icon(Icons.tune), onPressed: _exporting ? null : _showAuraControls)],
            ),
            child: SafeArea(
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final isHorizontal = constraints.maxWidth > constraints.maxHeight;
                  final double buttonSize = isHorizontal
                      ? (min(constraints.maxHeight - 48, 500 - 12)) / (colors.length / 2)
                      : min(constraints.maxWidth - 48, 500) / (colors.length / 2);

                  final colorButtons = AnimatedCrossFade(
                    sizeCurve: _curve,
                    firstCurve: _curve,
                    secondCurve: _curve,
                    firstChild: Container(),
                    secondChild: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: colors.getRange(0, (colors.length / 2).floor()).map((c) {
                            return ColorButton(
                              c,
                              size: buttonSize,
                              onTap: () => _setColor(c),
                              active: c == _brushColor,
                            );
                          }).toList(),
                        ),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: colors
                              .getRange((colors.length / 2).floor() + 1, colors.length)
                              .map(
                                (c) => ColorButton(
                                  c,
                                  size: buttonSize,
                                  onTap: () => _setColor(c),
                                  active: c == _brushColor,
                                ),
                              )
                              .toList(),
                        ),
                        SizedBox(
                          height: 10,
                        ),
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                          child: Row(
                            children: [
                              Container(
                                decoration: BoxDecoration(color: _brushColor, borderRadius: BorderRadius.circular(10)),
                                height: 7,
                                width: 7,
                              ),
                              Expanded(
                                child: Slider(
                                  activeColor: _brushColor,
                                  min: 7,
                                  max: 150,
                                  value: _brushSize,
                                  onChanged: (value) {
                                    setState(() {
                                      _brushSize = value;
                                    });
                                  },
                                ),
                              ),
                              Container(
                                decoration: BoxDecoration(color: _brushColor, borderRadius: BorderRadius.circular(25)),
                                height: 25,
                                width: 25,
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    crossFadeState: _drawing ? CrossFadeState.showSecond : CrossFadeState.showFirst,
                    duration: Duration(milliseconds: 200),
                  );

                  final drawButton = AnimatedCrossFade(
                    firstChild: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        FilledButton.tonalIcon(
                          onPressed: () {
                            setState(() {
                              _drawing = true;
                            });
                          },
                          label: Text(AppLocalizations.of(context)!.draw),
                          icon: Icon(Icons.draw),
                        ),
                      ],
                    ),
                    secondChild: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Theme(
                          data: ThemeData(
                            colorScheme: ColorScheme.fromSeed(
                              seedColor: Colors.green,
                              brightness: Theme.of(context).brightness,
                            ),
                          ),
                          child: FilledButton.icon(
                            onPressed: () {
                              setState(() {
                                _drawing = false;
                              });
                            },
                            label: Text(AppLocalizations.of(context)!.done),
                            icon: Icon(Icons.check),
                          ),
                        ),
                      ],
                    ),
                    crossFadeState: _drawing ? CrossFadeState.showSecond : CrossFadeState.showFirst,
                    duration: Duration(milliseconds: 200),
                  );

                  final bool canAttachAudio = widget.index != trayIndex && !widget.returnResult;
                  final bool isAudioPlaying =
                      _audioDraft != null && _audioPlayback.isPlaying && _audioPlayback.path == _audioDraft!.sourcePath;

                  var editButtons = Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Expanded(
                          child: FilledButton.tonalIcon(
                            onPressed: _addText,
                            label: Text(AppLocalizations.of(context)!.addText, overflow: TextOverflow.ellipsis),
                            icon: Icon(Icons.format_size),
                          ),
                        ),
                        SizedBox(width: 8),
                        Expanded(
                          child: drawButton,
                        ),
                        if (canAttachAudio) ...[
                          SizedBox(width: 8),
                          IconButton.filledTonal(
                            tooltip: AppLocalizations.of(context)!.stickerAudio,
                            style: _audioDraft != null
                                ? IconButton.styleFrom(
                                    backgroundColor: Theme.of(context).colorScheme.primaryContainer,
                                    foregroundColor: Theme.of(context).colorScheme.onPrimaryContainer,
                                  )
                                : null,
                            onPressed: _exporting ? null : _openAudioSheet,
                            icon: _loadingAudio
                                ? const SizedBox(
                                    width: 18,
                                    height: 18,
                                    child: CircularProgressIndicator(strokeWidth: 2),
                                  )
                                : Icon(_audioDraft != null ? Icons.volume_up : Icons.audiotrack),
                          ),
                        ],
                      ],
                    ),
                  );

                  final Widget audioPreviewBar = _audioDraft == null
                      ? const SizedBox.shrink()
                      : Padding(
                          padding: const EdgeInsets.only(bottom: 10),
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                            decoration: BoxDecoration(
                              color: Theme.of(context).colorScheme.secondaryContainer.withAlpha(150),
                              borderRadius: BorderRadius.circular(14),
                            ),
                            child: Row(
                              children: [
                                IconButton(
                                  visualDensity: VisualDensity.compact,
                                  icon: Icon(isAudioPlaying ? Icons.pause_circle : Icons.play_circle),
                                  color: Theme.of(context).colorScheme.primary,
                                  onPressed: _toggleAudioPreview,
                                ),
                                const SizedBox(width: 4),
                                Expanded(
                                  child: InkWell(
                                    onTap: _exporting ? null : _openAudioSheet,
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Text(
                                          _audioDraft!.title,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: Theme.of(context).textTheme.labelLarge,
                                        ),
                                        Text(
                                          '${(_audioDraft!.selectedDurationMs / 1000).toStringAsFixed(1)}s · ${AppLocalizations.of(context)!.tapToTrimAudio}',
                                          style: Theme.of(context).textTheme.labelSmall?.copyWith(
                                            color: Theme.of(context).colorScheme.onSurfaceVariant,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                                IconButton(
                                  visualDensity: VisualDensity.compact,
                                  tooltip: AppLocalizations.of(context)!.edit,
                                  icon: const Icon(Icons.tune, size: 20),
                                  onPressed: _exporting ? null : _openAudioSheet,
                                ),
                                IconButton(
                                  visualDensity: VisualDensity.compact,
                                  tooltip: AppLocalizations.of(context)!.removeAudio,
                                  icon: const Icon(Icons.close, size: 20),
                                  onPressed: _exporting ? null : _removeAudio,
                                ),
                              ],
                            ),
                          ),
                        );

                  final Widget optionsMapTab = _supportsOptionsMap
                      ? StickerOptionsMapTab(
                          analysis: _optionsAnalysis,
                          selected: _selectedOption,
                          loading: _analyzingOptions,
                          error: _optionsError,
                          hasAudio: _audioDraft != null,
                          audioDurationMs: _audioDraft?.selectedDurationMs ?? 0,
                          stereoAudio: _stereoAudio,
                          syncMs: _syncMs,
                          fitMode: _fitMode,
                          onSelectCell: (cell) {
                            setState(() { _selectedOption = cell; _manualMap = true; });
                          },
                          onStereoChanged: (val) {
                            setState(() => _stereoAudio = val);
                          },
                          onSyncMsChanged: (ms) {
                            setState(() => _syncMs = ms);
                          },
                          onFitModeChanged: (mode) {
                            if (_fitMode == mode) return;
                            setState(() => _fitMode = mode);
                            _triggerAnalyzeOptions();
                          },
                          onRecalculate: _triggerAnalyzeOptions,
                        )
                      : const SizedBox.shrink();

                  final imageDisplay = LayoutBuilder(
                    builder: (context, constraints) {
                      final newScaleFactor = constraints.biggest.width / 512;
                      if (scaleFactor != newScaleFactor) {
                        if (scaleFactor == 0) {
                          scaleFactor = newScaleFactor;
                          // We have to do this after loading from json
                          // We cannot do this in initState because scaleFactor cannot be defined there.
                          denormalizeTexts();
                        } else {
                          // The canvas was resized, e.g. on rotation; texts are in canvas coordinates.
                          _scaleTexts(newScaleFactor / scaleFactor);
                          scaleFactor = newScaleFactor;
                        }
                        for (final layer in _layers) {
                          if (layer is DrawLayer) {
                            layer.painter.scaleFactor = scaleFactor;
                          }
                        }
                      }
                      return Container(
                        decoration: BoxDecoration(borderRadius: BorderRadius.circular(constraints.biggest.width * _cornerRoundness / 2)),
                        clipBehavior: Clip.antiAlias,
                        child: RepaintBoundary(
                          key: _rbKey,
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.start,
                            crossAxisAlignment: CrossAxisAlignment.center,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                color: Colors.black,
                                child: AspectRatio(
                                  aspectRatio: 1,
                                  child: CustomPaint(
                                    painter: CheckerPainter(
                                      context,
                                      sizeCallback: (size) {
                                        if (imageSize != size) {
                                          imageSize = size;

                                          if (size.aspectRatio != 1) {
                                            // That should never happen
                                            print("Aspect ratio of sticker should be 1");
                                          }
                                          WidgetsBinding.instance.addPostFrameCallback(
                                            (timeStamp) => setState(() {}),
                                          );
                                        }
                                      },
                                    ),
                                    child: MatrixGestureDetector(
                                      behavior: HitTestBehavior.opaque,
                                      onGestureStart: onGestureStart,
                                      onMatrixUpdate:
                                          (_, translationDeltaMatrix, scaleDeltaMatrix, rotationDeltaMatrix) =>
                                              onMatrixUpdate(
                                                translationDeltaMatrix,
                                                scaleDeltaMatrix,
                                                rotationDeltaMatrix,
                                              ),
                                      child: Stack(
                                        children: [
                                          if (widget.mediaType == StickerMediaType.picture || _isWebpVideo)
                                            Image.file(_source)
                                          else if (_controller != null && _controller!.value.isInitialized)
                                            Center(
                                              child: AspectRatio(
                                                aspectRatio: _controller!.value.aspectRatio,
                                                child: VideoPlayer(_controller!),
                                              ),
                                            )
                                          else
                                            const SizedBox.expand(),
                                          // The layers are captured from here on export, without the background.
                                          Positioned.fill(
                                            child: RepaintBoundary(
                                              key: _layersKey,
                                              child: Stack(
                                                children: _layers.map((e) => Positioned.fill(child: e)).toList(),
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  );

                  final undoButtons = AnimatedCrossFade(
                    sizeCurve: _curve,
                    firstCurve: _curve,
                    secondCurve: _curve,
                    firstChild: Container(),
                    secondChild: Padding(
                      padding: isHorizontal ? EdgeInsets.zero : EdgeInsets.only(top: 12),
                      child: Row(
                        children: [
                          IconButton.filledTonal(
                            tooltip: AppLocalizations.of(context)!.undo,
                            onPressed: !_hasDrawings && _clearedLayers == null ? null : _undoDrawing,
                            icon: Icon(Icons.undo),
                          ),
                          SizedBox(
                            width: 8,
                          ),
                          IconButton.filledTonal(
                            tooltip: AppLocalizations.of(context)!.redo,
                            onPressed: _undo.isEmpty
                                ? null
                                : () {
                                    setState(() {
                                      switch (_undo.removeLast()) {
                                        case StrokeUndoEntry(:final stroke, :final painter):
                                          painter.strokes.add(stroke);
                                          painter.repaint();
                                        case ClearUndoEntry():
                                          _removeDrawings();
                                      }
                                    });
                                  },
                            icon: Icon(Icons.redo),
                          ),
                          SizedBox(
                            width: 8,
                          ),
                          Expanded(
                            child: Tooltip(
                              message: AppLocalizations.of(context)!.clearDrawings,
                              child: FilledButton.tonalIcon(
                                onPressed: _hasDrawings ? _clearDrawings : null,
                                label: Text(AppLocalizations.of(context)!.clear),
                                icon: Icon(Icons.delete),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    crossFadeState: _drawing ? CrossFadeState.showSecond : CrossFadeState.showFirst,
                    duration: Duration(milliseconds: 200),
                  );

                  var doneButton = Row(
                    children: [
                      if (_editsExistingSticker)
                        FilledButton.tonal(
                          onPressed: _exporting
                              ? null
                              : () async {
                                  await addSticker(context, replace: true);
                                },
                          child: Text(AppLocalizations.of(context)!.replace),
                        ),
                      if (_editsExistingSticker)
                        SizedBox(
                          width: 16,
                        ),
                      Expanded(
                        child: FilledButton.icon(
                          icon: Icon(Icons.done),
                          onPressed: _exporting
                              ? null
                              : () async {
                                  await addSticker(context);
                                },
                          label: Text(AppLocalizations.of(context)!.addToPack),
                        ),
                      ),
                    ],
                  );
                  if (isHorizontal) {
                    final double halfWidth = min(constraints.maxHeight - 16, min(500, constraints.maxWidth / 2 - 16));
                    return Padding(
                      padding: const EdgeInsets.all(8.0),
                      child: Center(
                        child: ConstrainedBox(
                          constraints: BoxConstraints(maxWidth: 1024),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              ConstrainedBox(
                                constraints: BoxConstraints(maxWidth: halfWidth),
                                child: imageDisplay,
                              ),
                              SizedBox(
                                width: 12,
                              ),
                              ConstrainedBox(
                                constraints: BoxConstraints(maxWidth: halfWidth),
                                child: AspectRatio(
                                  aspectRatio: 1,
                                  child: SingleChildScrollView(
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.stretch,
                                      children: [
                                        editButtons,
                                        colorButtons,
                                        undoButtons,
                                        if (_drawing) SizedBox(height: 12),
                                        audioPreviewBar,
                                        optionsMapTab,
                                        doneButton,
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    );
                  }
                  return Padding(
                    padding: const EdgeInsets.all(12.0),
                    child: Center(
                      child: SingleChildScrollView(
                        child: ConstrainedBox(
                          constraints: BoxConstraints(maxWidth: 512),
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              editButtons,
                              colorButtons,
                              imageDisplay,
                              undoButtons,
                              SizedBox(height: 12),
                              audioPreviewBar,
                              optionsMapTab,
                              doneButton,
                            ],
                          ),
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
          if (_message != null) ...[
            Positioned.fill(
              child: ModalBarrier(
                dismissible: false,
                color: Theme.of(context).colorScheme.surface.withAlpha(200),
              ),
            ),
            Positioned.fill(
              child: IgnorePointer(
                // Outside the Scaffold, so it needs its own Material for text styling
                child: Material(
                  type: MaterialType.transparency,
                  child: Center(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        Text(
                          AppLocalizations.of(context)!.exporting,
                          style: Theme.of(context).textTheme.displaySmall,
                        ),
                        const SizedBox(
                          height: 12,
                        ),
                        SizedBox(
                          height: 64,
                          width: 64,
                          child: CircularProgressIndicator(
                            year2023: false,
                            value: _exportProgress,
                          ),
                        ),
                        const SizedBox(
                          height: 12,
                        ),
                        Text(
                          _message ?? "",
                          textAlign: TextAlign.center,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  void _addText() {
    _drawing = false;
    EditorText text = EditorText(
      outlineWidth: 10,
      outlineColor: Colors.transparent,
      text: "",
      transform: Matrix4.identity(),
      fontSize: 40,
      textColor: Colors.white,
    );
    _layers.add(_createTextLayer(text));

    setState(() {});
  }

  Future<void> _openAudioSheet() async {
    await AudioService.stop();
    if (!mounted) return;
    final res = await showModalBottomSheet<Object?>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => AudioAttachSheet(
        initialDraft: _audioDraft,
        originalVideoPath: widget.originalAudioSource,
        originalVideoStartMs: widget.originalAudioStartMs,
        originalVideoEndMs: widget.originalAudioEndMs,
      ),
    );
    if (!mounted) return;
    if (res is RemoveAudioResult) {
      _removeAudio();
    } else if (res is AttachedAudioDraft) {
      final old = _audioDraft;
      if (old != null && old.isTemporary && old.sourcePath != res.sourcePath) {
        deleteTemporaryFile(old.sourcePath);
      }
      setState(() => _audioDraft = res);
      if (_supportsOptionsMap && _fitMode != StickerFitMode.independiente) {
        _triggerAnalyzeOptions();
      }
    }
  }

  Future<void> _toggleAudioPreview() async {
    final draft = _audioDraft;
    if (draft == null) return;
    if (_audioPlayback.isPlaying && _audioPlayback.path == draft.sourcePath) {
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

  void _removeAudio() {
    AudioService.stop();
    final old = _audioDraft;
    if (old?.isTemporary == true) {
      deleteTemporaryFile(old!.sourcePath);
    }
    final needReanalyze = _supportsOptionsMap && _fitMode != StickerFitMode.independiente;
    setState(() {
      _audioDraft = null;
      _fitMode = StickerFitMode.independiente;
    });
    if (needReanalyze) {
      _triggerAnalyzeOptions();
    }
  }

  Future<Uint8List> _retagBytes(
    Uint8List rawWebp, {
    required List<String> emojis,
    String? soundSha256,
  }) async {
    final inFile = File('$mediaCacheDir/retag_in_${uid()}.webp');
    final outFile = File('$mediaCacheDir/retag_out_${uid()}.webp');
    try {
      await inFile.writeAsBytes(rawWebp);
      await AudioService.retagStickerWebp(
        stickerPath: inFile.path,
        outputPath: outFile.path,
        packName: widget.pack.title,
        publisher: widget.pack.author,
        emojis: emojis,
        soundSha256: soundSha256,
        forceAnimatedForSound: false,
      );
      return await outFile.readAsBytes();
    } finally {
      try {
        if (await inFile.exists()) await inFile.delete();
      } catch (_) {}
      try {
        if (await outFile.exists()) await outFile.delete();
      } catch (_) {}
    }
  }

  Future<Uint8List> _exportWithSelectedOption(
    RenderRepaintBoundary layers,
    BuildContext context, {
    required StickerOptionCell option,
    bool allowLowQuality = false,
    EncodedAudioResult? encodedAudio,
    required List<String> emojis,
  }) async {
    File? overlayFile;
    final outFile = File('$mediaCacheDir/exported_opt_${uid()}.webp');
    try {
      if (_layers.isNotEmpty) {
        final overlay = await renderSticker(layers);
        final Uint8List overlayBytes;
        try {
          overlayBytes = await encodeWebp(overlay, const WebPConfig(lossless: true));
        } finally {
          overlay.dispose();
        }
        overlayFile = File('$mediaCacheDir/overlay_opt_${uid()}.webp');
        await overlayFile.writeAsBytes(overlayBytes);
      }

      if (mounted) {
        setState(() {
          _message =
              '${AppLocalizations.of(context)!.firstAttempt} (${option.side}×${option.side} · ${option.fps} fps)';
          _exportProgress = null;
        });
      }

      final actual = await AudioService.encodeWithOption(
        mediaPath: _source.path,
        overlayPath: overlayFile?.path,
        outputPath: outFile.path,
        side: option.side,
        fps: option.fps,
        fitMode: _audioDraft != null ? _fitMode : StickerFitMode.independiente,
        audioDurationMs: encodedAudio?.durationMs ?? _audioDraft?.selectedDurationMs,
        syncMs: _audioDraft != null ? _syncMs : 0,
        maxBytes: _imageBudget,
        packName: widget.pack.title,
        publisher: widget.pack.author,
        emojis: emojis,
        soundSha256: encodedAudio?.soundSha256,
        cornerRoundness: _cornerRoundness,
        initialQuality: _qualityQ,
        minimumQuality: allowLowQuality ? 2 : min(_qualityQ, _qualityMode == 'Normal' ? 30 : 45),
        highQuality: _qualityMode != 'Normal',
      );
      debugPrint('AURA export: ${actual["side"]}px, ${actual["fps"]} fps, Q${actual["quality"]}, ${actual["sizeBytes"]} bytes');

      return await outFile.readAsBytes();
    } finally {
      try {
        if (overlayFile != null && await overlayFile.exists()) {
          await overlayFile.delete();
        }
      } catch (_) {}
      try {
        if (await outFile.exists()) await outFile.delete();
      } catch (_) {}
    }
  }

  Future<void> addSticker(BuildContext context, {bool replace = false}) async {
    await AudioService.stop();
    setState(() {
      _exporting = true;
    });
    String? tempEncodedAudioPath;
    try {
      // If options analysis is still in flight, wait briefly so the auto-recommended cell is ready.
      if (_supportsOptionsMap && _selectedOption == null && _analysisFuture != null) {
        if (mounted) {
          setState(() {
            _message = AppLocalizations.of(context)!.calculatingOptions;
            _exportProgress = null;
          });
        }
        try {
          await _analysisFuture;
        } catch (_) {}
      }

      // Encode audio first so we have soundSha256 to embed in the WebP EXIF (WA-audio-stickers format).
      EncodedAudioResult? encodedAudio;
      if (_audioDraft != null && !widget.returnResult && widget.index != trayIndex) {
        if (mounted) {
          setState(() {
            _message = AppLocalizations.of(context)!.encodingAudio;
            _exportProgress = null;
          });
        }
        final isExternalAudio = _audioDraft!.sourcePath != widget.originalAudioSource;
        encodedAudio = await AudioService.extractAudio(
          inputPath: _audioDraft!.sourcePath,
          outputBase: '$mediaCacheDir/audio_${uid()}',
          startMs: _audioDraft!.startMs,
          endMs: _audioDraft!.endMs,
          leadMs: _audioDraft!.leadMs,
          stereo: _stereoAudio,
          bitrateKbps: _qualityMode == 'Normal' ? 32 : 64,
          fadeMs: isExternalAudio ? 8 : 0,
          gain: _audioGain,
        );
        tempEncodedAudioPath = encodedAudio.outputPath;
      }

      // Make sure the canvas shows the current state before capturing it.
      await WidgetsBinding.instance.endOfFrame;
      final layers = _layersKey.currentContext!.findRenderObject() as RenderRepaintBoundary;
      final emojis = _editsExistingSticker
          ? widget.pack.stickers[widget.index].emojis
          : (encodedAudio != null ? const ['🔊'] : const ['😀']);

      Uint8List data;
      if (widget.mediaType == StickerMediaType.picture) {
        final image = await renderSticker(layers, background: _source, cornerRoundness: _cornerRoundness);
        try {
          data = await encodeWebp(image, WebPConfig(quality: _qualityQ.toDouble(), method: 6));
          // Reserve a little room for the metadata added after encoding.
          for (var q = _qualityQ - 10; data.lengthInBytes > (encodedAudio != null || _maxImageMb > 1 ? _imageBudget : 97000) && q >= 2; q = q == 2 ? 0 : max(2, q - 10)) {
            data = await encodeWebp(image, WebPConfig(quality: q.toDouble(), method: 6));
          }
        } finally {
          image.dispose();
        }
        if (encodedAudio != null) {
          data = await _retagBytes(data, emojis: emojis, soundSha256: encodedAudio.soundSha256);
        }
      } else {
        if (!context.mounted) return;
        if (_supportsOptionsMap) {
          final candidates = _auraCandidates();
          Uint8List? exported;
          for (var i = 0; i < candidates.length; i++) {
            if (!context.mounted) return;
            try {
              exported = await _exportWithSelectedOption(
                layers, context, option: candidates[i],
                allowLowQuality: i == candidates.length - 1,
                encodedAudio: encodedAudio, emojis: emojis,
              );
              break;
            } on PlatformException catch (e) {
              if (i == candidates.length - 1 ||
                  !(e.message ?? '').contains('Sticker exceeds')) rethrow;
            }
          }
          data = exported!;
        } else {
          data = await exportAnimatedSticker(layers, context);
          if (encodedAudio != null) {
            data = await _retagBytes(data, emojis: emojis, soundSha256: encodedAudio.soundSha256);
          }
        }
      }

      if (data.lengthInBytes > (_maxImageMb * 1000000)) {
        throw Exception('El sticker supera el límite de $_maxImageMb MB. Reduce los FPS o la duración.');
      }
      final editorData = EditorData(
        background: _source.path,
        layers: _layers
            .map((layer) => layer is TextLayer ? TextLayer(_normalized(layer.text), rbKey: _rbKey) : layer)
            .toList(),
        audioSource: encodedAudio != null ? encodedAudio.outputPath : null,
        audioTitle: encodedAudio != null ? _audioDraft?.title : null,
        audioStartMs: encodedAudio != null ? 0 : null,
        audioEndMs: encodedAudio != null ? encodedAudio.durationMs : null,
      );
      if (widget.returnResult) {
        if (!context.mounted) return;
        Navigator.of(context).pop(data);
        return;
      }
      if (widget.index == trayIndex) {
        await widget.pack.setTrayData(data);
      } else {
        await addToPack(
          widget.pack,
          data,
          editorData: editorData,
          replace: replace ? widget.index : null,
          audioSource: encodedAudio?.outputPath,
          audioDurationMs: encodedAudio?.durationMs,
          audioWaveform: encodedAudio?.waveform,
        );
      }
      if (!context.mounted) return;
      final messenger = ScaffoldMessenger.maybeOf(context);
      Navigator.of(context).pop();
      Navigator.of(context).pop();
      messenger?.showSnackBar(SnackBar(content: Text('WebP guardado: ${(data.lengthInBytes / 1000000).toStringAsFixed(2)} MB')));
    } on Exception catch (e) {
      if (mounted) {
        showDialog(
          context: context,
          builder: (context) {
            return ErrorDialog(
              title: AppLocalizations.of(context)!.couldntExportSticker,
              message: AppLocalizations.of(context)!.errorMessage + e.toString(),
            );
          },
        );
      }
    } finally {
      if (tempEncodedAudioPath != null) {
        await deleteTemporaryFile(tempEncodedAudioPath);
      }
      if (mounted) {
        setState(() {
          _exporting = false;
          _message = null;
          _exportProgress = null;
        });
      }
    }
    return;
  }

  void _scaleTexts(double ratio) {
    for (EditorText text in _texts) {
      final transform = text.transform.storage;
      transform[12] *= ratio;
      transform[13] *= ratio;
      text.fontSize *= ratio;
      text.outlineWidth *= ratio;
    }
  }

  /// A copy of [text] in the 512x512 sticker coordinates editor data is saved in. Reverses [denormalizeTexts].
  EditorText _normalized(EditorText text) {
    final transform = text.transform.clone();
    transform.storage[12] /= scaleFactor;
    transform.storage[13] /= scaleFactor;
    return EditorText(
      text: text.text,
      transform: transform,
      fontSize: text.fontSize / scaleFactor * (FontsRegistry.sizeMultiplier(text.fontName) ?? 1),
      textColor: text.textColor,
      fontName: text.fontName,
      outlineColor: text.outlineColor,
      outlineWidth: text.outlineWidth / scaleFactor,
      background: text.background,
    );
  }

  void denormalizeTexts() {
    for (EditorText text in _texts) {
      final transform = text.transform.storage;
      transform[12] = transform[12] * scaleFactor;
      transform[13] = transform[13] * scaleFactor;
      text.fontSize *= scaleFactor;
      text.outlineWidth *= scaleFactor;
      text.fontSize /= FontsRegistry.sizeMultiplier(text.fontName) ?? 1;
    }
  }

  Future<Uint8List> exportAnimatedSticker(RenderRepaintBoundary layers, BuildContext context) async {
    if (_isWebpVideo && _layers.isEmpty && _cornerRoundness == 0 && _maxImageMb == 1 && await _source.length() <= _animationBudget) {
      return await _source.readAsBytes();
    }
    final overlay = await renderSticker(layers);
    final Uint8List overlayBytes;
    try {
      overlayBytes = await encodeWebp(overlay, const WebPConfig(lossless: true));
    } finally {
      overlay.dispose();
    }
    final out = File("$mediaCacheDir/overlay_${uid()}.webp");
    try {
      await out.writeAsBytes(overlayBytes);
      if (!context.mounted) throw Exception();
      return await _encodeAnimatedSticker(out, context);
    } finally {
      try {
        await out.delete();
      } catch (_) {}
    }
  }

  /// Draws the layers rendered into [out] over the background.
  Future<Uint8List> _encodeAnimatedSticker(File out, BuildContext context) async {
    if (_isWebpVideo) {
      if (context.mounted) {
        _message = AppLocalizations.of(context)!.firstAttempt;
        setState(() {});
      }
      final result = await GifTranscoder.transcodeWebpWithOverlay(
        webpPath: _source.path,
        overlayBytes: await out.readAsBytes(),
        cornerRoundness: _cornerRoundness,
        maxBytes: _animationBudget,
        initialQuality: _qualityQ,
        onProgress: (attempt, attempts, progress) {
          if (!mounted) return;
          final l10n = AppLocalizations.of(context)!;
          setState(() {
            _message = attempt == 0
                ? l10n.firstAttempt
                : attempt == attempts - 1
                ? l10n.thirdAttempt
                : l10n.secondAttempt;
            _exportProgress = progress;
          });
        },
      );
      if (result.lengthInBytes > _animationBudget) {
        if (!context.mounted) throw Exception();
        showDialog(
          context: context,
          builder: (context) {
            return ErrorDialog(
              title: AppLocalizations.of(context)!.exportWebpFailed,
              message: AppLocalizations.of(context)!.stickerTooLargeMsg,
            );
          },
        );
        throw Exception("WebP file too big");
      }
      return result;
    }
    final service = OverlayAndEncodeService();
    final output = File("$mediaCacheDir/exported_${uid()}.webp");
    Stopwatch sw = Stopwatch()..start();
    Uint8List? data;

    // Adaptive FPS/quality planner inspired by whatsapp-sound-sticker-bot (supports up to 60s under 500 KB)
    final double clipSeconds = ((_controller?.value.duration.inMilliseconds ?? 0) / 1000.0).clamp(0.5, 60.0);
    StickerEncodeSetting? setting = _maxImageMb > 1
        ? StickerEncodeSetting(fps: _qualityFps, quality: _qualityQ)
        : SoundEncodingPlanner.initialSetting(clipSeconds);
    const int maxAttempts = 6;

    try {
      for (int attempt = 0; attempt < maxAttempts && setting != null; attempt++) {
        if (context.mounted) {
          if (attempt == 0) {
            _message = "${AppLocalizations.of(context)!.firstAttempt} (${setting.fps} fps, q${setting.quality})";
          } else if (attempt == maxAttempts - 1) {
            _message = "${AppLocalizations.of(context)!.thirdAttempt} (${setting.fps} fps, q${setting.quality})";
          } else {
            _message = "${AppLocalizations.of(context)!.secondAttempt} (${setting.fps} fps, q${setting.quality})";
          }
        }
        setState(() {});
        var config = WebPConfig(
          lossless: false,
          quality: setting.quality.toDouble(),
          alphaCompression: 1,
          method: 6,
        );
        await service.start(
          videoFile: _source.path,
          overlayFile: out.path,
          outputFile: output.path,
          config: config,
          fps: setting.fps,
          cornerRoundness: _cornerRoundness,
        );
        await for (final update in service.progressStream) {
          if (update.status == Status.SUCCESS) {
            break;
          } else if (update.status == Status.RUNNING) {
            _exportProgress = update.progress;
            setState(() {});
          } else if (update.status == Status.FAILED) {
            if (context.mounted) {
              showDialog(
                context: context,
                builder: (context) {
                  return ErrorDialog(
                    title: AppLocalizations.of(context)!.exportWebpFailed,
                    message: AppLocalizations.of(context)!.exportWebpFailedMsg,
                  );
                },
              );
            }
            throw Exception("Native WebP export failed");
          }
        }
        debugPrint("Exported WebP in ${sw.elapsedMilliseconds}ms (${setting.fps}fps q${setting.quality})");
        data = await output.readAsBytes();
        debugPrint("Output size: ${(data.lengthInBytes / 1024).toStringAsFixed(1)} KiB");
        if (data.lengthInBytes <= _animationBudget) {
          break;
        }
        setting = SoundEncodingPlanner.nextLighterSetting(
          setting,
          actualBytes: data.lengthInBytes,
          durationSeconds: clipSeconds,
          budgetBytes: _animationBudget,
        );
      }
    } finally {
      service.dispose();
      try {
        await output.delete();
      } catch (_) {}
    }
    if (data == null || data.lengthInBytes > _animationBudget) {
      if (!context.mounted) throw Exception();
      Navigator.of(context).pop();
      showDialog(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(AppLocalizations.of(context)!.stickerTooLarge),
          content: Text(AppLocalizations.of(context)!.stickerTooLargeMsg),
          actions: [
            TextButton(
              onPressed: () {
                Navigator.of(context).pop();
              },
              child: Text(
                AppLocalizations.of(context)!.ok,
              ),
            ),
          ],
        ),
      );
      throw Exception("Sticker too large");
    }
    return data;
  }

  void onMatrixUpdate(Matrix4 translationDeltaMatrix, Matrix4 scaleDeltaMatrix, Matrix4 rotationDeltaMatrix) {
    if (_drawing) {
      _brushPos = Offset(_brushPos.dx + translationDeltaMatrix.row0.w, _brushPos.dy + translationDeltaMatrix.row1.w);
      final painter = (_layers.last as DrawLayer).painter;
      painter.strokes.last.points.add(_brushPos / scaleFactor);
      painter.repaint();
      setState(() {});
      return;
    }

    if (_currentTextLayer == null) return;
    // If we just use matrix here it breaks when switching between layers
    var newTransform = _currentTextLayer!.text.transform;
    newTransform = translationDeltaMatrix * newTransform;
    newTransform = scaleDeltaMatrix * newTransform;
    newTransform = rotationDeltaMatrix * newTransform;
    _currentTextLayer!.update(newTransform);
    return;
  }

  void onGestureStart(Offset focalPoint) {
    if (_drawing) {
      _undo.clear();
      _brushPos = focalPoint;
      if (_layers.lastOrNull is! DrawLayer) {
        _layers.add(DrawLayer()..painter.scaleFactor = scaleFactor);
      }
      final painter = (_layers.last as DrawLayer).painter;

      painter.strokes.add(Stroke(_brushColor, _brushSize));
      painter.repaint();
      setState(() {});
      return;
    }
    double minDistance = double.infinity;
    for (final TextLayer layer in _layers.whereType<TextLayer>()) {
      Vector4 center = Vector4(scaleFactor * 256, scaleFactor * 256, 1, 1);
      center.applyMatrix4(layer.text.transform);
      Offset position = Offset(center.x, center.y);
      Offset delta = position - focalPoint;
      if (minDistance > delta.distanceSquared) {
        minDistance = delta.distanceSquared;
        _currentTextLayer = layer;
      }
    }
    return;
  }

  void _setColor(Color c) async {
    if (c == Colors.transparent) {
      _pickedColor = await showDialog(
        context: context,
        builder: (context) => EyedropperDialog(_rbKey.currentContext!.findRenderObject() as RenderRepaintBoundary),
      );
      c = _pickedColor!;
    }
    setState(() {
      _brushColor = c;
    });
  }

  bool get _hasDrawings => _layers.whereType<DrawLayer>().any((layer) => layer.painter.strokes.isNotEmpty);

  void _clearDrawings() {
    _removeDrawings();
    _undo.clear();
    setState(() {});
  }

  /// Removes the draw layers that have strokes, keeping them in [_clearedLayers].
  void _removeDrawings() {
    _clearedLayers = [
      for (final (i, layer) in _layers.indexed)
        if (layer is DrawLayer && layer.painter.strokes.isNotEmpty) (i, layer),
    ];
    _layers.removeWhere((layer) => layer is DrawLayer && layer.painter.strokes.isNotEmpty);
  }

  void _undoDrawing() {
    // Strokes drawn after a clear are undone first, then the clear itself.
    if (_hasDrawings) {
      final layer = _layers.whereType<DrawLayer>().lastWhere((layer) => layer.painter.strokes.isNotEmpty);
      _undo.add(StrokeUndoEntry(layer.painter.strokes.removeLast(), layer.painter));
      layer.painter.repaint();
    } else {
      for (final (i, layer) in _clearedLayers!) {
        _layers.insert(min(i, _layers.length), layer);
      }
      _clearedLayers = null;
      _undo.add(ClearUndoEntry());
    }
    setState(() {});
  }

  Map<String, dynamic> toJson() {
    return {
      "layers": _layers.map((layer) => layer.toJson()).toList(),
    };
  }

  void _dumpLayers() {
    print("Layers:");
    for (final layer in _layers) {
      log(layer.toJson().toString());
    }
  }
}

/// An undone drawing action that can be redone.
sealed class UndoEntry {}

class StrokeUndoEntry extends UndoEntry {
  final Stroke stroke;
  final DrawingPainter painter;

  StrokeUndoEntry(this.stroke, this.painter);
}

class ClearUndoEntry extends UndoEntry {}

abstract class EditorLayer extends Widget {
  const EditorLayer({super.key});

  Map<String, dynamic> toJson();

  static EditorLayer fromJson(Map<String, dynamic> json, GlobalKey rbKey) {
    switch (json["type"]) {
      case "draw":
        return DrawLayer.fromJson(json);
      case "text":
        return TextLayer.fromJson(json, rbKey);
      case "image":
        throw Exception("Not supported yet");
      default:
        throw Exception("Unsupported layer type");
    }
  }
}
