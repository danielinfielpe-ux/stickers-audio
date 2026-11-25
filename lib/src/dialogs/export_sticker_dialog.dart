import 'package:flutter/material.dart';
import 'package:stickers/generated/intl/app_localizations.dart';
import 'package:stickers/src/data/load_store.dart';
import 'package:stickers/src/globals.dart';

class ExportStickerChoice {
  final StickerFormat format;
  final int mp4BackgroundColor;

  const ExportStickerChoice(this.format, {this.mp4BackgroundColor = 0xFF000000});
}

class ExportStickerDialog extends StatefulWidget {
  final int count;
  final bool hasAudio;

  const ExportStickerDialog({super.key, this.count = 1, this.hasAudio = false});

  @override
  State<ExportStickerDialog> createState() => _ExportStickerDialogState();
}

class _ExportStickerDialogState extends State<ExportStickerDialog> {
  late StickerFormat _selectedFormat;
  int _mp4BgColor = 0xFF000000;

  @override
  void initState() {
    super.initState();
    _selectedFormat = widget.hasAudio ? StickerFormat.mp4 : settings.exportStickerFormat.value;
  }

  String _getFormatDescription(BuildContext context, StickerFormat format) {
    final l10n = AppLocalizations.of(context)!;
    switch (format) {
      case StickerFormat.png:
        return l10n.pngDescription;
      case StickerFormat.webp:
        return l10n.webpDescription;
      case StickerFormat.jpeg:
        return l10n.jpegDescription;
      case StickerFormat.gif:
        return l10n.gifDescription;
      case StickerFormat.mp4:
        return l10n.mp4Description;
      case StickerFormat.soundBundle:
        return l10n.soundBundleDescription;
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final scheme = Theme.of(context).colorScheme;
    return AlertDialog(
      title: Text(
        widget.count > 1 ? l10n.exportSelected : l10n.exportSticker,
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            RadioGroup<StickerFormat>(
              groupValue: _selectedFormat,
              onChanged: (val) {
                if (val != null) setState(() => _selectedFormat = val);
              },
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: StickerFormat.values.map((format) {
                  return RadioListTile<StickerFormat>(
                    value: format,
                    title: Row(
                      children: [
                        Text(format.label),
                        if (format == StickerFormat.mp4 || format == StickerFormat.soundBundle) ...[
                          const SizedBox(width: 6),
                          Icon(Icons.volume_up, size: 16, color: scheme.primary),
                        ],
                      ],
                    ),
                    subtitle: Text(_getFormatDescription(context, format)),
                    contentPadding: EdgeInsets.zero,
                  );
                }).toList(),
              ),
            ),
            if (_selectedFormat == StickerFormat.mp4) ...[
              const SizedBox(height: 8),
              Row(
                children: [
                  Text(l10n.mp4Background, style: Theme.of(context).textTheme.labelMedium),
                  const SizedBox(width: 12),
                  ChoiceChip(
                    label: Text(l10n.dark),
                    selected: _mp4BgColor == 0xFF000000,
                    onSelected: (_) => setState(() => _mp4BgColor = 0xFF000000),
                    visualDensity: VisualDensity.compact,
                  ),
                  const SizedBox(width: 8),
                  ChoiceChip(
                    label: Text(l10n.light),
                    selected: _mp4BgColor == 0xFFFFFFFF,
                    onSelected: (_) => setState(() => _mp4BgColor = 0xFFFFFFFF),
                    visualDensity: VisualDensity.compact,
                  ),
                ],
              ),
            ],
            if (widget.hasAudio && (_selectedFormat == StickerFormat.mp4 || _selectedFormat == StickerFormat.soundBundle)) ...[
              const SizedBox(height: 8),
              Text(
                l10n.soundExportNote,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(l10n.cancel),
        ),
        FilledButton(
          onPressed: () {
            settings.exportStickerFormat.value = _selectedFormat;
            Navigator.of(context).pop(
              ExportStickerChoice(_selectedFormat, mp4BackgroundColor: _mp4BgColor),
            );
          },
          child: Text(l10n.export),
        ),
      ],
    );
  }
}
