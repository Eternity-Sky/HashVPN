import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hashvpn/services/bspatch.dart';

/// Builds a minimal bsdiff40 patch in-memory for tests.
/// [ctrl] entries are (add, extra, seek); [diffBytes] backs the diff
/// region; [extraBytes] the verbatim region.
Uint8List _makePatch(
    List<(int, int, int)> ctrl, List<int> diffBytes, List<int> extraBytes,
    int newSize) {
  final ctrlLen = ctrl.length * 24;
  final diffLen = diffBytes.length;
  final extraLen = extraBytes.length;
  final total = 32 + ctrlLen + diffLen + extraLen;
  final out = Uint8List(total);
  final bd = ByteData.sublistView(out);
  const magic = 'BSDIFF40';
  for (var i = 0; i < 8; i++) {
    out[i] = magic.codeUnitAt(i);
  }
  var off = 8;
  void put64(int v) {
    bd.setInt64(off, v, Endian.little);
    off += 8;
  }

  put64(ctrlLen);
  put64(diffLen);
  put64(newSize);
  for (final (add, extra, seek) in ctrl) {
    bd.setInt64(off, add, Endian.little);
    bd.setInt64(off + 8, extra, Endian.little);
    bd.setInt64(off + 16, seek, Endian.little);
    off += 24;
  }
  out.setRange(off, off + diffLen, diffBytes);
  off += diffLen;
  out.setRange(off, off + extraLen, extraBytes);
  return out;
}

void main() {
  late Directory dir;

  setUp(() => dir = Directory.systemTemp.createTempSync('bspatch_test'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('rebuilds file from extra-only patch', () async {
    // new = "hello world" entirely in the extra block.
    final newBytes = 'hello world'.codeUnits;
    File('${dir.path}/old.bin').writeAsBytesSync('XXXX'.codeUnits);
    final patch = _makePatch([(0, newBytes.length, 0)], [], newBytes,
        newBytes.length);
    final patchFile = File('${dir.path}/t.patch')
      ..writeAsBytesSync(patch);
    final out = '${dir.path}/out.bin';
    await Bspatch.apply('${dir.path}/old.bin', patchFile.path, out);
    expect(File(out).readAsBytesSync(), newBytes);
  });

  test('applies additive diff region', () async {
    // old = "AAAA", new = "AABB" -> diff bytes 0,0,1,1.
    final oldFile = File('${dir.path}/old.bin')
      ..writeAsBytesSync('AAAA'.codeUnits);
    final newBytes = 'AABB'.codeUnits;
    final patch = _makePatch([(4, 0, 0)], [0, 0, 1, 1], [], 4);
    final patchFile = File('${dir.path}/t2.patch')
      ..writeAsBytesSync(patch);
    final out = '${dir.path}/out2.bin';
    await Bspatch.apply(oldFile.path, patchFile.path, out);
    expect(File(out).readAsBytesSync(), newBytes);
  });

  test('rejects corrupt patch', () async {
    File('${dir.path}/x').writeAsBytesSync([1, 2, 3]);
    final patchFile = File('${dir.path}/bad.patch')
      ..writeAsBytesSync([0, 1, 2, 3]);
    await expectLater(
      Bspatch.apply('${dir.path}/x', patchFile.path, '${dir.path}/y'),
      throwsA(isA<FormatException>()),
    );
  });
}
