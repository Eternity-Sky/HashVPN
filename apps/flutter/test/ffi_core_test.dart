import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:hashvpn/core/hashvpn_core.dart';
import 'package:hashvpn/services/ffi_vpn_service.dart';
import 'package:hashvpn/services/mock_vpn_service.dart';
import 'package:hashvpn/services/vpn_service_factory.dart';

void main() {
  final hasLib = HashVpnCore.probeAvailable();

  group('ffi availability', () {
    test('probe reports library state', () {
      // Either the dll is resolvable or it is not — but probe must not throw.
      expect(hasLib, isA<bool>());
    });

    test('missing library raises library_missing', () async {
      HashVpnCore.debugLibraryPathOverride =
          'definitely_missing_hashvpn_ffi.dll';
      try {
        await expectLater(
          HashVpnCore.nodesJson(),
          throwsA(isA<CoreException>()
              .having((e) => e.code, 'code', 'library_missing')),
        );
      } finally {
        HashVpnCore.debugLibraryPathOverride = null;
      }
    });
  });

  group('hashvpn-core via FFI', () {
    test('abi version matches', () async {
      expect(await HashVpnCore.abiVersion(), HashVpnCore.expectedAbiVersion);
    }, skip: !hasLib);

    test('core version is semver-ish', () async {
      final v = await HashVpnCore.coreVersion();
      expect(v, matches(RegExp(r'^\d+\.\d+\.\d+')));
    }, skip: !hasLib);

    test('nodes json parses and is non-empty', () async {
      final raw = await HashVpnCore.nodesJson();
      final cat = jsonDecode(raw) as Map<String, dynamic>;
      expect(cat['version'], greaterThanOrEqualTo(1));
      final nodes = cat['nodes'] as List;
      expect(nodes, isNotEmpty);
      final first = nodes.first as Map<String, dynamic>;
      expect(first['id'], isA<String>());
      expect(first['server'], isA<String>());
      expect(first['uuid'], isA<String>());
    }, skip: !hasLib);

    test('parse vless uri returns node json', () async {
      final raw = await HashVpnCore.parseVless(
          'vless://b831381d-6324-4d53-ad4f-8cda48b30811@example.com:443?security=tls&sni=example.com&type=tcp#T');
      final node = jsonDecode(raw) as Map<String, dynamic>;
      expect(node['server'], 'example.com');
      expect(node['server_port'], 443);
    }, skip: !hasLib);

    test('parse vless invalid input raises parse error', () async {
      await expectLater(
        HashVpnCore.parseVless('not a uri'),
        throwsA(isA<CoreException>()
            .having((e) => e.code, 'code', 'parse')),
      );
    }, skip: !hasLib);

    test('generate config + sanity check on real node', () async {
      final catRaw = await HashVpnCore.nodesJson();
      final cat = jsonDecode(catRaw) as Map<String, dynamic>;
      final node = (cat['nodes'] as List).first as Map<String, dynamic>;
      final configJson =
          await HashVpnCore.generateConfig(jsonEncode(node));
      expect(await HashVpnCore.configSanityCheck(configJson), isTrue);
      final cfg = jsonDecode(configJson) as Map<String, dynamic>;
      expect(cfg['inbounds'], isNotEmpty);
      expect(cfg['outbounds'], isNotEmpty);
    }, skip: !hasLib);

    test('catalog from uris dedupes and validates', () async {
      final text = 'vless://b831381d-6324-4d53-ad4f-8cda48b30811@a.com:443?security=tls&type=tcp#A\n'
          'vless://b831381d-6324-4d53-ad4f-8cda48b30811@a.com:443?security=tls&type=tcp#B\n';
      final raw = await HashVpnCore.catalogFromUris(text);
      final cat = jsonDecode(raw) as Map<String, dynamic>;
      expect((cat['nodes'] as List).length, 2);
    }, skip: !hasLib);

    test('catalog from uris rejects garbage', () async {
      await expectLater(
        HashVpnCore.catalogFromUris('total garbage'),
        throwsA(isA<CoreException>()
            .having((e) => e.code, 'code', 'catalog')),
      );
    }, skip: !hasLib);

    test('repeated calls do not crash (memory ownership)', () async {
      for (var i = 0; i < 50; i++) {
        await HashVpnCore.parseVless(
            'vless://b831381d-6324-4d53-ad4f-8cda48b30811@example.com:443?type=tcp');
      }
    }, skip: !hasLib);
  });

  group('service selection', () {
    test('debug factory returns mock only in debug builds', () {
      // flutter test runs with kDebugMode == true.
      final svc = VpnServiceFactory.create();
      expect(svc.isMock, isTrue);
      svc.dispose();
    });

    test('FfiVpnService is never mock', () {
      expect(FfiVpnService().isMock, isFalse);
      expect(MockVpnService().isMock, isTrue);
    });
  });
}
