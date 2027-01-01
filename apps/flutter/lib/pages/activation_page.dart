import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../providers/license_controller.dart';
import '../services/license_service.dart';
import '../services/log_export.dart';
import '../services/update_flow.dart';

/// Activation gate: enter a redemption code to unlock the app.
/// Shown whenever [LicenseController.phase] is not active.
class ActivationPage extends StatefulWidget {
  const ActivationPage({super.key});

  @override
  State<ActivationPage> createState() => _ActivationPageState();
}

class _ActivationPageState extends State<ActivationPage> {
  final _controller = TextEditingController();
  final _update = UpdateFlow();
  bool _busy = false;
  bool _exporting = false;
  String? _error;

  String _errorText(String code) {
    if (code.startsWith('http_')) {
      return '服务器错误（HTTP ${code.substring(5)}），请稍后重试';
    }
    return switch (code) {
      'invalid_code' => '兑换码无效',
      'disabled' || 'revoked' => '该兑换码已被禁用',
      'max_uses' => '该兑换码使用次数已达上限',
      'server_unreachable' => '激活服务器暂时无法连接，请检查网络后重试',
      'dns_failed' => '无法解析服务器地址，请检查网络或更换 DNS',
      'connection_timeout' || 'request_timeout' => '连接服务器超时，请稍后重试',
      'connection_refused' => '服务器拒绝了连接，请稍后重试',
      'tls_handshake_failed' => '安全连接失败，请检查网络环境后重试',
      'socket_error' => '网络连接异常，请检查网络后重试',
      'invalid_response' || 'json_decode_failed' || 'http_error' =>
        '服务器响应异常，请稍后重试',
      'network' => '网络错误，请检查连接后重试',
      _ => '激活失败（$code），可点击下方导出日志反馈',
    };
  }

  Future<void> _exportLogs() async {
    if (_exporting) return;
    setState(() => _exporting = true);
    try {
      await exportDiagnosticsLog();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('导出失败：$e')));
      }
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  Future<void> _activate() async {
    final code = _controller.text.trim();
    if (code.isEmpty || _busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await context.read<LicenseController>().activate(code);
      // phase flips to active -> _Root swaps to HomePage automatically.
    } on LicenseException catch (e) {
      if (mounted) setState(() => _error = _errorText(e.code));
    } catch (_) {
      if (mounted) setState(() => _error = _errorText('network'));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final lic = context.watch<LicenseController>();
    final theme = Theme.of(context);
    final locked = lic.phase == LicensePhase.locked;

    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 32),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(20),
                  child: Image.asset(
                    'assets/logo.png',
                    width: 72,
                    height: 72,
                    errorBuilder: (_, __, ___) => Icon(
                        Icons.lock_outline_rounded,
                        size: 64,
                        color: theme.colorScheme.primary),
                  ),
                ),
                const SizedBox(height: 16),
                Text('HashVPN',
                    style: theme.textTheme.headlineMedium
                        ?.copyWith(fontWeight: FontWeight.w700)),
                const SizedBox(height: 8),
                Text(
                  locked
                      ? (lic.lockReason ?? '授权已锁定')
                      : '输入兑换码激活',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodyMedium
                      ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                ),
                const SizedBox(height: 28),
                if (!locked) ...[
                  TextField(
                    controller: _controller,
                    textCapitalization: TextCapitalization.characters,
                    decoration: const InputDecoration(
                      hintText: 'HV-XXXX-XXXX',
                      border: OutlineInputBorder(),
                    ),
                    onSubmitted: (_) => _activate(),
                  ),
                  const SizedBox(height: 16),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton(
                      onPressed: _busy ? null : _activate,
                      child: _busy
                          ? const SizedBox(
                              width: 20,
                              height: 20,
                              child: CircularProgressIndicator(
                                  strokeWidth: 2, color: Colors.white))
                          : const Text('激活'),
                    ),
                  ),
                  if (_error != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 12),
                      child: Text(_error!,
                          style: const TextStyle(color: Color(0xFFDC2626))),
                    ),
                ] else ...[
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton.tonal(
                      onPressed: () => lic.refresh(force: true),
                      child: const Text('重试'),
                    ),
                  ),
                  if (lic.code != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 12),
                      child: TextButton(
                        onPressed: () => lic.deactivate(),
                        child: const Text('更换兑换码'),
                      ),
                    ),
                ],
                const SizedBox(height: 32),
                // Update check works pre-activation too — a broken
                // license server shouldn't block getting a fixed build.
                ValueListenableBuilder<bool>(
                  valueListenable: _update.checking,
                  builder: (_, checking, __) => TextButton.icon(
                    onPressed: checking || _update.downloading.value
                        ? null
                        : () => _update.run(context),
                    icon: checking
                        ? const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(
                                strokeWidth: 2))
                        : const Icon(Icons.system_update_alt_rounded,
                            size: 15),
                    label: const Text('检查更新',
                        style: TextStyle(fontSize: 12)),
                    style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        foregroundColor:
                            theme.colorScheme.onSurfaceVariant),
                  ),
                ),
                // Standalone diagnostics export — visible even before
                // a license exists, for reporting activation failures.
                TextButton.icon(
                  onPressed: _exporting ? null : _exportLogs,
                  icon: _exporting
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.bug_report_outlined, size: 15),
                  label: const Text('导出日志',
                      style: TextStyle(fontSize: 12)),
                  style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      foregroundColor:
                          theme.colorScheme.onSurfaceVariant),
                ),
                Text(
                  '开发者：Bilibili/小红书 Ha哈希sh\nUID：3706935941532115',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.labelSmall
                      ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
