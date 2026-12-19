import 'dart:io';

import 'package:test/test.dart';

File? _findWorkflow() {
  for (var dir = Directory.current.absolute; ; dir = dir.parent) {
    final file = File('${dir.path}/.github/workflows/dependency-audit.yml');
    if (file.existsSync()) return file;
    if (dir.parent.path == dir.path) return null;
  }
}

void main() {
  test('dependency audit workflow omits SBOM artifact upload', () {
    final file = _findWorkflow();
    if (file == null) return;
    final text = file.readAsStringSync().replaceAll('\r\n', '\n');
    final sbom = text.split('\n  sbom:\n')[1];
    for (final forbidden in [
      'actions/upload-artifact@',
      'workflow artifact',
      'gh release create',
    ]) {
      expect(text, isNot(contains(forbidden)));
    }
    for (final required in [
      "if: github.event_name == 'push' && startsWith(github.ref, 'refs/tags/v')",
      'permissions:\n      contents: write',
      r'gh release upload "$GITHUB_REF_NAME" "sbom/$GITHUB_REF_NAME.spdx.json" --clobber',
    ]) {
      expect(sbom, contains(required));
    }
  });
}
