import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

import '../app/app_controller.dart';
import '../core/app_logger.dart';
import '../core/update.dart';
import '../platform/share_intake.dart';
import 'bind_page.dart';
import 'home_page.dart';
import 'update_dialog.dart';

class DeepLinks with WidgetsBindingObserver {
  final ValueNotifier<String?> bindUri = ValueNotifier(null);

  void attach() {
    WidgetsBinding.instance.addObserver(this);
    final initial = Uri.tryParse(WidgetsBinding.instance.platformDispatcher.defaultRouteName);
    if (initial != null) _accept(initial);
  }

  bool _accept(Uri uri) {
    if (uri.scheme == 'cliprelay' && uri.host == 'bind') {
      AppLogger.instance.info('deeplink', 'received bind link');
      bindUri.value = uri.toString();
      return true;
    }
    return false;
  }

  @override
  Future<bool> didPushRouteInformation(RouteInformation routeInformation) async => _accept(routeInformation.uri);
}

const _toastTheme = ShadToastTheme(alignment: Alignment.topCenter);

ShadThemeData _theme(Brightness brightness, double width) {
  final dialog = ShadDialogTheme(
    constraints: BoxConstraints(maxWidth: max(0.0, min(512.0, width - 32.0))),
    removeBorderRadiusWhenTiny: false,
    titleTextAlign: TextAlign.start,
    descriptionTextAlign: TextAlign.start,
    useSafeArea: true,
  );
  return ShadThemeData(
    brightness: brightness,
    colorScheme: brightness == Brightness.light ? const ShadBlueColorScheme.light() : const ShadBlueColorScheme.dark(),
    primaryToastTheme: _toastTheme,
    destructiveToastTheme: _toastTheme,
    primaryDialogTheme: dialog,
    alertDialogTheme: dialog,
    sheetTheme: const ShadSheetTheme(
      radius: BorderRadius.vertical(top: Radius.circular(12)),
      removeBorderRadiusWhenTiny: false,
      titleTextAlign: TextAlign.start,
      descriptionTextAlign: TextAlign.start,
      useSafeArea: false,
      padding: EdgeInsets.fromLTRB(20, 20, 20, 12),
    ),
    progressTheme: const ShadProgressTheme(minHeight: 8),
  );
}

class ClipRelayApp extends StatefulWidget {
  const ClipRelayApp({super.key, required this.controller, required this.share, required this.links, this.update});

  final AppController controller;
  final ShareIntake share;
  final DeepLinks links;
  final UpdateService? update;

  @override
  State<ClipRelayApp> createState() => _ClipRelayAppState();
}

class _ClipRelayAppState extends State<ClipRelayApp> {
  late ThemeMode _themeMode;

  @override
  void initState() {
    super.initState();
    _themeMode = widget.controller.themeMode;
    widget.controller.addListener(_syncTheme);
  }

  @override
  void didUpdateWidget(covariant ClipRelayApp oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_syncTheme);
      _themeMode = widget.controller.themeMode;
      widget.controller.addListener(_syncTheme);
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_syncTheme);
    super.dispose();
  }

  void _syncTheme() {
    if (_themeMode != widget.controller.themeMode && mounted) {
      setState(() => _themeMode = widget.controller.themeMode);
    }
  }

  Widget _buildRoot() => _AutoUpdateCheck(
    update: widget.update,
    child: ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        if (!widget.controller.ready) return const Scaffold(body: Center(child: CircularProgressIndicator()));
        return widget.controller.bound
            ? HomePage(controller: widget.controller, share: widget.share, links: widget.links, update: widget.update)
            : BindPage(controller: widget.controller, share: widget.share, links: widget.links);
      },
    ),
  );

  @override
  Widget build(BuildContext context) {
    final width = MediaQuery.sizeOf(context).width;
    return ShadApp.custom(
      themeMode: _themeMode,
      theme: _theme(Brightness.light, width),
      darkTheme: _theme(Brightness.dark, width),
      appBuilder: (context) => MaterialApp(
        title: '超级剪切板',
        debugShowCheckedModeBanner: false,
        theme: Theme.of(context),
        locale: const Locale('zh', 'CN'),
        supportedLocales: const [Locale('zh', 'CN')],
        localizationsDelegates: const [
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        builder: (context, child) => ShadAppBuilder(child: child),
        onGenerateInitialRoutes: (_) => [MaterialPageRoute<void>(builder: (_) => _buildRoot())],
        onGenerateRoute: (_) => MaterialPageRoute<void>(builder: (_) => _buildRoot()),
      ),
    );
  }
}

class _AutoUpdateCheck extends StatefulWidget {
  const _AutoUpdateCheck({required this.update, required this.child});

  final UpdateService? update;
  final Widget child;

  @override
  State<_AutoUpdateCheck> createState() => _AutoUpdateCheckState();
}

class _AutoUpdateCheckState extends State<_AutoUpdateCheck> {
  @override
  void initState() {
    super.initState();
    final update = widget.update;
    if (update != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) checkForUpdate(context, update);
      });
    }
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

void showMessage(BuildContext context, Object message, {bool destructive = false}) {
  final toaster = ShadToaster.maybeOf(context);
  if (toaster == null) return;
  toaster.show(
    destructive ? ShadToast.destructive(description: Text('$message')) : ShadToast(description: Text('$message')),
  );
}

Future<void> copyText(BuildContext context, String text, {String done = '已复制'}) async {
  await Clipboard.setData(ClipboardData(text: text));
  if (context.mounted) showMessage(context, done);
}

Future<bool> confirm(
  BuildContext context, {
  required String title,
  required String description,
  required String action,
  bool destructive = false,
}) async {
  final ok = await showShadDialog<bool>(
    context: context,
    builder: (context) => ShadDialog.alert(
      title: Text(title),
      description: Text(description),
      actions: [
        ShadButton.outline(onPressed: () => Navigator.pop(context, false), child: const Text('取消')),
        destructive
            ? ShadButton.destructive(onPressed: () => Navigator.pop(context, true), child: Text(action))
            : ShadButton(onPressed: () => Navigator.pop(context, true), child: Text(action)),
      ],
    ),
  );
  return ok == true;
}
