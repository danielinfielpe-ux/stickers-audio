import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image/image.dart' as img;
import 'package:stickers/generated/intl/app_localizations.dart';
import 'package:stickers/src/audio/audio_service.dart';
import 'package:stickers/src/data/load_store.dart';
import 'package:stickers/src/data/sticker_pack.dart';
import 'package:stickers/src/data/storage.dart';
import 'package:stickers/src/dialogs/audio_attach_sheet.dart';
import 'package:stickers/src/dialogs/create_pack_dialog.dart';
import 'package:stickers/src/dialogs/error_dialog.dart';
import 'package:stickers/src/downloader/direct_sticker_adder.dart';
import 'package:stickers/src/downloader/social_media_models.dart';
import 'package:stickers/src/downloader/social_media_service.dart';
import 'package:stickers/src/globals.dart';
import 'package:stickers/src/pages/crop_page.dart';
import 'package:stickers/src/pages/default_page.dart';
import 'package:stickers/src/pages/multi_crop_page.dart';
import 'package:stickers/src/pages/sticker_pack_page.dart';
import 'package:stickers/src/pages/video_crop_page.dart';
import 'package:stickers/src/util.dart';
import 'package:stickers/src/video/gif_transcoder.dart';
import 'package:stickers/src/widgets/sticker_thumbnail.dart';
import 'package:video_player/video_player.dart';

class LinkDownloaderArguments {
  final StickerPack? initialPack;
  final String? initialUrl;
  final bool autoFetch;

  const LinkDownloaderArguments({
    this.initialPack,
    this.initialUrl,
    this.autoFetch = false,
  });
}

/// Integrated X/Twitter, Pinterest, TikTok & Instagram media downloader
/// with carousel selection, >1 min clip selection, device saving, and direct/edited sticker creation.
class LinkDownloaderPage extends StatefulWidget {
  static const routeName = '/link_downloader';

  final StickerPack? initialPack;
  final String? initialUrl;
  final bool autoFetch;

  const LinkDownloaderPage({
    super.key,
    this.initialPack,
    this.initialUrl,
    this.autoFetch = false,
  });

  @override
  State<LinkDownloaderPage> createState() => _LinkDownloaderPageState();
}

class _LinkDownloaderPageState extends State<LinkDownloaderPage> {
  final TextEditingController _urlController = TextEditingController();
  final FocusNode _urlFocus = FocusNode();

  SocialPlatform? _detectedInputPlatform;
  String? _clipboardDetectedUrl;
  bool _fetching = false;
  bool _busy = false;
  double? _progress;
  String? _statusMessage;
  String? _fetchError;

  ExtractedPost? _post;
  int _activeItemIndex = 0;
  final Set<int> _selectedIndices = {};
  MediaVariant? _selectedVariant;

  TargetStickerMode _mode = TargetStickerMode.staticSticker;
  StickerPack? _selectedPack;

  VideoPlayerController? _videoController;
  bool _videoReady = false;
  bool _videoMuted = false;
  bool _videoFailed = false;
  int _staticFrameTimeMs = 0;
  int _clipStartMs = 0;

  List<RecentDownloaderLink> _recentLinks = const [];

  ExtractedMediaItem? get _activeItem {
    final post = _post;
    if (post == null || post.items.isEmpty) return null;
    if (_activeItemIndex < 0 || _activeItemIndex >= post.items.length) return post.items.first;
    return post.items[_activeItemIndex];
  }

  int? get _effectiveDurationMs {
    if (_videoReady && _videoController != null && _videoController!.value.duration.inMilliseconds > 0) {
      return _videoController!.value.duration.inMilliseconds;
    }
    return _activeItem?.durationMs;
  }

  int get _modeMaxClipMs => _mode == TargetStickerMode.animatedWithAudio
      ? SocialMediaService.maxSoundStickerDurationMs
      : SocialMediaService.maxSilentStickerDurationMs;

  bool get _isOverOneMinute {
    final item = _activeItem;
    final dur = _effectiveDurationMs;
    return item?.kind == DownloadedMediaKind.video && dur != null && dur > SocialMediaService.maxSoundStickerDurationMs;
  }

  bool get _isOverHardStickerLimit {
    final item = _activeItem;
    final dur = _effectiveDurationMs;
    return item?.kind == DownloadedMediaKind.video &&
        dur != null &&
        dur > SocialMediaService.maxStickerSourceVideoDurationMs;
  }

  bool get _isAnimatedMode => _mode != TargetStickerMode.staticSticker;

  List<StickerPack> get _compatiblePacks =>
      packs.where((p) => p.animated == _isAnimatedMode && p.stickers.length < 30).toList();

