import 'package:flutter/material.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

class SectionTitle extends StatelessWidget {
  const SectionTitle(this.text, {super.key, this.trailing});

  final String text;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: Row(
      children: [
        Expanded(child: Text(text, style: ShadTheme.of(context).textTheme.large)),
        ?trailing,
      ],
    ),
  );
}

class ListRow extends StatelessWidget {
  const ListRow({
    super.key,
    this.leading,
    required this.title,
    this.subtitle,
    this.trailing,
    this.onTap,
    this.onLongPress,
    this.padding,
  });

  final Widget? leading;
  final String title;
  final Widget? subtitle;
  final Widget? trailing;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final EdgeInsetsGeometry? padding;

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        onTap: onTap,
        onLongPress: onLongPress,
        child: Padding(
          padding: padding ?? const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: Row(
            children: [
              if (leading != null) ...[leading!, const SizedBox(width: 12)],
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.small.copyWith(height: 20 / 14),
                    ),
                    if (subtitle != null) ...[
                      const SizedBox(height: 2),
                      DefaultTextStyle.merge(style: theme.mutedText.copyWith(fontSize: 13), child: subtitle!),
                    ],
                  ],
                ),
              ),
              if (trailing != null) ...[const SizedBox(width: 12), trailing!],
            ],
          ),
        ),
      ),
    );
  }
}

class IconTile extends StatelessWidget {
  const IconTile(this.icon, {super.key, this.size = 40, this.backgroundColor, this.foregroundColor});

  final IconData icon;
  final double size;
  final Color? backgroundColor;
  final Color? foregroundColor;

  @override
  Widget build(BuildContext context) {
    final colors = ShadTheme.of(context).colorScheme;
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(color: backgroundColor ?? colors.secondary, borderRadius: BorderRadius.circular(8)),
      child: Icon(icon, size: size / 2, color: foregroundColor ?? colors.secondaryForeground),
    );
  }
}

class KeyValueRow extends StatelessWidget {
  const KeyValueRow({super.key, required this.label, this.value, this.child, this.monospace = false, this.onTap});

  final String label;
  final String? value;
  final Widget? child;
  final bool monospace;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    final content = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 108,
            child: Text(label, style: theme.mutedText.copyWith(fontSize: 13)),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Align(
              alignment: Alignment.centerRight,
              child: child ??
                  Text(
                    value ?? '',
                    textAlign: TextAlign.end,
                    style: (monospace ? theme.monoText : theme.textTheme.small).copyWith(fontSize: 13),
                  ),
            ),
          ),
        ],
      ),
    );
    if (onTap == null) return content;
    return Material(
      type: MaterialType.transparency,
      child: InkWell(onTap: onTap, child: content),
    );
  }
}

enum BannerTone { info, warning, destructive }

class StatusBanner extends StatelessWidget {
  const StatusBanner({
    super.key,
    required this.tone,
    required this.icon,
    required this.message,
    this.actionLabel,
    this.onAction,
  });

  final BannerTone tone;
  final IconData icon;
  final String message;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    final colors = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final (Color bg, Color border, Color fg) = switch (tone) {
      BannerTone.info => (colors.secondary, colors.border, colors.secondaryForeground),
      BannerTone.warning => (
        dark ? const Color(0xFF2D230B) : const Color(0xFFFFFBEB),
        dark ? const Color(0xFF78350F) : const Color(0xFFF59E0B),
        dark ? const Color(0xFFFCD34D) : const Color(0xFF92400E),
      ),
      BannerTone.destructive => (
        colors.destructive.withValues(alpha: dark ? 0.18 : 0.08),
        colors.destructive.withValues(alpha: 0.45),
        colors.destructive,
      ),
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: bg,
        border: Border.all(color: border),
        borderRadius: theme.radius,
      ),
      child: Row(
        children: [
          Icon(icon, size: 16, color: fg),
          const SizedBox(width: 8),
          Expanded(
            child: Text(message, style: theme.textTheme.small.copyWith(fontSize: 13, color: fg)),
          ),
          if (actionLabel != null && onAction != null) ...[
            const SizedBox(width: 8),
            ShadButton.ghost(
              size: ShadButtonSize.sm,
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              foregroundColor: fg,
              hoverForegroundColor: fg,
              onPressed: onAction,
              child: Text(actionLabel!),
            ),
          ],
        ],
      ),
    );
  }
}

extension ShadThemeText on ShadThemeData {
  TextStyle get mutedText => textTheme.muted.copyWith(color: colorScheme.mutedForeground);

  TextStyle get monoText => textTheme.small.copyWith(
    fontFamily: 'monospace',
    fontFeatures: const [FontFeature.tabularFigures()],
  );
}
