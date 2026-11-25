import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:stickers/generated/intl/app_localizations.dart';
import 'package:stickers/src/audio/whatsapp_bridge_service.dart';
import 'package:stickers/src/data/sticker.dart';
import 'package:stickers/src/globals.dart';

/// Dialog to configure/pair the local Baileys Sound Bridge and send real WhatsApp
/// sound stickers (protobuf field 26, up to 60s) directly into WhatsApp.
class SendSoundStickerDialog extends StatefulWidget {
  /// Stickers with audio to send. When empty, the dialog acts as a bridge configuration/pairing tool.
  final List<Sticker> stickers;

  const SendSoundStickerDialog({super.key, this.stickers = const []});

  @override
  State<SendSoundStickerDialog> createState() => _SendSoundStickerDialogState();
}

class _SendSoundStickerDialogState extends State<SendSoundStickerDialog> {
  late final TextEditingController _urlController;
  late final TextEditingController _tokenController;
  late final TextEditingController _targetController;
  final TextEditingController _pairPhoneController = TextEditingController();

  BridgeStatus? _status;
  bool _checking = false;
  bool _sending = false;
  bool _pairing = false;
  int _sentCount = 0;
  String? _error;
  String? _successMsg;
  String? _pairingCode;
  bool _showAdvanced = false;

  List<Sticker> get _audioStickers => widget.stickers.where((s) => s.hasAudio).toList();

  @override
  void initState() {
    super.initState();
    _urlController = TextEditingController(text: settings.bridgeUrl.value);
    _tokenController = TextEditingController(text: settings.bridgeToken.value);
    _targetController = TextEditingController(text: settings.bridgeTargetPhone.value);
    _showAdvanced = settings.bridgeToken.value.isNotEmpty;
    if (_urlController.text.trim().isNotEmpty) {
      _checkStatus();
    }
  }

  @override
  void dispose() {
    _urlController.dispose();
    _tokenController.dispose();
    _targetController.dispose();
    _pairPhoneController.dispose();
    super.dispose();
  }

  void _persistSettings() {
    settings.bridgeUrl.value = _urlController.text.trim();
    settings.bridgeToken.value = _tokenController.text.trim();
    settings.bridgeTargetPhone.value = _targetController.text.trim();
  }

  Future<void> _checkStatus() async {
    _persistSettings();
    final url = _urlController.text.trim();
    if (url.isEmpty) return;
    setState(() {
      _checking = true;
      _error = null;
    });
    try {
      final st = await WhatsAppBridgeService.getStatus(url, token: _tokenController.text);
      if (!mounted) return;
      setState(() {
        _status = st;
        _pairingCode = st.pairingCode ?? _pairingCode;
        if (st.lastError != null && !st.connected) {
          _error = st.lastError;
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _status = null;
        _error = e.toString().replaceFirst('Exception: ', '');
      });
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  Future<void> _requestPairingCode() async {
    _persistSettings();
    final url = _urlController.text.trim();
    final phone = _pairPhoneController.text.trim();
    if (url.isEmpty || phone.isEmpty) return;
    setState(() {
      _pairing = true;
      _error = null;
    });
    try {
      final code = await WhatsAppBridgeService.requestPairingCode(
        url,
        phone,
        token: _tokenController.text,
      );
      if (!mounted) return;
      if (code.isEmpty) {
        await _checkStatus();
      } else {
        setState(() => _pairingCode = code);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = e.toString().replaceFirst('Exception: ', ''));
    } finally {
      if (mounted) setState(() => _pairing = false);
    }
  }

  Future<void> _sendAll() async {
    _persistSettings();
    final list = _audioStickers;
    if (list.isEmpty) return;
    setState(() {
      _sending = true;
      _sentCount = 0;
      _error = null;
      _successMsg = null;
    });
    try {
      BridgeSendResult? lastRes;
      for (int i = 0; i < list.length; i++) {
        lastRes = await WhatsAppBridgeService.sendSoundSticker(
          rawBaseUrl: _urlController.text,
          sticker: list[i],
          token: _tokenController.text,
          targetPhone: _targetController.text,
        );
        if (!mounted) return;
        setState(() => _sentCount = i + 1);
      }
      if (!mounted) return;
      final l10n = AppLocalizations.of(context)!;
      setState(() {
        _successMsg = list.length == 1 && lastRes != null
            ? l10n.soundStickerSentOne(lastRes.seconds)
            : l10n.soundStickerSentMany(list.length);
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = e.toString().replaceFirst('Exception: ', ''));
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final count = _audioStickers.length;
    final isConnected = _status?.connected == true;

    return AlertDialog(
      title: Row(
        children: [
          Icon(Icons.volume_up, color: scheme.primary),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              count > 0 ? l10n.sendWithSoundToWhatsApp : l10n.soundBridgeSettings,
              style: theme.textTheme.titleLarge,
            ),
          ),
        ],
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              l10n.soundBridgeHelp,
              style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
            const SizedBox(height: 12),

            // Bridge URL input + check status button
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _urlController,
                    enabled: !_sending,
                    decoration: InputDecoration(
                      isDense: true,
                      border: const OutlineInputBorder(),
                      labelText: l10n.bridgeUrlLabel,
                      hintText: 'http://192.168.1.50:3847',
                    ),
                    keyboardType: TextInputType.url,
                    onChanged: (_) => setState(() {}),
                    onSubmitted: (_) => _checkStatus(),
                  ),
                ),
                const SizedBox(width: 8),
                IconButton.filledTonal(
                  tooltip: l10n.checkConnection,
                  onPressed: (_checking || _sending) ? null : _checkStatus,
                  icon: _checking
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.refresh),
                ),
              ],
            ),

            // Status pill
            if (_status != null) ...[
              const SizedBox(height: 10),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(
                  color: isConnected
                      ? scheme.primaryContainer.withAlpha(180)
                      : scheme.tertiaryContainer.withAlpha(180),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Row(
                  children: [
                    Icon(
                      isConnected ? Icons.check_circle : Icons.link_off,
                      size: 18,
                      color: isConnected ? scheme.primary : scheme.tertiary,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        isConnected
                            ? l10n.bridgeConnectedAs('+${_status!.phone ?? ""}')
                            : l10n.bridgeWaitingLink,
                        style: theme.textTheme.bodySmall?.copyWith(fontWeight: FontWeight.w600),
                      ),
                    ),
                  ],
                ),
              ),
            ],

