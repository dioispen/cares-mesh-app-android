import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';

/// 開啟離線瓦片包失敗的原因。畫面依此給出對應的處理方式，
/// 而不是對所有失敗都說「請確認已放入」。
enum MbtilesLoadFailure {
  storageUnavailable,
  notFound,
  emptyFile,
  invalidFormat,
  openFailed,
}

class MbtilesLoadException implements Exception {
  const MbtilesLoadException(this.failure, {this.path, this.cause});

  final MbtilesLoadFailure failure;

  /// App 實際尋找的完整路徑；無法取得儲存空間時為 null。
  final String? path;

  /// SQLite 或檔案系統的原始錯誤，顯示給使用者以便回報。
  final Object? cause;

  String get userMessage {
    final where = path == null ? '' : '\n$path';
    return switch (failure) {
      MbtilesLoadFailure.storageUnavailable =>
        '此裝置無法取得 App 專用外部儲存空間，無法讀取離線瓦片包。',
      MbtilesLoadFailure.notFound =>
        '找不到離線瓦片包，請用 adb push 放到下列路徑'
            '（手機檔案管理員或電腦檔案總管通常無法寫入 Android/data）：$where',
      MbtilesLoadFailure.emptyFile => '離線瓦片包是空檔案，可能複製中斷，請重新推送：$where',
      MbtilesLoadFailure.invalidFormat =>
        '離線瓦片包格式不符（需要 metadata format 為 jpg 的 MBTiles），'
            '請用 tools/offline_maps/build_taiwan_mbtiles.py 重新產生：$where',
      MbtilesLoadFailure.openFailed =>
        '無法開啟離線瓦片包，檔案可能不完整或損壞，請重新推送：$where'
            '${cause == null ? '' : '\n($cause)'}',
    };
  }

  @override
  String toString() => 'MbtilesLoadException($failure, $path, $cause)';
}

/// 把開啟瓦片包時的任何錯誤轉成給使用者看的說明。
String describeMbtilesLoadError(Object error) => switch (error) {
  MbtilesLoadException() => error.userMessage,
  TimeoutException() => '開啟離線瓦片包逾時，請按重試。',
  _ => '瓦片載入失敗：$error',
};

class TaiwanMbtilesSource {
  TaiwanMbtilesSource._(this._database);

  static const fileName = 'Taiwan_Offline_Tiles.mbtiles';
  static const directoryName = 'offline_maps';
  static const maxCachedTiles = 128;

  final Database _database;
  final LinkedHashMap<String, Uint8List> _tileCache = LinkedHashMap();
  final Map<String, Future<Uint8List?>> _pendingTiles = {};

  static Future<TaiwanMbtilesSource> openFromAppFiles() async {
    final directory = await getExternalStorageDirectory();
    if (directory == null) {
      throw const MbtilesLoadException(MbtilesLoadFailure.storageUnavailable);
    }

    final mapsDirectory = Directory(
      [directory.path, directoryName].join(Platform.pathSeparator),
    );
    await mapsDirectory.create(recursive: true);

    final path = [mapsDirectory.path, fileName].join(Platform.pathSeparator);
    final file = File(path);
    if (!await file.exists()) {
      throw MbtilesLoadException(MbtilesLoadFailure.notFound, path: path);
    }
    if (await file.length() == 0) {
      throw MbtilesLoadException(MbtilesLoadFailure.emptyFile, path: path);
    }

    final Database database;
    try {
      database = await openDatabase(
        path,
        readOnly: true,
        singleInstance: false,
      );
    } catch (error) {
      throw MbtilesLoadException(
        MbtilesLoadFailure.openFailed,
        path: path,
        cause: error,
      );
    }
    try {
      final List<Map<String, Object?>> metadata;
      try {
        metadata = await database.query(
          'metadata',
          columns: const ['value'],
          where: 'name = ?',
          whereArgs: const ['format'],
          limit: 1,
        );
      } on DatabaseException catch (error) {
        // 不是 SQLite、沒有 metadata 表，或推送中斷造成的損壞，都會在第一次查詢時才出錯。
        throw MbtilesLoadException(
          MbtilesLoadFailure.openFailed,
          path: path,
          cause: error,
        );
      }
      if (metadata.isEmpty || metadata.single['value'] != 'jpg') {
        throw MbtilesLoadException(
          MbtilesLoadFailure.invalidFormat,
          path: path,
        );
      }
      return TaiwanMbtilesSource._(database);
    } catch (_) {
      await database.close();
      rethrow;
    }
  }

  Future<Uint8List?> getTile(int zoom, int column, int row) {
    final key = '$zoom:$column:$row';
    final cached = _tileCache.remove(key);
    if (cached != null) {
      _tileCache[key] = cached;
      return Future.value(cached);
    }
    return _pendingTiles.putIfAbsent(key, () async {
      try {
        final tmsRow = (1 << zoom) - 1 - row;
        final records = await _database.query(
          'tiles',
          columns: const ['tile_data'],
          where: 'zoom_level = ? AND tile_column = ? AND tile_row = ?',
          whereArgs: [zoom, column, tmsRow],
          limit: 1,
        );
        if (records.isEmpty) return null;

        final data = records.single['tile_data'];
        if (data is Uint8List) {
          _cacheTile(key, data);
          return data;
        }
        if (data is List<int>) {
          final bytes = Uint8List.fromList(data);
          _cacheTile(key, bytes);
          return bytes;
        }
        throw FormatException('瓦片資料不是二進位 JPEG：$key');
      } finally {
        _pendingTiles.remove(key);
      }
    });
  }

  void _cacheTile(String key, Uint8List data) {
    _tileCache[key] = data;
    if (_tileCache.length > maxCachedTiles) {
      _tileCache.remove(_tileCache.keys.first);
    }
  }

  Future<void> close() => _database.close();
}
