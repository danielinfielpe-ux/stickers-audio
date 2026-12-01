import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:stickers/generated/intl/app_localizations.dart';
import 'package:stickers/src/audio/audio_service.dart';
import 'package:stickers/src/data/sticker.dart';
import 'package:stickers/src/data/sticker_pack.dart';
import 'package:stickers/src/util.dart';

/// Material 3 modal bottom sheet that links WhatsApp once via 8-digit phone code
/// (on-device Go `whatsmeow` client) and sends sound stickers directly to the user's
/// own WhatsApp ("Tú") chat with real embedded audio.
class WhatsAppSoundPackSheet extends StatefulWidget {
  final StickerPack pack;
  final Sticker? singleSticker;

  const WhatsAppSoundPackSheet({
    super.key,
    required this.pack,
    this.singleSticker,
  });

  @override
  State<WhatsAppSoundPackSheet> createState() => _WhatsAppSoundPackSheetState();
}

class _WhatsAppSoundPackSheetState extends State<WhatsAppSoundPackSheet> {
  final TextEditingController _phoneCtrl = TextEditingController();
  Timer? _pollTimer;

  bool _loadingStatus = true;
  bool _requestingCode = false;
  bool _sending = false;
  bool _sendCompleted = false;
  bool _includeSilent = true;
  int _sentCount = 0;
  int _totalToSend = 0;

  WaNativeStatus _status = const WaNativeStatus();
  String? _pairingCode;
  String? _error;
  bool _copied = false;

  bool get _isSingleMode => widget.singleSticker != null;

  List<Sticker> get _soundStickers {
    if (_isSingleMode) return [widget.singleSticker!];
    return widget.pack.stickers
        .where((s) => s.hasAudio && File(s.audioSource!).existsSync())
        .toList();
  }

  List<Sticker> get _allTargetStickers {
    if (_isSingleMode) return [widget.singleSticker!];
    if (_includeSilent) return List<Sticker>.from(widget.pack.stickers);
    return _soundStickers;
  }

  bool get _hasMix => !_isSingleMode && _soundStickers.length < widget.pack.stickers.length;

  @override
  void initState() {
    super.initState();
    _initStatus();
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _phoneCtrl.dispose();
    super.dispose();
  }