            // Inline pairing code section when bridge is reachable but WhatsApp not linked yet
            if (_status != null && !isConnected) ...[
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _pairPhoneController,
                      enabled: !_pairing,
                      decoration: InputDecoration(
                        isDense: true,
                        border: const OutlineInputBorder(),
                        labelText: l10n.pairPhoneLabel,
                        hintText: '5491112345678',
                      ),
                      keyboardType: TextInputType.phone,
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton.tonal(
                    onPressed: _pairing ? null : _requestPairingCode,
                    child: _pairing
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : Text(l10n.pairCodeButton),
                  ),
                ],
              ),
              if (_pairingCode != null && _pairingCode!.isNotEmpty) ...[
                const SizedBox(height: 8),
                InkWell(
                  onTap: () {
                    Clipboard.setData(ClipboardData(text: _pairingCode!));
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(content: Text(l10n.copiedCode(_pairingCode!))),
                    );
                  },
                  borderRadius: BorderRadius.circular(12),
                  child: Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Column(
                      children: [
                        Text(
                          _pairingCode!,
                          style: theme.textTheme.headlineSmall?.copyWith(
                            letterSpacing: 3,
                            fontWeight: FontWeight.bold,
                            color: scheme.primary,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          l10n.pairCodeInstructions,
                          textAlign: TextAlign.center,
                          style: theme.textTheme.labelSmall,
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ],

            if (count > 0) ...[
              const SizedBox(height: 12),
              TextField(
                controller: _targetController,
                enabled: !_sending,
                decoration: InputDecoration(
                  isDense: true,
                  border: const OutlineInputBorder(),
                  labelText: l10n.targetPhoneOptional,
                  hintText: l10n.targetPhoneHint,
                ),
                keyboardType: TextInputType.phone,
              ),
            ],

            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: () => setState(() => _showAdvanced = !_showAdvanced),
                icon: Icon(_showAdvanced ? Icons.expand_less : Icons.expand_more, size: 18),
                label: Text(l10n.bridgeTokenOptional),
              ),
            ),
            if (_showAdvanced)
              TextField(
                controller: _tokenController,
                enabled: !_sending,
                obscureText: true,
                decoration: InputDecoration(
                  isDense: true,
                  border: const OutlineInputBorder(),
                  labelText: l10n.bridgeTokenOptional,
                ),
              ),

            if (_sending) ...[
              const SizedBox(height: 12),
              LinearProgressIndicator(value: count > 1 ? _sentCount / count : null),
              const SizedBox(height: 6),
              Text(
                l10n.sendingSoundStickers(_sentCount, count),
                textAlign: TextAlign.center,
                style: theme.textTheme.labelMedium,
              ),
            ],

            if (_error != null) ...[
              const SizedBox(height: 10),
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: scheme.errorContainer,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Text(_error!, style: TextStyle(color: scheme.onErrorContainer)),
              ),
            ],

            if (_successMsg != null) ...[
              const SizedBox(height: 10),
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: scheme.primaryContainer,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Text(_successMsg!, style: TextStyle(color: scheme.onPrimaryContainer)),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _sending
              ? null
              : () {
                  _persistSettings();
                  Navigator.of(context).pop();
                },
          child: Text(_successMsg != null ? l10n.done : l10n.cancel),
        ),
        if (count > 0)
          FilledButton.icon(
            onPressed: (_sending || _urlController.text.trim().isEmpty) ? null : _sendAll,
            icon: const Icon(Icons.send),
            label: Text(count == 1 ? l10n.sendNow : '${l10n.sendNow} ($count)'),
          ),
      ],
    );
  }
}