  @override
  void initState() {
    super.initState();
    _selectedPack = widget.initialPack;
    if (widget.initialPack != null) {
      _mode = widget.initialPack!.animated ? TargetStickerMode.animated : TargetStickerMode.staticSticker;
    }
    _urlController.addListener(_onUrlChanged);
    _loadRecentLinks();

    if (widget.initialUrl != null && widget.initialUrl!.trim().isNotEmpty) {
      _urlController.text = widget.initialUrl!.trim();
      if (widget.autoFetch) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _fetchMedia();
        });
      }
    } else {
      _checkClipboardForLink();
    }
  }

  @override
  void dispose() {
    _urlController.removeListener(_onUrlChanged);
    _urlController.dispose();
    _urlFocus.dispose();
    _disposeVideoController();
    super.dispose();
  }

  void _onUrlChanged() {
    final detected = SocialMediaService.detectPlatform(_urlController.text);
    if (detected != _detectedInputPlatform) {
      setState(() => _detectedInputPlatform = detected);
    } else {
      setState(() {});
    }
  }

  Future<void> _loadRecentLinks() async {
    final recent = await SocialMediaService.loadRecentLinks();
    if (mounted) {
      setState(() => _recentLinks = recent);
    }
  }

  Future<void> _checkClipboardForLink() async {
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      final text = data?.text;
      if (text == null || text.isEmpty) return;
      final url = SocialMediaService.extractSupportedUrl(text);
      if (url != null && mounted && _urlController.text.trim().isEmpty) {
        setState(() => _clipboardDetectedUrl = url);
      }
    } catch (_) {}
  }

  Future<void> _pasteFromClipboard({bool autoFetch = true}) async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text?.trim();
    if (text == null || text.isEmpty) return;
    final extracted = SocialMediaService.extractSupportedUrl(text) ?? text;
    _urlController.text = extracted;
    _urlController.selection = TextSelection.collapsed(offset: extracted.length);
    setState(() => _clipboardDetectedUrl = null);
    if (autoFetch) {
      await _fetchMedia();
    }
  }

  Future<void> _fetchMedia() async {
    FocusScope.of(context).unfocus();
    final input = _urlController.text.trim();
    if (input.isEmpty || _fetching || _busy) return;

    setState(() {
      _fetching = true;
      _fetchError = null;
      _clipboardDetectedUrl = null;
    });
    await _disposeVideoController();

    try {
      final post = await SocialMediaService.fetchPost(input);
      if (!mounted) return;
      unawaited(SocialMediaService.saveRecentLink(post).then((_) => _loadRecentLinks()));

      setState(() {
        _post = post;
        _activeItemIndex = 0;
        _selectedIndices
          ..clear()
          ..add(0);
        _staticFrameTimeMs = 0;
        _clipStartMs = 0;
        final item = post.items.first;
        _selectedVariant = item.recommendedForSticker;
        _mode = _smartDefaultMode(item);
        _syncSelectedPack();
      });
      await _initPreviewForActiveItem();
    } on SocialMediaException catch (e) {
      if (!mounted) return;
      setState(() => _fetchError = _localizedError(context, e));
    } catch (e) {
      if (!mounted) return;
      setState(() => _fetchError = e.toString());
    } finally {
      if (mounted) setState(() => _fetching = false);
    }
  }

  TargetStickerMode _smartDefaultMode(ExtractedMediaItem item) {
    final initial = widget.initialPack;
    if (item.kind == DownloadedMediaKind.image) {
      return TargetStickerMode.staticSticker;
    }
    if (initial != null && !initial.animated) {
      return TargetStickerMode.staticSticker;
    }
    if (item.kind == DownloadedMediaKind.video && item.likelyHasAudio) {
      return TargetStickerMode.animatedWithAudio;
    }
    return TargetStickerMode.animated;
  }

  void _syncSelectedPack() {
    final compat = _compatiblePacks;
    if (_selectedPack != null && compat.contains(_selectedPack)) {
      return;
    }
    _selectedPack = compat.isNotEmpty ? compat.first : null;
  }

  void _clampClipStart() {
    final dur = _effectiveDurationMs;
    if (dur == null || dur <= _modeMaxClipMs) {
      _clipStartMs = 0;
      return;
    }
    final maxStart = math.max(0, dur - _modeMaxClipMs);
    if (_clipStartMs > maxStart) _clipStartMs = maxStart;
  }

  Future<void> _selectItem(int index) async {
    final post = _post;
    if (post == null || index < 0 || index >= post.items.length) return;
    await _disposeVideoController();
    setState(() {
      _activeItemIndex = index;
      if (_selectedIndices.isEmpty) {
        _selectedIndices.add(index);
      }
      final item = post.items[index];
      _selectedVariant = item.recommendedForSticker;
      _staticFrameTimeMs = 0;
      _clipStartMs = 0;
      if (item.kind == DownloadedMediaKind.image && _mode != TargetStickerMode.staticSticker) {
        _mode = TargetStickerMode.staticSticker;
      } else if (item.kind != DownloadedMediaKind.image &&
          _mode == TargetStickerMode.staticSticker &&
          widget.initialPack?.animated == true) {
        _mode = item.likelyHasAudio ? TargetStickerMode.animatedWithAudio : TargetStickerMode.animated;
      }
      _syncSelectedPack();
    });
    await _initPreviewForActiveItem();
  }

  void _toggleCarouselIndex(int index) {
    setState(() {
      if (_selectedIndices.contains(index)) {
        if (_selectedIndices.length > 1) {
          _selectedIndices.remove(index);
        }
      } else {
        _selectedIndices.add(index);
      }
    });
  }

  void _toggleSelectAllCarousel() {
    final post = _post;
    if (post == null) return;
    setState(() {
      if (_selectedIndices.length == post.items.length) {
        _selectedIndices
          ..clear()
          ..add(_activeItemIndex);
      } else {
        _selectedIndices
          ..clear()
          ..addAll(List.generate(post.items.length, (i) => i));
      }
    });
  }

  Future<void> _selectVariant(MediaVariant variant) async {
    if (_selectedVariant?.url == variant.url) return;
    await _disposeVideoController();
    setState(() {
      _selectedVariant = variant;
    });
    await _initPreviewForActiveItem();
  }

  Future<void> _initPreviewForActiveItem() async {
    final item = _activeItem;
    final variant = _selectedVariant;
    if (item == null || variant == null) return;
    if (variant.extension != 'mp4') return;

    final headers = <String, String>{};
    final host = Uri.tryParse(variant.url)?.host.toLowerCase() ?? '';
    if (host.contains('tiktok') || host.contains('tikwm') || host.contains('byted') || host.contains('muscdn')) {
      headers['Referer'] = 'https://www.tiktok.com/';
    } else if (host.contains('instagram') || host.contains('fbcdn')) {
      headers['Referer'] = 'https://www.instagram.com/';
    }

    final controller = VideoPlayerController.networkUrl(
      Uri.parse(variant.url),
      httpHeaders: headers,
      videoPlayerOptions: VideoPlayerOptions(mixWithOthers: true),
    );
    _videoController = controller;
    setState(() {
      _videoReady = false;
      _videoFailed = false;
      _videoMuted = item.kind == DownloadedMediaKind.gif;
    });
    try {
      await controller.initialize();
      if (!mounted || _videoController != controller) {
        await controller.dispose();
        return;
      }
      await controller.setLooping(true);
      await controller.setVolume(_videoMuted ? 0 : 1);
      await controller.play();
      setState(() {
        _videoReady = true;
        _clampClipStart();
      });
    } catch (_) {
      if (mounted && _videoController == controller) {
        setState(() => _videoFailed = true);
      }
    }
  }

  Future<void> _disposeVideoController() async {
    final old = _videoController;
    _videoController = null;
    _videoReady = false;
    _videoFailed = false;
    if (old != null) {
      await old.dispose();
    }
  }

  Future<void> _createNewPack() async {
    final created = await showDialog<StickerPack?>(
      context: context,
      builder: (_) => CreatePackDialog(packs, initialAnimated: _isAnimatedMode),
    );
    if (created == null || !mounted) return;
    await savePacks(packs);
    homeState?.update();
    setState(() {
      _mode = created.animated
          ? (_activeItem?.likelyHasAudio == true ? TargetStickerMode.animatedWithAudio : TargetStickerMode.animated)
          : TargetStickerMode.staticSticker;
      _selectedPack = created;
      _clampClipStart();
    });
  }

  List<int> _resolvedTargetIndices() {
    final post = _post;
    if (post == null) return const [];
    if (_selectedIndices.isEmpty) return [_activeItemIndex];
    final sorted = _selectedIndices.where((i) => i >= 0 && i < post.items.length).toList()..sort();
    return sorted.isEmpty ? [_activeItemIndex] : sorted;
  }

  Future<void> _saveToDevice() async {
    final post = _post;
    if (post == null || _busy) return;
    final targets = _resolvedTargetIndices();
    if (targets.isEmpty) return;

    final l10n = AppLocalizations.of(context)!;
    final tempToDelete = <String>[];

    setState(() {
      _busy = true;
      _progress = 0;
      _statusMessage = l10n.downloadingMedia;
    });

    try {
      int savedCount = 0;
      for (int idx = 0; idx < targets.length; idx++) {
        final itemIndex = targets[idx];
        final item = post.items[itemIndex];
        final variant = (itemIndex == _activeItemIndex && _selectedVariant != null)
            ? _selectedVariant!
            : item.bestVariant;

        final dl = await SocialMediaService.downloadVariant(
          variant,
          item.kind,
          onProgress: (received, total) {
            if (!mounted) return;
            final itemProg = total != null && total > 0 ? received / total : 0.5;
            final overall = ((idx + itemProg) / targets.length).clamp(0.0, 1.0);
            setState(() {
              _progress = overall;
              _statusMessage = targets.length > 1
                  ? '${l10n.downloadingMediaProgress((overall * 100).round())} (${idx + 1}/${targets.length})'
                  : l10n.downloadingMediaProgress((overall * 100).round());
            });
          },
        );
        tempToDelete.add(dl.filePath);
        final savedDirectly = await SocialMediaService.saveToDevice(dl);
        if (savedDirectly) savedCount++;
      }

      if (!mounted) return;
      if (savedCount > 0) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              savedCount > 1 ? l10n.savedMultipleToDevice(savedCount) : l10n.savedToDevice,
            ),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } on SocialMediaException catch (e) {
      if (mounted) _showErrorDialog(_localizedError(context, e));
    } catch (e) {
      if (mounted) _showErrorDialog(e.toString());
    } finally {
      for (final p in tempToDelete) {
        await deleteTemporaryFile(p);
      }
      if (mounted) {
        setState(() {
          _busy = false;
          _progress = null;
          _statusMessage = null;
        });
      }
    }
  }

  Future<void> _editAndAdd() async {
    final post = _post;
    final item = _activeItem;
    final variant = _selectedVariant;
    final pack = _selectedPack;
    if (post == null || item == null || variant == null || pack == null || _busy) return;
    if (_isOverHardStickerLimit) return;

    final l10n = AppLocalizations.of(context)!;
    final tempToDelete = <String>[];

    setState(() {
      _busy = true;
      _progress = 0;
      _statusMessage = l10n.downloadingMedia;
    });

    try {
      await _videoController?.pause();

      final targets = _resolvedTargetIndices();
      final isMultiImage =
          _mode == TargetStickerMode.staticSticker &&
          targets.length > 1 &&
          targets.every((i) => post.items[i].kind == DownloadedMediaKind.image);

      if (isMultiImage) {
        final remaining = 30 - pack.stickers.length;
        final capped = targets.take(remaining).toList();
        final paths = <String>[];
        for (int idx = 0; idx < capped.length; idx++) {
          final targetItem = post.items[capped[idx]];
          final dl = await SocialMediaService.downloadVariant(
            targetItem.bestVariant,
            targetItem.kind,
            onProgress: (received, total) {
              if (!mounted) return;
              final itemProg = total != null && total > 0 ? received / total : 0.5;
              final overall = ((idx + itemProg) / capped.length).clamp(0.0, 1.0);
              setState(() {
                _progress = overall;
                _statusMessage = l10n.downloadingMediaProgress((overall * 100).round());
              });
            },
          );
          tempToDelete.add(dl.filePath);
          paths.add(dl.filePath);
        }
        if (!mounted) return;
        setState(() {
          _busy = false;
          _progress = null;
          _statusMessage = null;
        });
        final beforeCount = pack.stickers.length;
        await Navigator.of(context).push<void>(
          MaterialPageRoute(
            builder: (_) => MultiCropPage(
              pack: pack,
              paths: paths,
              selectionWasLimited: targets.length > remaining,
            ),
          ),
        );
        homeState?.update();
        if (mounted && pack.stickers.length > beforeCount) {
          _showAddedSnackBar(pack, count: pack.stickers.length - beforeCount);
        }
        return;
      }

      // Single active item edit
      final dl = await SocialMediaService.downloadVariant(
        variant,
        item.kind,
        onProgress: (received, total) {
          if (!mounted) return;
          final p = total != null && total > 0 ? (received / total).clamp(0.0, 1.0) : null;
          setState(() {
            _progress = p;
            _statusMessage = p != null ? l10n.downloadingMediaProgress((p * 100).round()) : l10n.downloadingMedia;
          });
        },
      );
      tempToDelete.add(dl.filePath);

      if (!mounted) return;
      final beforeCount = pack.stickers.length;

      if (_mode == TargetStickerMode.staticSticker) {
        String cropSourcePath = dl.filePath;
        if (dl.isVideoContainer) {
          setState(() {
            _progress = null;
            _statusMessage = l10n.processingSticker;
          });
          cropSourcePath = await SocialMediaService.extractVideoFrame(
            dl.filePath,
            timeMs: _staticFrameTimeMs,
          );
          tempToDelete.add(cropSourcePath);
        } else if (GifTranscoder.isGifFile(dl.filePath)) {
          cropSourcePath = await _extractGifFirstFramePng(dl.filePath);
          tempToDelete.add(cropSourcePath);
        }
        if (!mounted) return;
        setState(() {
          _busy = false;
          _progress = null;
          _statusMessage = null;
        });
        await Navigator.of(context).pushNamed(
          CropPage.routeName,
          arguments: EditArguments(
            pack: pack,
            index: pack.stickers.length,
            mediaPath: cropSourcePath,
          ),
        );
      } else {
        setState(() {
          _busy = false;
          _progress = null;
          _statusMessage = null;
        });
        await Navigator.of(context).pushNamed(
          VideoCropPage.routeName,
          arguments: EditArguments(
            pack: pack,
            index: pack.stickers.length,
            mediaPath: dl.filePath,
            initialKeepAudio: _mode == TargetStickerMode.animatedWithAudio,
            openAudioSheetOnStart: _mode == TargetStickerMode.animatedWithAudio,
            maxInitialClipMs: _modeMaxClipMs,
          ),
        );
      }

      homeState?.update();
      if (mounted && pack.stickers.length > beforeCount) {
        _showAddedSnackBar(pack);
      }
    } on SocialMediaException catch (e) {
      if (mounted) _showErrorDialog(_localizedError(context, e));
    } catch (e) {
      if (mounted) _showErrorDialog(e.toString());
    } finally {
      for (final p in tempToDelete) {
        await deleteTemporaryFile(p);
      }
      if (mounted) {
        setState(() {
          _busy = false;
          _progress = null;
          _statusMessage = null;
        });
      }
    }
  }

  Future<void> _addDirect() async {
    final post = _post;
    final item = _activeItem;
    final variant = _selectedVariant;
    final pack = _selectedPack;
    if (post == null || item == null || variant == null || pack == null || _busy) return;
    if (_isOverHardStickerLimit) return;

    final l10n = AppLocalizations.of(context)!;
    final tempToDelete = <String>[];

    setState(() {
      _busy = true;
      _progress = 0;
      _statusMessage = l10n.downloadingMedia;
    });

    try {
      await _videoController?.pause();

      final rawTargets = _resolvedTargetIndices();
      final filteredTargets = _mode == TargetStickerMode.staticSticker
          ? rawTargets
          : rawTargets.where((i) => post.items[i].kind != DownloadedMediaKind.image).toList();
      final remaining = 30 - pack.stickers.length;
      final targets = filteredTargets.take(remaining).toList();
      if (targets.isEmpty) return;

      // Batch direct addition when multiple carousel items are selected
      if (targets.length > 1) {
        int added = 0;
        for (int idx = 0; idx < targets.length; idx++) {
          final targetIdx = targets[idx];
          final targetItem = post.items[targetIdx];
          final targetVariant = (targetIdx == _activeItemIndex && _selectedVariant != null)
              ? _selectedVariant!
              : targetItem.recommendedForSticker;

          final dl = await SocialMediaService.downloadVariant(
            targetVariant,
            targetItem.kind,
            onProgress: (received, total) {
              if (!mounted) return;
              final itemProg = total != null && total > 0 ? received / total : 0.5;
              final overall = ((idx + itemProg) / targets.length).clamp(0.0, 1.0);
              setState(() {
                _progress = overall;
                _statusMessage =
                    '${l10n.downloadingMediaProgress((overall * 100).round())} (${idx + 1}/${targets.length})';
              });
            },
          );
          tempToDelete.add(dl.filePath);

          if (dl.isVideoContainer) {
            final info = await SocialMediaService.probeVideoInfo(dl.filePath);
            if (info.durationMs > SocialMediaService.maxStickerSourceVideoDurationMs) {
              continue;
            }
          }

          if (mounted) {
            setState(() {
              _progress = null;
              _statusMessage = '${l10n.processingSticker} (${idx + 1}/${targets.length})';
            });
          }

          var effectiveMode = _mode;
          if (_mode == TargetStickerMode.animatedWithAudio) {
            bool hasAudio = false;
            if (dl.isVideoContainer) {
              final probe = await AudioService.probeAudio(dl.filePath);
              hasAudio = probe.hasAudio && probe.durationMs >= minSoundStickerMs;
            }
            if (!hasAudio) effectiveMode = TargetStickerMode.animated;
          }

          await DirectStickerAdder.addDirect(
            pack: pack,
            file: dl,
            mode: effectiveMode,
            staticFrameTimeMs: targetIdx == _activeItemIndex ? _staticFrameTimeMs : 0,
            clipStartMs: targetIdx == _activeItemIndex ? _clipStartMs : 0,
          );
          added++;
        }
        homeState?.update();
        if (mounted && added > 0) {
          setState(() {});
          _showAddedSnackBar(pack, count: added);
        }
        return;
      }

      // Single item direct addition
      final dl = await SocialMediaService.downloadVariant(
        variant,
        item.kind,
        onProgress: (received, total) {
          if (!mounted) return;
          final p = total != null && total > 0 ? (received / total).clamp(0.0, 1.0) : null;
          setState(() {
            _progress = p;
            _statusMessage = p != null ? l10n.downloadingMediaProgress((p * 100).round()) : l10n.downloadingMedia;
          });
        },
      );
      tempToDelete.add(dl.filePath);

      if (dl.isVideoContainer && _mode != TargetStickerMode.staticSticker) {
        final info = await SocialMediaService.probeVideoInfo(dl.filePath);
        if (info.durationMs > SocialMediaService.maxStickerSourceVideoDurationMs) {
          throw const SocialMediaException(
            SocialMediaErrorCode.videoTooLong,
            'Video exceeds 10 minute limit for sticker conversion',
          );
        }
      }

      AttachedAudioDraft? externalAudio;
      if (_mode == TargetStickerMode.animatedWithAudio) {
        bool hasEmbeddedAudio = false;
        if (dl.isVideoContainer) {
          final probe = await AudioService.probeAudio(dl.filePath);
          hasEmbeddedAudio = probe.hasAudio && probe.durationMs >= minSoundStickerMs;
        }
        if (!hasEmbeddedAudio) {
          if (!mounted) return;
          final res = await showModalBottomSheet<Object?>(
            context: context,
            isScrollControlled: true,
            showDragHandle: true,
            shape: const RoundedRectangleBorder(
              borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
            ),
            builder: (_) => const AudioAttachSheet(),
          );
          if (res is! AttachedAudioDraft) {
            return;
          }
          externalAudio = res;
          if (res.isTemporary) {
            tempToDelete.add(res.sourcePath);
          }
        }
      }

      if (!mounted) return;
      setState(() {
        _progress = null;
        _statusMessage = l10n.processingSticker;
      });

      await DirectStickerAdder.addDirect(
        pack: pack,
        file: dl,
        mode: _mode,
        staticFrameTimeMs: _staticFrameTimeMs,
        clipStartMs: _clipStartMs,
        externalAudio: externalAudio,
        onProgress: (p) {
          if (!mounted) return;
          setState(() {
            _progress = p;
            _statusMessage = l10n.processingSticker;
          });
        },
      );

      homeState?.update();
      if (mounted) {
        setState(() {});
        _showAddedSnackBar(pack);
      }
    } on SocialMediaException catch (e) {
      if (mounted) _showErrorDialog(_localizedError(context, e));
    } catch (e) {
      if (mounted) _showErrorDialog(e.toString());
    } finally {
      for (final p in tempToDelete) {
        await deleteTemporaryFile(p);
      }
      if (mounted) {
        setState(() {
          _busy = false;
          _progress = null;
          _statusMessage = null;
        });
      }
    }
  }

  Future<String> _extractGifFirstFramePng(String gifPath) async {
    final bytes = await File(gifPath).readAsBytes();
    final decoded = img.decodeGif(bytes);
    if (decoded == null) {
      throw const SocialMediaException(SocialMediaErrorCode.noMediaFound, 'Could not decode GIF');
    }
    final first = decoded.frames.isNotEmpty ? decoded.frames.first : decoded;
    final png = img.encodePng(first);
    await Directory(mediaCacheDir).create(recursive: true);
    final outPath = '$mediaCacheDir/gif_crop_${uid()}.png';
    await File(outPath).writeAsBytes(png, flush: true);
    return outPath;
  }

  void _showAddedSnackBar(StickerPack pack, {int count = 1}) {
    final l10n = AppLocalizations.of(context)!;
    final openedFromSamePack = widget.initialPack?.id == pack.id;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          count > 1 ? l10n.addedMultipleToPackSuccess(count, pack.title) : l10n.addedToPackSuccess(pack.title),
        ),
        behavior: SnackBarBehavior.floating,
        action: openedFromSamePack
            ? null
            : SnackBarAction(
                label: l10n.viewPack,
                onPressed: () {
                  Navigator.of(context).pushNamed(
                    StickerPackPage.routeName,
                    arguments: pack,
                  );
                },
              ),
      ),
    );
  }

  void _showErrorDialog(String message) {
    showDialog(
      context: context,
      builder: (_) => ErrorDialog(
        title: AppLocalizations.of(context)!.couldntLoadMedia,
        message: message,
      ),
    );
  }

  String _localizedError(BuildContext context, SocialMediaException e) {
    final l10n = AppLocalizations.of(context)!;
    switch (e.code) {
      case SocialMediaErrorCode.invalidUrl:
        return l10n.linkMediaErrorInvalid;
      case SocialMediaErrorCode.unsupportedHost:
        return l10n.linkMediaErrorUnsupported;
      case SocialMediaErrorCode.notFound:
        return l10n.linkMediaErrorNotFound;
      case SocialMediaErrorCode.noMediaFound:
        return l10n.linkMediaErrorNoMedia;
      case SocialMediaErrorCode.fileTooLarge:
        return l10n.linkMediaErrorTooLarge;
      case SocialMediaErrorCode.timeout:
        return l10n.linkMediaErrorTimeout;
      case SocialMediaErrorCode.networkError:
        return '${l10n.linkMediaErrorNetwork}\n${e.message}';
      case SocialMediaErrorCode.noAudio:
        return l10n.noAudioTrackFound;
      case SocialMediaErrorCode.videoTooLong:
        return l10n.videoTooLongForSticker;
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final theme = Theme.of(context);
    final post = _post;
    final activeItem = _activeItem;

    return PopScope(
      canPop: !_busy,
      child: DefaultActivity(
        appBar: AppBar(
          title: Text(l10n.linkDownloaderTitle),
        ),
        child: SafeArea(
          child: Column(
            children: [
              Expanded(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _buildInputCard(context, l10n, theme),
                      if (_fetchError != null) ...[
                        const SizedBox(height: 12),
                        _buildErrorCard(theme, _fetchError!),
                      ],
                      if (post != null && activeItem != null) ...[
                        const SizedBox(height: 16),
                        _buildPreviewCard(context, l10n, theme, post, activeItem),
                        const SizedBox(height: 16),
                        _buildDestinationCard(context, l10n, theme, activeItem),
                      ],
                      if (post == null && _recentLinks.isNotEmpty) ...[
                        const SizedBox(height: 16),
                        _buildRecentLinksSection(context, l10n, theme),
                      ],
                    ],
                  ),
                ),
              ),
              if (post != null && activeItem != null) _buildBottomActionBar(context, l10n, theme),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildInputCard(BuildContext context, AppLocalizations l10n, ThemeData theme) {
    final surface = ElevationOverlay.applySurfaceTint(
      theme.colorScheme.surface,
      theme.colorScheme.primary,
      2,
    );
    return Card(
      elevation: 0,
      color: surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(20),
        side: BorderSide(color: theme.colorScheme.outlineVariant.withValues(alpha: 0.6)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                _PlatformBadge(
                  label: 'X / Twitter',
                  icon: Icons.alternate_email,
                  active: _detectedInputPlatform == SocialPlatform.twitter,
                ),
                _PlatformBadge(
                  label: 'Pinterest',
                  icon: Icons.push_pin_outlined,
                  active: _detectedInputPlatform == SocialPlatform.pinterest,
                ),
                _PlatformBadge(
                  label: 'TikTok',
                  icon: Icons.music_note,
                  active: _detectedInputPlatform == SocialPlatform.tiktok,
                ),
                _PlatformBadge(
                  label: 'Instagram',
                  icon: Icons.camera_alt_outlined,
                  active: _detectedInputPlatform == SocialPlatform.instagram,
                ),
              ],
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _urlController,
              focusNode: _urlFocus,
              enabled: !_fetching && !_busy,
              keyboardType: TextInputType.url,
              textInputAction: TextInputAction.search,
              onSubmitted: (_) => _fetchMedia(),
              decoration: InputDecoration(
                hintText: l10n.pasteTwitterOrPinterestLink,
                prefixIcon: Icon(_platformIcon(_detectedInputPlatform)),
                suffixIcon: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (_urlController.text.isNotEmpty)
                      IconButton(
                        tooltip: l10n.clear,
                        icon: const Icon(Icons.close),
                        onPressed: _fetching || _busy
                            ? null
                            : () {
                                _disposeVideoController();
                                setState(() {
                                  _urlController.clear();
                                  _fetchError = null;
                                  _post = null;
                                  _selectedIndices.clear();
                                });
                              },
                      ),
                    IconButton(
                      tooltip: l10n.paste,
                      icon: const Icon(Icons.content_paste),
                      onPressed: _fetching || _busy ? null : () => _pasteFromClipboard(autoFetch: true),
                    ),
                  ],
                ),
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(14)),
                filled: true,
                fillColor: theme.colorScheme.surface,
              ),
            ),
            if (_clipboardDetectedUrl != null) ...[
              const SizedBox(height: 8),
              Align(
                alignment: Alignment.centerLeft,
                child: ActionChip(
                  avatar: Icon(
                    _platformIcon(SocialMediaService.detectPlatform(_clipboardDetectedUrl!)),
                    size: 18,
                  ),
                  label: Text(l10n.pasteDetectedLink),
                  onPressed: _fetching || _busy ? null : () => _pasteFromClipboard(autoFetch: true),
                ),
              ),
            ],
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: (_fetching || _busy || _urlController.text.trim().isEmpty) ? null : _fetchMedia,
              icon: _fetching
                  ? SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: theme.colorScheme.onPrimary,
                      ),
                    )
                  : const Icon(Icons.search),
              label: Text(_fetching ? l10n.fetchingMedia : l10n.fetchMedia),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildErrorCard(ThemeData theme, String error) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: theme.colorScheme.errorContainer,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(
        children: [
          Icon(Icons.error_outline, color: theme.colorScheme.onErrorContainer),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              error,
              style: TextStyle(color: theme.colorScheme.onErrorContainer),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPreviewCard(
    BuildContext context,
    AppLocalizations l10n,
    ThemeData theme,
    ExtractedPost post,
    ExtractedMediaItem item,
  ) {
    final surface = ElevationOverlay.applySurfaceTint(
      theme.colorScheme.surface,
      theme.colorScheme.primary,
      2,
    );
    final isVideoPreview = _selectedVariant?.extension == 'mp4' && _videoController != null && !_videoFailed;
    final durMs = _effectiveDurationMs;
    final showClipStartSlider =
        _mode != TargetStickerMode.staticSticker &&
        item.kind == DownloadedMediaKind.video &&
        durMs != null &&
        durMs > _modeMaxClipMs &&
        !_isOverHardStickerLimit;
    final allSelected = _selectedIndices.length == post.items.length;

    return Card(
      elevation: 0,
      color: surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(20),
        side: BorderSide(color: theme.colorScheme.outlineVariant.withValues(alpha: 0.6)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(_platformIcon(post.platform), size: 18, color: theme.colorScheme.primary),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    post.author ?? _platformLabel(post.platform),
                    style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                Chip(
                  visualDensity: VisualDensity.compact,
                  label: Text(_mediaKindBadge(item, durMs)),
                ),
              ],
            ),
            if (post.title != null && post.title!.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(
                post.title!,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
              ),
            ],
            const SizedBox(height: 10),
            ClipRRect(
              borderRadius: BorderRadius.circular(14),
              child: Container(
                height: 240,
                color: Colors.black12,
                child: isVideoPreview ? _buildVideoPreview(theme) : _buildImagePreview(item),
              ),
            ),
            if (_isOverOneMinute) ...[
              const SizedBox(height: 10),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(
                  color: _isOverHardStickerLimit
                      ? theme.colorScheme.errorContainer
                      : theme.colorScheme.secondaryContainer,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Row(
                  children: [
                    Icon(
                      _isOverHardStickerLimit ? Icons.warning_amber_rounded : Icons.schedule,
                      size: 18,
                      color: _isOverHardStickerLimit
                          ? theme.colorScheme.onErrorContainer
                          : theme.colorScheme.onSecondaryContainer,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _isOverHardStickerLimit
                            ? l10n.videoTooLongForSticker
                            : l10n.videoOverOneMinuteNotice(_formatMs(durMs ?? 0)),
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: _isOverHardStickerLimit
                              ? theme.colorScheme.onErrorContainer
                              : theme.colorScheme.onSecondaryContainer,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
            if (showClipStartSlider) ...[
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      l10n.clipStartLabel,
                      style: theme.textTheme.labelMedium,
                    ),
                  ),
                  Text(
                    '${_formatMs(_clipStartMs)} – ${_formatMs(math.min(durMs, _clipStartMs + _modeMaxClipMs))}',
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: theme.colorScheme.primary,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ],
              ),
              Slider(
                value: _clipStartMs.toDouble().clamp(0, (durMs - _modeMaxClipMs).toDouble()),
                min: 0,
                max: math.max(1, durMs - _modeMaxClipMs).toDouble(),
                onChanged: _busy
                    ? null
                    : (val) {
                        setState(() => _clipStartMs = val.round());
                        if (_videoReady) {
                          _videoController?.seekTo(Duration(milliseconds: val.round()));
                        }
                      },
              ),
            ],
            if (_mode == TargetStickerMode.staticSticker &&
                isVideoPreview &&
                _videoReady &&
                _videoController!.value.duration.inMilliseconds > 500) ...[
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      l10n.frameTimeLabel,
                      style: theme.textTheme.labelMedium,
                    ),
                  ),
                  Text(
                    '${(_staticFrameTimeMs / 1000).toStringAsFixed(1)}s',
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: theme.colorScheme.primary,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ],
              ),
              Slider(
                value: _staticFrameTimeMs.toDouble().clamp(
                  0,
                  _videoController!.value.duration.inMilliseconds.toDouble(),
                ),
                min: 0,
                max: _videoController!.value.duration.inMilliseconds.toDouble(),
                onChanged: _busy
                    ? null
                    : (val) {
                        setState(() => _staticFrameTimeMs = val.round());
                        _videoController?.pause();
                        _videoController?.seekTo(Duration(milliseconds: val.round()));
                      },
              ),
            ],
            if (post.items.length > 1) ...[
              const SizedBox(height: 12),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    l10n.carouselSelectionCount(_selectedIndices.length, post.items.length),
                    style: theme.textTheme.labelMedium?.copyWith(fontWeight: FontWeight.w600),
                  ),
                  TextButton(
                    onPressed: _busy ? null : _toggleSelectAllCarousel,
                    child: Text(allSelected ? l10n.onlyCurrentItem : l10n.selectAllItems),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              SizedBox(
                height: 76,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  itemCount: post.items.length,
                  separatorBuilder: (_, _) => const SizedBox(width: 8),
                  itemBuilder: (context, idx) {
                    final entry = post.items[idx];
                    final isCurrent = idx == _activeItemIndex;
                    final isChecked = _selectedIndices.contains(idx);
                    final thumb = entry.thumbnailUrl ?? entry.bestVariant.url;
                    return GestureDetector(
                      onTap: _busy ? null : () => _selectItem(idx),
                      child: Container(
                        width: 76,
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(
                            color: isCurrent ? theme.colorScheme.primary : theme.colorScheme.outlineVariant,
                            width: isCurrent ? 2.5 : 1,
                          ),
                        ),
                        clipBehavior: Clip.antiAlias,
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            Image.network(
                              thumb,
                              fit: BoxFit.cover,
                              errorBuilder: (_, _, _) => const Icon(Icons.broken_image_outlined),
                            ),
                            if (entry.kind != DownloadedMediaKind.image)
                              Positioned(
                                left: 4,
                                bottom: 4,
                                child: Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                                  decoration: BoxDecoration(
                                    color: Colors.black54,
                                    borderRadius: BorderRadius.circular(4),
                                  ),
                                  child: Text(
                                    entry.kind == DownloadedMediaKind.gif ? 'GIF' : 'VID',
                                    style: const TextStyle(color: Colors.white, fontSize: 10),
                                  ),
                                ),
                              ),
                            Positioned(
                              top: 3,
                              right: 3,
                              child: GestureDetector(
                                onTap: _busy ? null : () => _toggleCarouselIndex(idx),
                                child: Container(
                                  padding: const EdgeInsets.all(3),
                                  decoration: BoxDecoration(
                                    shape: BoxShape.circle,
                                    color: isChecked ? theme.colorScheme.primary : Colors.black54,
                                  ),
                                  child: Icon(
                                    isChecked ? Icons.check : Icons.add,
                                    size: 14,
                                    color: Colors.white,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
            ],
            if (item.variants.length > 1) ...[
              const SizedBox(height: 12),
              Text(l10n.qualityLabel, style: theme.textTheme.labelMedium),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: item.variants.map((v) {
                  final selected = _selectedVariant?.url == v.url;
                  return ChoiceChip(
                    label: Text(v.label),
                    selected: selected,
                    onSelected: _busy ? null : (_) => _selectVariant(v),
                  );
                }).toList(),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildVideoPreview(ThemeData theme) {
    final controller = _videoController!;
    if (!_videoReady) {
      return Stack(
        fit: StackFit.expand,
        children: [
          if (_activeItem?.thumbnailUrl != null) Image.network(_activeItem!.thumbnailUrl!, fit: BoxFit.contain),
          const Center(child: CircularProgressIndicator()),
        ],
      );
    }
    return Stack(
      alignment: Alignment.center,
      children: [
        Center(
          child: AspectRatio(
            aspectRatio: controller.value.aspectRatio > 0 ? controller.value.aspectRatio : 1,
            child: VideoPlayer(controller),
          ),
        ),
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.translucent,
            onTap: () {
              setState(() {
                if (controller.value.isPlaying) {
                  controller.pause();
                } else {
                  controller.play();
                }
              });
            },
            child: AnimatedOpacity(
              opacity: controller.value.isPlaying ? 0.0 : 1.0,
              duration: const Duration(milliseconds: 180),
              child: Center(
                child: Container(
                  padding: const EdgeInsets.all(10),
                  decoration: const BoxDecoration(shape: BoxShape.circle, color: Colors.black54),
                  child: const Icon(Icons.play_arrow, color: Colors.white, size: 32),
                ),
              ),
            ),
          ),
        ),
        Positioned(
          right: 8,
          bottom: 8,
          child: IconButton.filledTonal(
            style: IconButton.styleFrom(backgroundColor: Colors.black54, foregroundColor: Colors.white),
            icon: Icon(_videoMuted ? Icons.volume_off : Icons.volume_up, size: 20),
            onPressed: () {
              setState(() {
                _videoMuted = !_videoMuted;
                controller.setVolume(_videoMuted ? 0 : 1);
              });
            },
          ),
        ),
      ],
    );
  }

  Widget _buildImagePreview(ExtractedMediaItem item) {
    final url = item.thumbnailUrl ?? _selectedVariant?.url ?? item.bestVariant.url;
    return Image.network(
      url,
      fit: BoxFit.contain,
      loadingBuilder: (context, child, loadingProgress) {
        if (loadingProgress == null) return child;
        return const Center(child: CircularProgressIndicator());
      },
      errorBuilder: (_, _, _) => const Center(child: Icon(Icons.broken_image_outlined, size: 42)),
    );
  }

  Widget _buildDestinationCard(
    BuildContext context,
    AppLocalizations l10n,
    ThemeData theme,
    ExtractedMediaItem item,
  ) {
    final surface = ElevationOverlay.applySurfaceTint(
      theme.colorScheme.surface,
      theme.colorScheme.primary,
      2,
    );
    final isImageOnly = item.kind == DownloadedMediaKind.image;
    final compatPacks = _compatiblePacks;
    final selectedInCompat = _selectedPack != null && compatPacks.contains(_selectedPack);

    return Card(
      elevation: 0,
      color: surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(20),
        side: BorderSide(color: theme.colorScheme.outlineVariant.withValues(alpha: 0.6)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              l10n.stickerModeLabel,
              style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 8),
            SegmentedButton<TargetStickerMode>(
              showSelectedIcon: false,
              segments: [
                ButtonSegment(
                  value: TargetStickerMode.staticSticker,
                  label: Text(l10n.modeStatic),
                  icon: const Icon(Icons.photo, size: 18),
                ),
                ButtonSegment(
                  value: TargetStickerMode.animated,
                  enabled: !isImageOnly,
                  label: Text(l10n.modeAnimated),
                  icon: const Icon(Icons.animation, size: 18),
                ),
                ButtonSegment(
                  value: TargetStickerMode.animatedWithAudio,
                  enabled: !isImageOnly,
                  label: Text(l10n.modeWithAudio),
                  icon: const Icon(Icons.volume_up, size: 18),
                ),
              ],
              selected: {_mode},
              onSelectionChanged: _busy
                  ? null
                  : (selection) {
                      setState(() {
                        _mode = selection.first;
                        _clampClipStart();
                        _syncSelectedPack();
                      });
                    },
            ),
            if (isImageOnly) ...[
              const SizedBox(height: 6),
              Text(
                l10n.modeAnimatedRequiresVideoOrGif,
                style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
              ),
            ] else if (_mode == TargetStickerMode.animatedWithAudio && !item.likelyHasAudio) ...[
              const SizedBox(height: 6),
              Text(
                l10n.modeNoEmbeddedAudioHint,
                style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.primary),
              ),
            ],
            const SizedBox(height: 16),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  l10n.destinationPack,
                  style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                ),
                TextButton.icon(
                  onPressed: _busy ? null : _createNewPack,
                  icon: const Icon(Icons.add, size: 18),
                  label: Text(l10n.newPack),
                ),
              ],
            ),
            if (compatPacks.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: OutlinedButton.icon(
                  onPressed: _busy ? null : _createNewPack,
                  icon: const Icon(Icons.add),
                  label: Text(l10n.noCompatiblePacks),
                ),
              )
            else
              SizedBox(
                height: 74,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  itemCount: compatPacks.length,
                  separatorBuilder: (_, _) => const SizedBox(width: 8),
                  itemBuilder: (context, idx) {
                    final pack = compatPacks[idx];
                    final isSelected = selectedInCompat && _selectedPack == pack;
                    final thumbPath = pack.trayIcon ?? (pack.stickers.isNotEmpty ? pack.stickers.first.source : null);
                    final hasThumb = thumbPath != null && File(thumbPath).existsSync();

                    return InkWell(
                      borderRadius: BorderRadius.circular(14),
                      onTap: _busy ? null : () => setState(() => _selectedPack = pack),
                      child: Container(
                        width: 190,
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(14),
                          color: isSelected ? theme.colorScheme.primaryContainer : theme.colorScheme.surface,
                          border: Border.all(
                            color: isSelected ? theme.colorScheme.primary : theme.colorScheme.outlineVariant,
                            width: isSelected ? 2 : 1,
                          ),
                        ),
                        child: Row(
                          children: [
                            Container(
                              width: 44,
                              height: 44,
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(10),
                                color: theme.colorScheme.surfaceContainerHighest,
                              ),
                              clipBehavior: Clip.antiAlias,
                              child: hasThumb
                                  ? StickerThumbnail(file: File(thumbPath), targetSize: 44)
                                  : Icon(
                                      pack.animated ? Icons.animation : Icons.photo,
                                      color: theme.colorScheme.onSurfaceVariant,
                                    ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    pack.title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                                  ),
                                  Text(
                                    l10n.packSlotsCount(pack.stickers.length),
                                    style: theme.textTheme.labelSmall?.copyWith(
                                      color: theme.colorScheme.onSurfaceVariant,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildRecentLinksSection(BuildContext context, AppLocalizations l10n, ThemeData theme) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          l10n.recentLinks,
          style: theme.textTheme.titleSmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
        ),
        const SizedBox(height: 8),
        for (final entry in _recentLinks)
          ListTile(
            dense: true,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            leading: Icon(_platformIcon(entry.platform)),
            title: Text(
              entry.title?.isNotEmpty == true ? entry.title! : entry.url,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            subtitle: Text(entry.url, maxLines: 1, overflow: TextOverflow.ellipsis),
            onTap: _fetching || _busy
                ? null
                : () {
                    _urlController.text = entry.url;
                    _fetchMedia();
                  },
          ),
      ],
    );
  }

  Widget _buildBottomActionBar(BuildContext context, AppLocalizations l10n, ThemeData theme) {
    final canSendToPack =
        !_busy && !_isOverHardStickerLimit && _selectedPack != null && _compatiblePacks.contains(_selectedPack);

    return Material(
      elevation: 4,
      color: theme.colorScheme.surface,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (_busy) ...[
              LinearProgressIndicator(value: _progress),
              if (_statusMessage != null) ...[
                const SizedBox(height: 6),
                Text(
                  _statusMessage!,
                  textAlign: TextAlign.center,
                  style: theme.textTheme.labelMedium,
                ),
              ],
              const SizedBox(height: 8),
            ],
            Row(
              children: [
                OutlinedButton(
                  onPressed: _busy ? null : _saveToDevice,
                  child: Tooltip(
                    message: l10n.saveToDevice,
                    child: const Icon(Icons.download),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: canSendToPack ? _editAndAdd : null,
                    icon: const Icon(Icons.tune, size: 18),
                    label: Text(l10n.editFirst, maxLines: 1, overflow: TextOverflow.ellipsis),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: FilledButton.icon(
                    onPressed: canSendToPack ? _addDirect : null,
                    icon: const Icon(Icons.bolt, size: 18),
                    label: Text(l10n.addDirect, maxLines: 1, overflow: TextOverflow.ellipsis),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  IconData _platformIcon(SocialPlatform? platform) {
    switch (platform) {
      case SocialPlatform.twitter:
        return Icons.alternate_email;
      case SocialPlatform.pinterest:
        return Icons.push_pin_outlined;
      case SocialPlatform.tiktok:
        return Icons.music_note;
      case SocialPlatform.instagram:
        return Icons.camera_alt_outlined;
      case null:
        return Icons.link;
    }
  }

  String _platformLabel(SocialPlatform platform) {
    switch (platform) {
      case SocialPlatform.twitter:
        return 'X / Twitter';
      case SocialPlatform.pinterest:
        return 'Pinterest';
      case SocialPlatform.tiktok:
        return 'TikTok';
      case SocialPlatform.instagram:
        return 'Instagram';
    }
  }

  String _formatMs(int ms) {
    final totalSec = math.max(0, (ms / 1000).round());
    final m = totalSec ~/ 60;
    final s = totalSec % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  String _mediaKindBadge(ExtractedMediaItem item, int? durMs) {
    switch (item.kind) {
      case DownloadedMediaKind.image:
        return 'IMG';
      case DownloadedMediaKind.gif:
        return 'GIF';
      case DownloadedMediaKind.video:
        if (durMs != null && durMs > 0) {
          return 'MP4 · ${_formatMs(durMs)}';
        }
        return 'MP4';
    }
  }
}

class _PlatformBadge extends StatelessWidget {
  final String label;
  final IconData icon;
  final bool active;

  const _PlatformBadge({
    required this.label,
    required this.icon,
    required this.active,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AnimatedContainer(
      duration: const Duration(milliseconds: 180),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(20),
        color: active ? theme.colorScheme.primaryContainer : theme.colorScheme.surfaceContainerHighest,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            icon,
            size: 15,
            color: active ? theme.colorScheme.onPrimaryContainer : theme.colorScheme.onSurfaceVariant,
          ),
          const SizedBox(width: 5),
          Text(
            label,
            style: theme.textTheme.labelMedium?.copyWith(
              color: active ? theme.colorScheme.onPrimaryContainer : theme.colorScheme.onSurfaceVariant,
              fontWeight: active ? FontWeight.w600 : FontWeight.normal,
            ),
          ),
        ],
      ),
    );
  }
}
