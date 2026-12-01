import 'package:flutter/material.dart';
import 'package:stickers/generated/intl/app_localizations.dart';
import 'package:stickers/src/audio/sticker_options_model.dart';

/// Collapsible Resolution × FPS Options Map tab inspired by `WA-audio-stickers`.
///
/// By default the tab starts collapsed and shows the auto-recommended (`★`) combination
/// calculated for the clip. Expanding the tab reveals the interactive Resolution × FPS
/// table so the user can manually pick any fitting cell, adjust stereo audio, sync offset,
/// or animation/audio fit mode.
class StickerOptionsMapTab extends StatefulWidget {
  final StickerOptionsAnalysis? analysis;
  final StickerOptionCell? selected;
  final bool loading;
  final String? error;
  final bool hasAudio;
  final int audioDurationMs;
  final bool stereoAudio;
  final int syncMs;
  final StickerFitMode fitMode;
  final ValueChanged<StickerOptionCell> onSelectCell;
  final ValueChanged<bool> onStereoChanged;
  final ValueChanged<int> onSyncMsChanged;
  final ValueChanged<StickerFitMode> onFitModeChanged;
  final VoidCallback onRecalculate;

  const StickerOptionsMapTab({
    super.key,
    required this.analysis,
    required this.selected,
    required this.loading,
    this.error,
    required this.hasAudio,
    required this.audioDurationMs,
    required this.stereoAudio,
    required this.syncMs,
    required this.fitMode,
    required this.onSelectCell,
    required this.onStereoChanged,
    required this.onSyncMsChanged,
    required this.onFitModeChanged,
    required this.onRecalculate,
  });

  @override
  State<StickerOptionsMapTab> createState() => _StickerOptionsMapTabState();
}