  Future<void> _initStatus() async {
    try {
      final st = await AudioService.waNativeStatus();
      if (!mounted) return;
      setState(() {
        _status = st;
        _pairingCode = st.pairingCode?.isNotEmpty == true ? st.pairingCode : null;
        _loadingStatus = false;
      });
      if (st.loggedIn) {
        unawaited(_startSending());
      } else if (_pairingCode != null) {
        _startPolling();
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadingStatus = false;
        _error = e.toString();
      });
    }
  }

  void _startPolling() {
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(const Duration(milliseconds: 1200), (_) async {
      if (!mounted) return;
      try {
        final st = await AudioService.waNativeStatus();
        if (!mounted) return;
        setState(() {
          _status = st;
          if (st.lastError != null && st.lastError!.isNotEmpty && !st.loggedIn) {
            _error = st.lastError;
          }
        });
        if (st.loggedIn) {
          _pollTimer?.cancel();
          _pollTimer = null;
          setState(() {
            _pairingCode = null;
            _error = null;
          });
          unawaited(_startSending());
        }
      } catch (_) {}
    });
  }

  Future<void> _requestCode() async {
    final phone = _phoneCtrl.text.trim();
    if (phone.isEmpty || _requestingCode) return;
    setState(() {
      _requestingCode = true;
      _error = null;
      _copied = false;
    });
    try {
      final code = await AudioService.waNativePairPhone(phone);
      if (!mounted) return;
      if (code.isEmpty) {
        // Already logged in
        final st = await AudioService.waNativeStatus();
        if (!mounted) return;
        setState(() {
          _status = st;
          _requestingCode = false;
        });
        if (st.loggedIn) {
          unawaited(_startSending());
        }
        return;
      }
      setState(() {
        _pairingCode = code;
        _requestingCode = false;
      });
      _startPolling();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _requestingCode = false;
        _error = e.toString().replaceFirst('Exception: ', '');
      });
    }
  }

  Future<void> _startSending() async {
    final targets = _allTargetStickers;
    if (_sending || targets.isEmpty) return;
    setState(() {
      _sending = true;
      _sendCompleted = false;
      _error = null;
      _sentCount = 0;
      _totalToSend = targets.length;
    });

    try {
      for (int i = 0; i < targets.length; i++) {
        if (!mounted) return;
        final sticker = targets[i];
        final hasAudio = sticker.hasAudio && File(sticker.audioSource!).existsSync();
        if (hasAudio) {
          await AudioService.waNativeSendSoundSticker(
            stickerPath: sticker.source,
            audioPath: sticker.audioSource!,
            audioDurationMs: sticker.audioDurationMs ?? 3000,
            waveform: sticker.audioWaveform,
            packName: widget.pack.title,
            publisher: widget.pack.author,
            emojis: sticker.emojis.isNotEmpty ? sticker.emojis : const ['🔊'],
          );
        } else {
          await AudioService.waNativeSendPlainSticker(
            stickerPath: sticker.source,
            packName: widget.pack.title,
            publisher: widget.pack.author,
            emojis: sticker.emojis.isNotEmpty ? sticker.emojis : const ['😀'],
          );
        }
        if (!mounted) return;
        setState(() {
          _sentCount = i + 1;
        });
      }
      if (!mounted) return;
      setState(() {
        _sending = false;
        _sendCompleted = true;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _sending = false;
        _error = e.toString().replaceFirst('Exception: ', '');
      });
    }
  }

  Future<void> _logout() async {
    _pollTimer?.cancel();
    await AudioService.waNativeLogout();
    if (!mounted) return;
    setState(() {
      _status = const WaNativeStatus();
      _pairingCode = null;
      _sendCompleted = false;
      _sending = false;
      _error = null;
    });
  }

  Future<void> _addStandardSilentPack() async {
    final nav = Navigator.of(context);
    final rootContext = nav.context;
    nav.pop();
    if (rootContext.mounted) {
      await sendToWhatsappWithErrorHandling(widget.pack, rootContext);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;

    return Padding(
      padding: EdgeInsets.fromLTRB(20, 4, 20, 20 + bottomInset),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(Icons.graphic_eq, color: scheme.primary),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    _isSingleMode ? l10n.sendSoundToWhatsapp : l10n.waSoundPackTitle,
                    style: theme.textTheme.titleLarge,
                  ),
                ),
                if (_status.loggedIn && !_sending)
                  IconButton(
                    tooltip: l10n.waSoundUnlink,
                    icon: const Icon(Icons.logout, size: 20),
                    onPressed: _logout,
                  ),
              ],
            ),
            const SizedBox(height: 8),

            if (_loadingStatus) ...[
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 28),
                child: Center(child: CircularProgressIndicator()),
              ),
            ] else if (_status.loggedIn) ...[
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(
                  color: scheme.secondaryContainer.withAlpha(140),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Row(
                  children: [
                    const Icon(Icons.verified_user, size: 18, color: Color(0xFF25D366)),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _status.phone?.isNotEmpty == true
                            ? l10n.waSoundLinkedAs('+${_status.phone}')
                            : l10n.waSoundLinked,
                        style: theme.textTheme.labelLarge,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),

              if (_hasMix && !_sending && !_sendCompleted)
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(l10n.waSoundIncludeSilent),
                  value: _includeSilent,
                  onChanged: (v) => setState(() => _includeSilent = v),
                ),

              if (_sending) ...[
                Text(
                  l10n.waSoundSendingProgress(_sentCount + 1 > _totalToSend ? _totalToSend : _sentCount + 1, _totalToSend),
                  style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 8),
                LinearProgressIndicator(
                  value: _totalToSend > 0 ? _sentCount / _totalToSend : null,
                ),
                const SizedBox(height: 12),
              ] else if (_sendCompleted) ...[
                Container(
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: const Color(0x2625D366),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: const Color(0xFF25D366)),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        l10n.waSoundSentSuccess(_sentCount),
                        style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.bold),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        l10n.waSoundSentHint,
                        style: theme.textTheme.bodySmall,
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 14),
                FilledButton.icon(
                  style: FilledButton.styleFrom(
                    backgroundColor: const Color(0xFF25D366),
                    foregroundColor: const Color(0xFF0A2416),
                  ),
                  onPressed: () => AudioService.openWhatsAppApp(),
                  icon: const Icon(Icons.open_in_new),
                  label: Text(l10n.waSoundOpenWhatsapp),
                ),
                if (!_isSingleMode && widget.pack.stickers.length >= 3) ...[
                  const SizedBox(height: 8),
                  OutlinedButton(
                    onPressed: _addStandardSilentPack,
                    child: Text(l10n.waSoundAlsoAddTray),
                  ),
                ],
              ] else ...[
                FilledButton.icon(
                  style: FilledButton.styleFrom(
                    backgroundColor: const Color(0xFF25D366),
                    foregroundColor: const Color(0xFF0A2416),
                  ),
                  onPressed: _startSending,
                  icon: const Icon(Icons.send_rounded),
                  label: Text(l10n.waSoundSendNow(_allTargetStickers.length)),
                ),
              ],
            ] else ...[
              Text(
                l10n.waSoundLinkDesc,
                style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
              const SizedBox(height: 12),
              if (_pairingCode == null) ...[
                TextField(
                  controller: _phoneCtrl,
                  keyboardType: TextInputType.phone,
                  enabled: !_requestingCode,
                  decoration: InputDecoration(
                    labelText: l10n.waSoundPhoneLabel,
                    hintText: '+54 9 11 1234 5678',
                    border: const OutlineInputBorder(),
                    prefixIcon: const Icon(Icons.phone_android),
                  ),
                  onSubmitted: (_) => _requestCode(),
                ),
                const SizedBox(height: 12),
                FilledButton.icon(
                  onPressed: _requestingCode ? null : _requestCode,
                  icon: _requestingCode
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.vpn_key_outlined),
                  label: Text(_requestingCode ? l10n.waSoundGeneratingCode : l10n.waSoundGetCode),
                ),
              ] else ...[
                Container(
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: scheme.primaryContainer.withAlpha(130),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: scheme.primary.withAlpha(140)),
                  ),
                  child: Column(
                    children: [
                      Text(
                        l10n.waSoundYourCode,
                        style: theme.textTheme.labelMedium,
                      ),
                      const SizedBox(height: 6),
                      SelectableText(
                        _pairingCode!,
                        style: theme.textTheme.headlineMedium?.copyWith(
                          fontWeight: FontWeight.w800,
                          letterSpacing: 3,
                          fontFamily: 'monospace',
                        ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        l10n.waSoundCodeInstructions,
                        textAlign: TextAlign.center,
                        style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          Expanded(
                            child: OutlinedButton.icon(
                              onPressed: () {
                                final clean = _pairingCode!.replaceAll('-', '');
                                Clipboard.setData(ClipboardData(text: clean));
                                setState(() => _copied = true);
                              },
                              icon: Icon(_copied ? Icons.check : Icons.copy, size: 18),
                              label: Text(_copied ? l10n.waSoundCodeCopied : l10n.waSoundCopyCode),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: FilledButton.icon(
                              style: FilledButton.styleFrom(
                                backgroundColor: const Color(0xFF25D366),
                                foregroundColor: const Color(0xFF0A2416),
                              ),
                              onPressed: () => AudioService.openWhatsAppApp(),
                              icon: const Icon(Icons.open_in_new, size: 18),
                              label: Text(l10n.waSoundOpenWhatsapp),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
                TextButton(
                  onPressed: () {
                    _pollTimer?.cancel();
                    setState(() {
                      _pairingCode = null;
                      _error = null;
                    });
                  },
                  child: Text(l10n.waSoundRetryPhone),
                ),
              ],
              if (!_isSingleMode && widget.pack.stickers.length >= 3) ...[
                const SizedBox(height: 4),
                TextButton(
                  onPressed: _addStandardSilentPack,
                  child: Text(
                    l10n.waSoundAddSilentFallback,
                    textAlign: TextAlign.center,
                  ),
                ),
              ],
            ],

            if (_error != null) ...[
              const SizedBox(height: 10),
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: scheme.errorContainer,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Text(
                  _error!,
                  style: theme.textTheme.bodySmall?.copyWith(color: scheme.onErrorContainer),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
