import 'dart:async';
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'pages/activation_page.dart';
import 'pages/home_page.dart';
import 'pages/settings_page.dart';
import 'providers/license_controller.dart';
import 'providers/node_catalog_controller.dart';
import 'providers/theme_controller.dart';
import 'providers/vpn_controller.dart';
import 'services/app_log.dart';
import 'services/install_service.dart';
import 'services/tray_service.dart';
import 'theme/app_theme.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Capture framework + async errors into the exportable log buffer —
  // a black-screen crash otherwise leaves zero evidence.
  FlutterError.onError = (details) {
    AppLog.e('flutter', details.exceptionAsString(), details.stack);
    FlutterError.presentError(details);
  };
  PlatformDispatcher.instance.onError = (error, stack) {
    AppLog.e('platform', error, stack);
    return true;
  };
  await AppLog.restore();
  AppLog.i('app', 'HashVPN starting');
  // Remove *.old leftovers from an in-place update (previous process
  // has exited, so the files are no longer locked).
  unawaited(InstallService.cleanupUpdateLeftovers());
  await ThemeController.instance.load();
  await TrayService.init();
  runApp(const HashVpnApp());
}

class HashVpnApp extends StatelessWidget {
  const HashVpnApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MultiProvider(
      providers: [
        ChangeNotifierProvider(create: (_) => LicenseController()..init()),
        ChangeNotifierProvider(create: (_) => VpnController()),
        ChangeNotifierProvider(
            create: (_) => NodeCatalogController()..load()),
        ChangeNotifierProvider.value(value: ThemeController.instance),
      ],
      child: AnimatedBuilder(
        animation: ThemeController.instance,
        builder: (context, _) => MaterialApp(
          title: 'HashVPN',
          debugShowCheckedModeBanner: false,
          theme: AppTheme.light(),
          darkTheme: AppTheme.dark(),
          themeMode: ThemeController.instance.mode,
          home: const _Root(),
          routes: {
            '/settings': (_) => const SettingsPage(),
          },
        ),
      ),
    );
  }
}

class _Root extends StatefulWidget {
  const _Root();

  @override
  State<_Root> createState() => _RootState();
}

class _RootState extends State<_Root> with WidgetsBindingObserver {
  LicenseController? _lic;
  bool _wasActive = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _lic = context.read<LicenseController>();
      _lic!.addListener(_onLicenseChanged);
      _wasActive = _lic!.isActive;
      // Tray "退出" must tear down the tunnel (restore system proxy).
      TrayService.beforeExit =
          () => context.read<VpnController>().disconnect();
    });
  }

  void _onLicenseChanged() {
    final lic = _lic;
    if (lic == null) return;
    final active = lic.isActive;
    // Locking while connected must tear down the tunnel immediately.
    if (_wasActive && !active && mounted) {
      context.read<VpnController>().disconnect();
    }
    _wasActive = active;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _lic?.refresh();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _lic?.removeListener(_onLicenseChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final lic = context.watch<LicenseController>();
    if (lic.phase == LicensePhase.loading) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    if (!lic.isActive) {
      return const ActivationPage();
    }
    final nodes = context.watch<NodeCatalogController>();
    if (nodes.loading) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    if (nodes.error != null) {
      return Scaffold(
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Text('节点加载失败：\n${nodes.error}'),
          ),
        ),
      );
    }
    return const HomePage();
  }
}
