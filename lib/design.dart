import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'api.dart';

const ink = Color(0xff10283f);
const muted = Color(0xff526b80);
const canvas = Color(0xfff3f8fc);
const border = Color(0xffd8e6f1);
const emerald = Color(0xff0879bd);
const forest = Color(0xff0b3f68);
const mint = Color(0xffdff2ff);
const amber = Color(0xff794707);
const cream = Color(0xfffff0d5);
const red = Color(0xff9a2834);
const rose = Color(0xfffce8e9);

class ThousandsSeparatorInputFormatter extends TextInputFormatter {
  const ThousandsSeparatorInputFormatter({this.maxDigits});
  final int? maxDigits;

  @override
  TextEditingValue formatEditUpdate(
    TextEditingValue oldValue,
    TextEditingValue newValue,
  ) {
    var digits = newValue.text.replaceAll(RegExp(r'\D'), '');
    if (maxDigits != null && digits.length > maxDigits!) {
      digits = digits.substring(0, maxDigits!);
    }
    final text = groupThousands(digits);
    final cursor = newValue.selection.extentOffset;
    final end = cursor < 0 ? newValue.text.length : cursor;
    final digitsBeforeCursor = newValue.text
        .substring(0, end.clamp(0, newValue.text.length).toInt())
        .replaceAll(RegExp(r'\D'), '')
        .length
        .clamp(0, digits.length);
    var position = 0;
    var seen = 0;
    while (position < text.length && seen < digitsBeforeCursor) {
      if (text.codeUnitAt(position) != 46) seen++;
      position++;
    }
    return TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: position),
      composing: TextRange.empty,
    );
  }
}

ThemeData wisataTheme() {
  final colors = ColorScheme.fromSeed(seedColor: emerald).copyWith(
    primary: emerald,
    secondaryContainer: mint,
    onSecondaryContainer: forest,
    onSurface: ink,
    onSurfaceVariant: muted,
    surface: Colors.white,
    error: red,
  );
  final shape = RoundedRectangleBorder(borderRadius: BorderRadius.circular(12));
  return ThemeData(
    useMaterial3: true,
    fontFamily: 'Roboto',
    colorScheme: colors,
    scaffoldBackgroundColor: canvas,
    textTheme: const TextTheme(
      bodyLarge: TextStyle(fontSize: 15, height: 1.42, color: ink),
      bodyMedium: TextStyle(fontSize: 14, height: 1.4, color: ink),
      bodySmall: TextStyle(fontSize: 12, height: 1.4, color: muted),
      titleLarge: TextStyle(
        fontSize: 23,
        height: 1.2,
        fontWeight: FontWeight.w800,
        color: ink,
      ),
      titleMedium: TextStyle(
        fontSize: 17,
        height: 1.25,
        fontWeight: FontWeight.w700,
        color: ink,
      ),
      titleSmall: TextStyle(
        fontSize: 14,
        height: 1.3,
        fontWeight: FontWeight.w700,
        color: ink,
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        minimumSize: const Size(0, 48),
        shape: shape,
        textStyle: const TextStyle(fontWeight: FontWeight.w700),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        minimumSize: const Size(0, 48),
        shape: shape,
        side: const BorderSide(color: border),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: Colors.white,
      alignLabelWithHint: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 15, vertical: 15),
      labelStyle: const TextStyle(fontSize: 14, color: muted),
      hintStyle: const TextStyle(fontSize: 14, color: muted),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: const BorderSide(color: border),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: const BorderSide(color: border),
      ),
    ),
    navigationBarTheme: const NavigationBarThemeData(
      height: 68,
      backgroundColor: Colors.white,
      indicatorColor: mint,
      labelTextStyle: WidgetStatePropertyAll(
        TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
      ),
    ),
  );
}

class PageBody extends StatelessWidget {
  const PageBody({
    super.key,
    required this.title,
    required this.subtitle,
    required this.children,
    this.footer,
    this.footerEdgeToEdge = false,
    this.onBack,
    this.showHeader = true,
    this.pinnedTop,
  });
  final String title;
  final String subtitle;
  final List<Widget> children;
  final Widget? footer;
  final bool footerEdgeToEdge;
  final VoidCallback? onBack;
  final bool showHeader;
  final Widget? pinnedTop;

