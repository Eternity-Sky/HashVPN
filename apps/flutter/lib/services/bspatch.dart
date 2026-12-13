import 'dart:io';
import 'dart:typed_data';

/// Applies a bsdiff40 patch: `old + patch -> out`.
///
/// Format (all integers little-endian int64):
///   8B  magic "BSDIFF40"
///   8B  ctrl block length
///   8B  diff block length
///   8B  new file size
///   ctrl block: triples of (add_len, extra_len, seek)
///   diff block: per-byte additive diff
///   extra block: verbatim bytes
class Bspatch {
  static const _magic = 'BSDIFF40';
  static const _maxOutput = 512 * 1024 * 1024;

  /// Reads [oldPath] and [patchPath], writes the reconstructed file to
  /// [outPath]. Throws [FormatException] on a corrupt patch.
  static Future<void> apply(
      String oldPath, String patchPath, String outPath) async {
    final oldBytes = await File(oldPath).readAsBytes();
    final patch = await File(patchPath).readAsBytes();
    final out = _bspatch(oldBytes, patch);
    await File(outPath).writeAsBytes(out, flush: true);
  }

  /// Synchronous core — call via `Isolate.run` for large files so the
  /// UI thread isn't blocked.
  static Uint8List _bspatch(Uint8List oldBytes, Uint8List patch) {
    if (patch.length < 32) {
      throw const FormatException('patch too small');
    }
    for (var i = 0; i < 8; i++) {
      if (patch[i] != _magic.codeUnitAt(i)) {
        throw const FormatException('bad bsdiff magic');
      }
    }
    final bd = ByteData.sublistView(patch);
    var off = 8;
    final ctrlLen = bd.getInt64(off, Endian.little);
    off += 8;
    final diffLen = bd.getInt64(off, Endian.little);
    off += 8;
    final newSize = bd.getInt64(off, Endian.little);
    off += 8;
    if (newSize < 0 || newSize > _maxOutput ||
        ctrlLen < 0 || diffLen < 0 ||
        off + ctrlLen + diffLen > patch.length) {
      throw const FormatException('corrupt bsdiff header');
    }
    final ctrlStart = off;
    final diffStart = ctrlStart + ctrlLen;
    final extraStart = diffStart + diffLen;
    final ctrlCount = ctrlLen ~/ 24;
    if (ctrlLen % 24 != 0) {
      throw const FormatException('bad ctrl block size');
    }

    final out = Uint8List(newSize);
    var newpos = 0;
    var oldpos = 0;
    var dbuf = diffStart;
    var ebuf = extraStart;

    for (var i = 0; i < ctrlCount; i++) {
      final base = ctrlStart + i * 24;
      final add = bd.getInt64(base, Endian.little);
      final extra = bd.getInt64(base + 8, Endian.little);
      final seek = bd.getInt64(base + 16, Endian.little);
      if (add < 0 || extra < 0 ||
          newpos + add + extra > newSize ||
          dbuf + add > diffStart + diffLen ||
          ebuf + extra > patch.length ||
          oldpos < 0 || oldpos + add > oldBytes.length) {
        throw const FormatException('corrupt bsdiff control entry');
      }
      // Diff region: new = old + patch byte (mod 256).
      for (var j = 0; j < add; j++) {
        out[newpos + j] = (oldBytes[oldpos + j] + patch[dbuf]) & 0xff;
        dbuf++;
      }
      newpos += add;
      // Extra region: verbatim copy.
      out.setRange(newpos, newpos + extra, patch, ebuf);
      newpos += extra;
      ebuf += extra;
      oldpos += add + seek;
    }
    if (newpos != newSize) {
      throw const FormatException('truncated bsdiff output');
    }
    return out;
  }
}
