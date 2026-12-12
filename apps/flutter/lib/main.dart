import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'pages/home_page.dart';
import 'pages/settings_page.dart';
import 'providers/node_catalog_controller.dart';
import 'providers/theme_controller.dart';
import 'providers/vpn_controller.dart';
import 'theme/app_theme.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await ThemeController.instance.load();
  runApp(const HashVpnApp());
}

class HashVpnApp extends StatelessWidget {
  const HashVpnApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MultiProvider(
      providers: [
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

class _Root extends StatelessWidget {
  const _Root();

  @override
  Widget build(BuildContext context) {
    final nodes = context.watch<NodeCatalogController>();
    if (nodes.loading) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    if (nodes.error != null) {
      return Scaffold(
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Text('Failed to load nodes:\n${nodes.error}'),
          ),
        ),
      );
    }
    return const HomePage();
  }
}