  @override
  Widget build(BuildContext context) => SafeArea(
    bottom: footer != null && !footerEdgeToEdge,
    child: Center(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width < 680 ? MediaQuery.sizeOf(context).width : 680),
        child: Column(
          children: [
            if (pinnedTop != null) pinnedTop!,
            Expanded(
              child: ListView(
                padding: EdgeInsets.fromLTRB(MediaQuery.sizeOf(context).width < 430 ? 14 : 18, 16, MediaQuery.sizeOf(context).width < 430 ? 14 : 18, 24),
                children: [
                  if (onBack != null && showHeader)
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TextButton.icon(
                        onPressed: onBack,
                        icon: const Icon(Icons.arrow_back, size: 18),
                        label: const Text('Kembali'),
                        style: TextButton.styleFrom(
                          minimumSize: const Size(0, 44),
                        ),
                      ),
                    ),
                  if (showHeader)
                    Semantics(
                      header: true,
                      child: Text(
                        title,
                        style: const TextStyle(
                          fontSize: 24,
                          fontWeight: FontWeight.w800,
                          height: 1.15,
                        ),
                      ),
                    ),
                  if (showHeader) const SizedBox(height: 5),
                  if (showHeader)
                    Text(
                      subtitle,
                      style: const TextStyle(fontSize: 14, color: muted),
                    ),
                  if (showHeader) const SizedBox(height: 20),
                  for (final child in children)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: child,
                    ),
                ],
              ),
            ),
            if (footer != null)
              Padding(
                padding: footerEdgeToEdge
                    ? EdgeInsets.zero
                    : const EdgeInsets.fromLTRB(16, 8, 16, 12),
                child: SizedBox(width: double.infinity, child: footer),
              ),
          ],
        ),
      ),
    ),
  );
}

class Panel extends StatelessWidget {
  const Panel({
    super.key,
    required this.child,
    this.color = Colors.white,
    this.outline = false,
  });
  final Widget child;
  final Color color;
  final bool outline;
  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      color: color,
      borderRadius: BorderRadius.circular(18),
      border: outline ? Border.all(color: border) : null,
    ),
    child: Padding(padding: const EdgeInsets.all(16), child: child),
  );
}

class Notice extends StatelessWidget {
  const Notice(this.title, this.message, {super.key, this.kind = 'info'});
  final String title;
  final String message;
  final String kind;
  @override
  Widget build(BuildContext context) {
    final (background, foreground, icon) = switch (kind) {
      'error' => (rose, red, Icons.error_outline),
      'warning' => (cream, amber, Icons.info_outline),
      'plain' => (Colors.white, ink, Icons.info_outline),
      _ => (mint, forest, Icons.info_outline),
    };
    return Semantics(
      liveRegion: kind == 'error' || kind == 'warning',
      child: Panel(
        color: background,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(icon, color: foreground, size: 19),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: TextStyle(
                      color: foreground,
                      fontWeight: FontWeight.w800,
                      fontSize: 16,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    message,
                    style: TextStyle(color: foreground, height: 1.4),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class Amount extends StatelessWidget {
  const Amount(this.label, this.value, this.detail, {super.key});
  final String label;
  final String value;
  final String detail;
  @override
  Widget build(BuildContext context) => Panel(
    color: forest,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: const TextStyle(color: mint, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 5),
        Text(
          value,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 28,
            height: 1.14,
            fontWeight: FontWeight.w800,
          ),
        ),
        if (detail.isNotEmpty) ...[
          const SizedBox(height: 6),
          Text(detail, style: const TextStyle(color: mint)),
        ],
      ],
    ),
  );
}

Widget title(String text) => Padding(
  padding: const EdgeInsets.only(bottom: 8),
  child: Text(
    text,
    style: const TextStyle(
      fontSize: 17,
      height: 1.25,
      fontWeight: FontWeight.w800,
      color: ink,
    ),
  ),
);

Widget metric(String name, String value, {Color foreground = emerald}) =>
    Padding(
      padding: const EdgeInsets.symmetric(vertical: 7),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(child: Text(name)),
          const SizedBox(width: 12),
          Flexible(
            child: Text(
              value,
              textAlign: TextAlign.right,
              style: TextStyle(color: foreground, fontWeight: FontWeight.w700),
            ),
          ),
        ],
      ),
    );

class ActionButton extends StatelessWidget {
  const ActionButton(
    this.label,
    this.onPressed, {
    super.key,
    this.secondary = false,
  });
  final String label;
  final VoidCallback? onPressed;
  final bool secondary;
  @override
  Widget build(BuildContext context) => SizedBox(
    width: double.infinity,
    child: secondary
        ? FilledButton.tonal(
            onPressed: onPressed,
            child: Text(label, textAlign: TextAlign.center),
          )
        : FilledButton(
            onPressed: onPressed,
            child: Text(label, textAlign: TextAlign.center),
          ),
  );
}
