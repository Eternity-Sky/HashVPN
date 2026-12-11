import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'models/node.dart';
import 'pages/home_page.dart';
import 'providers/theme_controller.dart';
import 'providers/vpn_controller.dart';
import 'services/node_repository.dart';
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
        ),
      ),
    );
  }
}

class _Root extends StatelessWidget {
  const _Root();

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<NodeCatalog>(
      future: NodeRepository.load(),
      builder: (context, snap) {
        if (snap.hasError) {
          return Scaffold(
            body: Center(child: Text('Failed to load nodes: ${snap.error}')),
          );
        }
        if (!snap.hasData) {
          return const Scaffold(
            body: Center(child: CircularProgressIndicator()),
          );
        }
        return HomePage(catalog: snap.data!);
      },
    );
  }
}
