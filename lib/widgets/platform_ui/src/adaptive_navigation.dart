import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import 'platform_ui_capabilities.dart';

/// A page with a [LuciAppBar]-style [appBar] on the platform's own scaffold:
/// a Material [Scaffold] on Android and a [CupertinoPageScaffold] on iOS.
///
/// [appBar] itself already renders platform-appropriate chrome (a Material
/// app bar or a [CupertinoNavigationBar]); this only supplies the surrounding
/// page scaffold the bar expects, without screens importing either toolkit.
class AdaptiveLuciScaffold extends StatelessWidget {
  const AdaptiveLuciScaffold({
    super.key,
    required this.appBar,
    required this.body,
    this.backgroundColor,
  });

  final PreferredSizeWidget appBar;
  final Widget body;
  final Color? backgroundColor;

  @override
  Widget build(BuildContext context) {
    if (!PlatformUiCapabilities.isIOS) {
      return Scaffold(
        backgroundColor: backgroundColor,
        appBar: appBar,
        body: body,
      );
    }
    return CupertinoPageScaffold(
      backgroundColor: backgroundColor,
      navigationBar: _ObstructingPreferredSize(
        preferredSize: appBar.preferredSize,
        child: appBar,
      ),
      child: body,
    );
  }
}

class _ObstructingPreferredSize extends StatelessWidget
    implements ObstructingPreferredSizeWidget {
  const _ObstructingPreferredSize({
    required this.child,
    required this.preferredSize,
  });

  final Widget child;

  @override
  final Size preferredSize;

  @override
  bool shouldFullyObstruct(BuildContext context) => true;

  @override
  Widget build(BuildContext context) => child;
}

/// Pushes [builder] as a platform-appropriate page: a Cupertino page on iOS
/// (with its edge swipe back), a Material page on Android.
Future<T?> pushAdaptivePage<T>(BuildContext context, WidgetBuilder builder) {
  final route = PlatformUiCapabilities.isIOS
      ? CupertinoPageRoute<T>(builder: builder)
      : MaterialPageRoute<T>(builder: builder);
  return Navigator.of(context).push<T>(route);
}

/// A tappable surface: an [InkWell] on Android (ripple, focus, keyboard) and
/// an opaque [GestureDetector] on iOS (no ripple, matching iOS rows).
///
/// Use inside an [AdaptiveCard], which supplies the surface for ink.
class AdaptivePressable extends StatelessWidget {
  const AdaptivePressable({
    super.key,
    required this.onTap,
    required this.child,
    this.borderRadius,
  });

  final VoidCallback? onTap;
  final Widget child;
  final BorderRadius? borderRadius;

  @override
  Widget build(BuildContext context) {
    if (PlatformUiCapabilities.isIOS) {
      return GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: child,
      );
    }
    return InkWell(onTap: onTap, borderRadius: borderRadius, child: child);
  }
}

/// Selectable text for a value the user may want to copy by long press.
///
/// On Android it is [SelectableText]; on iOS it is [Text] inside a
/// [SelectionArea], since a bare selectable field has no context menu there.
class AdaptiveSelectableText extends StatelessWidget {
  const AdaptiveSelectableText(
    this.data, {
    super.key,
    this.style,
    this.maxLines,
    this.overflow,
  });

  final String data;
  final TextStyle? style;
  final int? maxLines;
  final TextOverflow? overflow;

  @override
  Widget build(BuildContext context) {
    if (!PlatformUiCapabilities.isIOS) {
      return SelectableText(data, style: style, maxLines: maxLines);
    }
    return SelectionArea(
      child: Text(data, style: style, maxLines: maxLines, overflow: overflow),
    );
  }
}
