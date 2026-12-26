import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/settings_state.dart';
import '../engine_settings/field_sheets.dart';
import '../theme/app_icons.dart';
import 'settings_widgets.dart';

String _hexText(int argb) =>
    '#${(argb & 0x00FFFFFF).toRadixString(16).padLeft(6, '0').toUpperCase()}';

class ChatTextColorTile extends ConsumerWidget {
  const ChatTextColorTile({super.key, required this.tint});

  final int tint;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final argb = ref.watch(settingsProvider.select((s) => s.chatTextColor));
    final color = argb == null ? null : Color(argb);
    return SettingsTile(
      icon: AppIcons.color,
      tint: tint,
      title: '字体颜色',
      value: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (color != null) ...[
            Container(
              width: 14,
              height: 14,
              decoration: BoxDecoration(
                color: color,
                shape: BoxShape.circle,
                border: Border.all(
                  color: Theme.of(context).colorScheme.outlineVariant,
                  width: 0.8,
                ),
              ),
            ),
            const SizedBox(width: 6),
          ],
          Text(
            argb == null ? '默认' : _hexText(argb),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ],
      ),
      onTap: () async {
        final settings = ref.read(settingsProvider.notifier);
        final res = await showFieldSheet<_ColorChoice>(
          context,
          (_) => _ChatTextColorSheet(initial: argb),
        );
        if (res != null) await settings.setChatTextColor(res.argb);
      },
    );
  }
}

class _ColorChoice {
  const _ColorChoice(this.argb);
  final int? argb;
}

class _ChatTextColorSheet extends StatefulWidget {
  const _ChatTextColorSheet({required this.initial});
  final int? initial;

  @override
  State<_ChatTextColorSheet> createState() => _ChatTextColorSheetState();
}

class _ChatTextColorSheetState extends State<_ChatTextColorSheet> {
  static const _lightPresets = <int>[
    0xFF1E232E, // 墨蓝（默认浅色）
    0xFF000000, // 纯黑
    0xFF3E2723, // 暖棕
    0xFF1B5E20, // 深森绿
    0xFF1A237E, // 靛蓝
    0xFF4A148C, // 深紫
  ];

  static const _darkPresets = <int>[
    0xFFE6E9F0, // 雾白（默认深色）
    0xFFFFFFFF, // 纯白
    0xFFF5E6C8, // 暖米白
    0xFFCFD8DC, // 淡青灰
    0xFFC8E6C9, // 淡竹绿
    0xFFF8BBD0, // 淡樱粉
  ];

  late int _argb;
  late final TextEditingController _hexController;
  bool _syncingHex = false;

  @override
  void initState() {
    super.initState();
    _argb = widget.initial ?? 0xFF1E232E;
    _hexController = TextEditingController(text: _hexText(_argb));
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (widget.initial == null) {
      final fallback = Theme.of(context).colorScheme.onSurface.toARGB32();
      if (_argb != fallback && _hexController.text == _hexText(0xFF1E232E)) {
        _argb = fallback;
        _hexController.text = _hexText(_argb);
      }
    }
  }

  @override
  void dispose() {
    _hexController.dispose();
    super.dispose();
  }

  void _setArgb(int value) {
    final normalized = 0xFF000000 | (value & 0x00FFFFFF);
    setState(() {
      _argb = normalized;
      if (!_syncingHex) {
        final hex = _hexText(normalized);
        _hexController.value = TextEditingValue(
          text: hex,
          selection: TextSelection.collapsed(offset: hex.length),
        );
      }
    });
  }

  void _onHexChanged(String raw) {
    final cleaned = raw.trim().replaceFirst(RegExp(r'^#'), '');
    if (!RegExp(r'^[0-9a-fA-F]{6}$').hasMatch(cleaned)) return;
    final parsed = int.tryParse(cleaned, radix: 16);
    if (parsed == null) return;
    _syncingHex = true;
    _setArgb(0xFF000000 | parsed);
    _syncingHex = false;
  }

  Widget _channelSlider(String label, int value, Color activeColor, ValueChanged<int> onChanged) {
    return Row(
      children: [
        SizedBox(width: 18, child: Text(label, style: const TextStyle(fontWeight: FontWeight.w600))),
        Expanded(
          child: Slider(
            value: value.toDouble(),
            min: 0,
            max: 255,
            activeColor: activeColor,
            onChanged: (v) => onChanged(v.round()),
          ),
        ),
        SizedBox(
          width: 34,
          child: Text(
            '$value',
            textAlign: TextAlign.end,
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ),
      ],
    );
  }

  Widget _presetRow(String title, List<int> colors) {
    final outline = Theme.of(context).colorScheme.primary;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title, style: Theme.of(context).textTheme.bodySmall),
        const SizedBox(height: 8),
        Wrap(
          spacing: 10,
          runSpacing: 10,
          children: [
            for (final c in colors)
              GestureDetector(
                onTap: () => _setArgb(c),
                child: Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    color: Color(c),
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: (_argb & 0x00FFFFFF) == (c & 0x00FFFFFF)
                          ? outline
                          : Theme.of(context).colorScheme.outlineVariant,
                      width: (_argb & 0x00FFFFFF) == (c & 0x00FFFFFF) ? 2.5 : 1,
                    ),
                  ),
                ),
              ),
          ],
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final r = (_argb >> 16) & 0xFF;
    final g = (_argb >> 8) & 0xFF;
    final b = _argb & 0xFF;
    final previewColor = Color(_argb);
    final surface = Theme.of(context).colorScheme.surfaceContainerLow;
    return FieldSheetFrame(
      title: '字体颜色',
      actions: SheetActions(
        secondary: OutlinedButton(
          onPressed: () => Navigator.pop(context, const _ColorChoice(null)),
          child: const Text('恢复默认'),
        ),
        primary: FilledButton(
          onPressed: () => Navigator.pop(context, _ColorChoice(_argb)),
          child: const Text('保存'),
        ),
      ),
      children: [
        Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: BoxDecoration(
            color: surface,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: Theme.of(context).colorScheme.outlineVariant, width: 0.6),
          ),
          child: Text(
            '预览文字：Hello DSH Go · 123456',
            style: Theme.of(context).textTheme.bodyLarge?.copyWith(color: previewColor),
          ),
        ),
        const SizedBox(height: 14),
        _presetRow('深色字预设（适合浅色背景）', _lightPresets),
        const SizedBox(height: 12),
        _presetRow('浅色字预设（适合深色背景）', _darkPresets),
        const SizedBox(height: 14),
        TextField(
          controller: _hexController,
          decoration: const InputDecoration(
            labelText: '十六进制颜色（如 #1E232E）',
            isDense: true,
          ),
          inputFormatters: [
            FilteringTextInputFormatter.allow(RegExp(r'[#0-9a-fA-F]')),
            LengthLimitingTextInputFormatter(7),
          ],
          onChanged: _onHexChanged,
        ),
        const SizedBox(height: 10),
        _channelSlider('R', r, const Color(0xFFE53935), (v) => _setArgb((v << 16) | (g << 8) | b)),
        _channelSlider('G', g, const Color(0xFF43A047), (v) => _setArgb((r << 16) | (v << 8) | b)),
        _channelSlider('B', b, const Color(0xFF1E88E5), (v) => _setArgb((r << 16) | (g << 8) | v)),
      ],
    );
  }
}
