import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

/// Developer profile page — reached from the About page easter egg
/// (tap the version number several times).
class DeveloperPage extends StatelessWidget {
  const DeveloperPage({super.key});

  static const _qq = '1970763559';
  static const _bilibiliUid = '3706935941532115';
  static const _luoguUrl = 'https://www.luogu.com.cn/user/1276392';

  Future<void> _open(BuildContext context, String url) async {
    final uri = Uri.tryParse(url);
    if (uri != null) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
  }

  Future<void> _copy(BuildContext context, String text, String label) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('$label 已复制：$text')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    Widget linkTile({
      required IconData icon,
      required String title,
      required String subtitle,
      required VoidCallback onTap,
    }) {
      return Card(
        margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
        clipBehavior: Clip.antiAlias,
        child: ListTile(
          leading: CircleAvatar(
            backgroundColor: scheme.primaryContainer,
            child: Icon(icon, size: 20, color: scheme.onPrimaryContainer),
          ),
          title: Text(title),
          subtitle: Text(subtitle,
              maxLines: 1, overflow: TextOverflow.ellipsis),
          trailing: const Icon(Icons.open_in_new_rounded, size: 18),
          onTap: onTap,
        ),
      );
    }

    return Scaffold(
      appBar: AppBar(title: const Text('开发者')),
      body: ListView(
        children: [
          const SizedBox(height: 28),
          Center(
            child: Container(
              padding: const EdgeInsets.all(4),
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: LinearGradient(
                  colors: [scheme.primary, scheme.tertiary],
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                ),
              ),
              child: CircleAvatar(
                radius: 44,
                backgroundColor: Colors.white,
                backgroundImage: const NetworkImage(
                  'https://q1.qlogo.cn/g?b=qq&nk=$_qq&s=640',
                ),
                child: const Icon(Icons.person_rounded, size: 52),
              ),
            ),
          ),
          const SizedBox(height: 16),
          Center(
            child: Text('Ha哈希sh',
                style: theme.textTheme.titleLarge
                    ?.copyWith(fontWeight: FontWeight.w700)),
          ),
          Center(
            child: Text('HashVPN 作者',
                style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant)),
          ),
          const SizedBox(height: 24),
          Card(
            margin: const EdgeInsets.symmetric(horizontal: 16),
            clipBehavior: Clip.antiAlias,
            child: Column(
              children: [
                ListTile(
                  leading: CircleAvatar(
                    backgroundColor: scheme.primaryContainer,
                    child: Icon(Icons.chat_rounded,
                        size: 20, color: scheme.onPrimaryContainer),
                  ),
                  title: const Text('QQ'),
                  subtitle: const Text(_qq),
                  trailing: IconButton(
                    icon: const Icon(Icons.copy_rounded, size: 18),
                    tooltip: '复制 QQ 号',
                    onPressed: () => _copy(context, _qq, 'QQ 号'),
                  ),
                  onTap: () => _copy(context, _qq, 'QQ 号'),
                ),
                const Divider(height: 1, indent: 56),
                ListTile(
                  leading: CircleAvatar(
                    backgroundColor: scheme.primaryContainer,
                    child: Icon(Icons.smart_display_rounded,
                        size: 20, color: scheme.onPrimaryContainer),
                  ),
                  title: const Text('Bilibili'),
                  subtitle: const Text('UID：$_bilibiliUid'),
                  trailing: IconButton(
                    icon: const Icon(Icons.copy_rounded, size: 18),
                    tooltip: '复制 UID',
                    onPressed: () =>
                        _copy(context, _bilibiliUid, 'B 站 UID'),
                  ),
                  onTap: () => _copy(context, _bilibiliUid, 'B 站 UID'),
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),
          linkTile(
            icon: Icons.code_rounded,
            title: '洛谷主页',
            subtitle: 'https://www.luogu.com.cn/user/1276392',
            onTap: () => _open(context, _luoguUrl),
          ),
          const SizedBox(height: 24),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 32),
            child: Text(
              '感谢使用 HashVPN。如果这个应用对你有帮助，欢迎在洛谷、B 站或 QQ 上留言反馈。',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant, height: 1.6),
            ),
          ),
        ],
      ),
    );
  }
}