class _StickerOptionsMapTabState extends State<StickerOptionsMapTab> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;

    final okBg = isDark ? const Color(0x3825D366) : const Color(0x2E25D366);
    final warnBg = isDark ? const Color(0x38F0B400) : const Color(0x33F0B400);
    const okBorder = Color(0xFF25D366);
    const warnBorder = Color(0xFFD29A00);

    final sel = widget.selected;
    final auto = widget.analysis?.auto;
    final isAutoSel = sel != null && auto != null && sel.side == auto.side && sel.fps == auto.fps;

    final String summaryText;
    if (widget.loading) {
      summaryText = l10n.calculatingOptions;
    } else if (widget.error != null) {
      summaryText = widget.error!;
    } else if (sel != null) {
      final star = isAutoSel ? '★ ' : '';
      final lowTag = sel.status == StickerOptionStatus.baja ? ' · ${l10n.optionsLowQualityShort}' : '';
      summaryText =
          '$star${sel.side}×${sel.side} · ${sel.fps} fps (≈${StickerOptionsModel.formatBytes(sel.est)})$lowTag';
    } else {
      summaryText = l10n.optionsNoneFits;
    }

    final Color? dotColor = widget.loading || sel == null
        ? null
        : (sel.status == StickerOptionStatus.ok ? okBorder : warnBorder);

    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: scheme.outlineVariant),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            onTap: () => setState(() => _expanded = !_expanded),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              child: Row(
                children: [
                  if (widget.loading)
                    const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  else if (dotColor != null)
                    Container(
                      width: 10,
                      height: 10,
                      decoration: BoxDecoration(shape: BoxShape.circle, color: dotColor),
                    )
                  else
                    Icon(Icons.grid_on, size: 18, color: scheme.primary),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          summaryText,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelLarge,
                        ),
                        Text(
                          _expanded ? l10n.optionsTabSubtitleOpen : l10n.optionsTabSubtitleClosed,
                          style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                        ),
                      ],
                    ),
                  ),
                  Icon(
                    _expanded ? Icons.expand_less : Icons.expand_more,
                    color: scheme.onSurfaceVariant,
                  ),
                ],
              ),
            ),
          ),
          if (_expanded) ...[
            Divider(height: 1, color: scheme.outlineVariant),
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 10, 10, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (widget.analysis != null) ...[
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          l10n.optionsMapTitle,
                          style: theme.textTheme.titleSmall,
                        ),
                        TextButton.icon(
                          onPressed: widget.loading ? null : widget.onRecalculate,
                          icon: const Icon(Icons.refresh, size: 16),
                          label: Text(l10n.recalculate),
                          style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: _buildMatrix(context, okBg, warnBg, okBorder, warnBorder),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 10,
                      runSpacing: 4,
                      children: [
                        _legendItem(context, okBg, okBorder, l10n.optionsLegendOk),
                        _legendItem(context, warnBg, warnBorder, l10n.optionsLegendLow),
                        _legendItem(context, Colors.transparent, scheme.outline, l10n.optionsLegendNo),
                        Text(
                          l10n.optionsLegendRec,
                          style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                        ),
                      ],
                    ),
                    if (sel != null && sel.fps > 25) ...[
                      const SizedBox(height: 6),
                      Text(
                        l10n.optionsFpsWarn,
                        style: theme.textTheme.bodySmall?.copyWith(color: warnBorder),
                      ),
                    ],
                  ] else if (!widget.loading) ...[
                    FilledButton.tonalIcon(
                      onPressed: widget.onRecalculate,
                      icon: const Icon(Icons.calculate, size: 18),
                      label: Text(l10n.calculateOptions),
                    ),
                  ],

                  if (widget.hasAudio) ...[
                    const SizedBox(height: 10),
                    Divider(height: 1, color: scheme.outlineVariant),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(l10n.stereoAudioLabel, style: theme.textTheme.labelMedium),
                              if (widget.stereoAudio)
                                Text(
                                  _stereoHint(l10n),
                                  style: theme.textTheme.labelSmall?.copyWith(color: warnBorder),
                                ),
                            ],
                          ),
                        ),
                        Switch(
                          value: widget.stereoAudio,
                          onChanged: widget.loading ? null : widget.onStereoChanged,
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(l10n.fitModeAudioLabel, style: theme.textTheme.labelMedium),
                    const SizedBox(height: 6),
                    SegmentedButton<StickerFitMode>(
                      showSelectedIcon: false,
                      selected: {widget.fitMode},
                      onSelectionChanged: widget.loading
                          ? null
                          : (set) => widget.onFitModeChanged(set.first),
                      segments: [
                        ButtonSegment(
                          value: StickerFitMode.independiente,
                          label: Text(l10n.fitIndependent, overflow: TextOverflow.ellipsis),
                        ),
                        ButtonSegment(
                          value: StickerFitMode.repetir,
                          label: Text(l10n.fitRepeat, overflow: TextOverflow.ellipsis),
                        ),
                        ButtonSegment(
                          value: StickerFitMode.congelar,
                          label: Text(l10n.fitFreeze, overflow: TextOverflow.ellipsis),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Text(l10n.syncOffsetLabel, style: theme.textTheme.labelMedium),
                        const SizedBox(width: 8),
                        Expanded(
                          child: SingleChildScrollView(
                            scrollDirection: Axis.horizontal,
                            child: Row(
                              children: const [0, 50, 100, 150, 200].map((ms) {
                                final isCur = widget.syncMs == ms;
                                return Padding(
                                  padding: const EdgeInsets.only(right: 6),
                                  child: ChoiceChip(
                                    label: Text('${ms}ms'),
                                    selected: isCur,
                                    visualDensity: VisualDensity.compact,
                                    onSelected: widget.loading ? null : (_) => widget.onSyncMsChanged(ms),
                                  ),
                                );
                              }).toList(),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  String _stereoHint(AppLocalizations l10n) {
    final plan = StickerOptionsModel.audioPlan(widget.audioDurationMs / 1000.0, channels: 2);
    if (!plan.fits) return l10n.stereoAudioNoFit;
    return l10n.stereoAudioWarn(StickerOptionsModel.formatBytes(plan.estimatedBytes));
  }

  Widget _buildMatrix(
    BuildContext context,
    Color okBg,
    Color warnBg,
    Color okBorder,
    Color warnBorder,
  ) {
    final analysis = widget.analysis!;
    final scheme = Theme.of(context).colorScheme;
    final theme = Theme.of(context);
    final auto = analysis.auto;
    final sel = widget.selected;

    // Only display FPS columns that exist or are <= 30 (exact WA-audio-stickers layout)
    const fpsCols = StickerOptionsModel.fpsList;
    const sides = StickerOptionsModel.sides;

    return Table(
      defaultColumnWidth: const FixedColumnWidth(48),
      columnWidths: const {0: FixedColumnWidth(46)},
      defaultVerticalAlignment: TableCellVerticalAlignment.middle,
      children: [
        TableRow(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Text(
                'px\\fps',
                textAlign: TextAlign.right,
                style: theme.textTheme.labelSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            for (final fps in fpsCols)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Text(
                  '$fps',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
          ],
        ),
        for (final side in sides)
          TableRow(
            children: [
              Padding(
                padding: const EdgeInsets.only(right: 6, top: 2, bottom: 2),
                child: Text(
                  '$side',
                  textAlign: TextAlign.right,
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              for (final fps in fpsCols) _buildCell(context, analysis.cellAt(side, fps), auto, sel, okBg, warnBg),
            ],
          ),
      ],
    );
  }

  Widget _buildCell(
    BuildContext context,
    StickerOptionCell? cell,
    StickerOptionCell? auto,
    StickerOptionCell? sel,
    Color okBg,
    Color warnBg,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final status = cell?.status ?? StickerOptionStatus.fuera;
    final canSelect = cell != null && cell.selectable;
    final isAuto = cell != null && auto != null && cell.side == auto.side && cell.fps == auto.fps;
    final isSelected = cell != null && sel != null && cell.side == sel.side && cell.fps == sel.fps;

    final String label;
    if (status == StickerOptionStatus.fuera) {
      label = '·';
    } else if (status == StickerOptionStatus.no) {
      label = '✕';
    } else {
      final kb = (cell!.est / 1000.0).round();
      label = '${isAuto ? '★' : ''}$kb';
    }

    final Color bg;
    if (status == StickerOptionStatus.ok) {
      bg = okBg;
    } else if (status == StickerOptionStatus.baja) {
      bg = warnBg;
    } else {
      bg = Colors.transparent;
    }

    final Color fg = canSelect ? scheme.onSurface : scheme.onSurfaceVariant.withAlpha(140);

    return Padding(
      padding: const EdgeInsets.all(1.5),
      child: Material(
        color: bg,
        borderRadius: BorderRadius.circular(6),
        child: InkWell(
          borderRadius: BorderRadius.circular(6),
          onTap: canSelect ? () => widget.onSelectCell(cell) : null,
          child: Container(
            height: 28,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(6),
              border: Border.all(
                color: isSelected ? scheme.onSurface : Colors.transparent,
                width: isSelected ? 1.8 : 1,
              ),
            ),
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.clip,
              style: TextStyle(
                fontSize: 10.5,
                color: fg,
                fontWeight: isSelected || isAuto ? FontWeight.w700 : FontWeight.w500,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _legendItem(BuildContext context, Color fill, Color border, String text) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 11,
          height: 11,
          decoration: BoxDecoration(
            color: fill,
            borderRadius: BorderRadius.circular(3),
            border: Border.all(color: border),
          ),
        ),
        const SizedBox(width: 4),
        Text(
          text,
          style: Theme.of(context).textTheme.labelSmall?.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
        ),
      ],
    );
  }
}
