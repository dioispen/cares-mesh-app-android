import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_ui/services/taiwan_mbtiles_source.dart';

void main() {
  const path =
      '/storage/emulated/0/Android/data/com.bitchat.droid/files/offline_maps/'
      'Taiwan_Offline_Tiles.mbtiles';

  group('describeMbtilesLoadError', () {
    test('a missing file names the exact path and how to put it there', () {
      final message = describeMbtilesLoadError(
        const MbtilesLoadException(MbtilesLoadFailure.notFound, path: path),
      );
      expect(message, contains(path));
      expect(message, contains('adb push'));
    });

    test('an empty file is told apart from a missing one', () {
      final message = describeMbtilesLoadError(
        const MbtilesLoadException(MbtilesLoadFailure.emptyFile, path: path),
      );
      expect(message, contains('空檔案'));
      expect(message, contains(path));
    });

    test('a wrong format points at the generator', () {
      final message = describeMbtilesLoadError(
        const MbtilesLoadException(
          MbtilesLoadFailure.invalidFormat,
          path: path,
        ),
      );
      expect(message, contains('build_taiwan_mbtiles.py'));
    });

    test('an open failure keeps the SQLite error text', () {
      final message = describeMbtilesLoadError(
        const MbtilesLoadException(
          MbtilesLoadFailure.openFailed,
          path: path,
          cause: 'database disk image is malformed',
        ),
      );
      expect(message, contains(path));
      expect(message, contains('database disk image is malformed'));
    });

    test(
      'a timeout and unexpected errors are not reported as a missing file',
      () {
        final timeout = describeMbtilesLoadError(TimeoutException('open'));
        expect(timeout, contains('逾時'));
        expect(timeout, isNot(contains('找不到')));

        final other = describeMbtilesLoadError(StateError('boom'));
        expect(other, contains('boom'));
        expect(other, isNot(contains('找不到')));
      },
    );
  });
}
