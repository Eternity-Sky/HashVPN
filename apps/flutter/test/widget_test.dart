import 'package:flutter_test/flutter_test.dart';
import 'package:hashvpn/models/connection_state.dart';
import 'package:hashvpn/models/node.dart';
import 'package:hashvpn/utils/format.dart';

void main() {
  group('VpnState', () {
    test('parses snake_case json names', () {
      expect(VpnState.fromJson('connected'), VpnState.connected);
      expect(VpnState.fromJson('reconnecting'), VpnState.reconnecting);
      expect(VpnState.fromJson('bogus'), VpnState.disconnected);
      expect(VpnState.fromJson(null), VpnState.disconnected);
    });
  });

  group('NodeCatalog', () {
    test('parses catalog json', () {
      final cat = NodeCatalog.fromJson({
        'version': 1,
        'default_node': 'a',
        'nodes': [
          {
            'id': 'a',
            'name': 'Node A',
            'protocol': 'vless',
            'server': 'example.com',
            'server_port': 443,
            'uuid': 'u',
          }
        ],
      });
      expect(cat.version, 1);
      expect(cat.defaultNodeId, 'a');
      expect(cat.nodes.single.name, 'Node A');
      expect(cat.nodes.single.serverPort, 443);
    });
  });

  group('format', () {
    test('formatRate picks units', () {
      expect(formatRate(512), '512 B/s');
      expect(formatRate(2048), '2.0 KB/s');
      expect(formatRate(5 * 1024 * 1024), '5.0 MB/s');
    });

    test('formatBytes picks units', () {
      expect(formatBytes(0), '0 B');
      expect(formatBytes(1536), '1.5 KB');
      expect(formatBytes(2 * 1024 * 1024 * 1024), '2.0 GB');
    });

    test('formatDuration', () {
      expect(formatDuration(const Duration(seconds: 65)), '01:05');
      expect(formatDuration(const Duration(hours: 1, minutes: 2, seconds: 3)),
          '1:02:03');
    });
  });
}
