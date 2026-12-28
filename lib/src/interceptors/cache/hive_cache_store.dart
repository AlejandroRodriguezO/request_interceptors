import 'dart:async';
import 'dart:convert';

import 'package:hive/hive.dart';

import 'cache_entry.dart';
import 'cache_store.dart';

/// A [CacheStore] that keeps entries on disk with Hive, so that they survive
/// restarts of the application.
///
/// Initialize Hive once when the application starts. The store opens its own
/// box when it is first used:
///
/// ```dart
/// Future<void> main() async {
///   await Hive.initFlutter(); // From package:hive_flutter.
///   final cache = CacheInterceptor(store: HiveCacheStore());
///   // ...
/// }
/// ```
///
/// Responses are written to disk as plain text. If they contain personal data,
/// pass an `encryptionCipher`, and call [clear] when the user signs out.
///
/// Hive also holds the contents of a box in memory, so [maxEntries] limits the
/// use of both disk and memory.
final class HiveCacheStore implements CacheStore {
  /// Creates a store that opens the box called [boxName] when it is first used.
  ///
  /// The box must not be used for anything else, because [clear] and the limit
  /// on the number of entries affect everything in it.
  ///
  /// The [maxEntries] is the largest number of entries to keep. When it is
  /// exceeded, the entries that were stored or confirmed by the server the
  /// longest time ago are removed first. If it is `null`, there is no limit.
  ///
  /// The [path] is the directory of the box. By default, it is the one with
  /// which Hive was initialized.
  ///
  /// If an [encryptionCipher] is given, it encrypts the entries.
  HiveCacheStore({
    this.boxName = 'fetch_kit_cache',
    this.maxEntries = 256,
    String? path,
    HiveCipher? encryptionCipher,
  })  : assert(
          maxEntries == null || maxEntries > 0,
          'maxEntries must be positive',
        ),
        _path = path,
        _encryptionCipher = encryptionCipher;

  /// The name of the box that holds the entries.
  final String boxName;

  /// The largest number of entries to keep, or `null` if there is no limit.
  final int? maxEntries;

  final String? _path;
  final HiveCipher? _encryptionCipher;

  /// The time at which each entry was stored.
  ///
  /// Spares decoding every entry each time that one has to be removed.
  final Map<Object?, DateTime> _storedAt = {};

  /// The boxes that are being opened, by name.
  static final Map<String, Future<Box<String>>> _opening = {};

  /// Returns the box, opening it if necessary.
  ///
  /// A failure is not remembered. This way, the store recovers if Hive was
  /// initialized too late, or if the application closed the box.
  Future<Box<String>> _open() async => Hive.isBoxOpen(boxName)
      ? Hive.box<String>(boxName)
      : await (_opening[boxName] ??= _openGuarded());

  Future<Box<String>> _openGuarded() {
    final result = Completer<Box<String>>();
    Future<void> open() async {
      try {
        final box = await Hive.openBox<String>(
          boxName,
          path: _path,
          encryptionCipher: _encryptionCipher,
        );
        result.complete(box);
      } catch (error, stackTrace) {
        result.completeError(error, stackTrace);
      } finally {
        _opening.remove(boxName)?.ignore();
      }
    }

    // When Hive cannot open a box, it reports the error a second time, in a way
    // that nobody can catch, and that would terminate the application.
    runZonedGuarded(open, (_, __) {});
    return result.future;
  }

  @override
  Future<CacheEntry?> read(String key) async {
    final box = await _open();
    final json = box.get(key);
    if (json == null) return null;
    final entry = _decode(json);
    if (entry == null) await _deleteAll(box, [key]);
    return entry;
  }

  @override
  Future<void> write(String key, CacheEntry entry) async {
    final box = await _open();
    _storedAt[key] = entry.storedAt;
    await box.put(key, jsonEncode(entry.toJson()));
    await _removeExcess(box);
  }

  @override
  Future<void> delete(String key) async => _deleteAll(await _open(), [key]);

  /// Removes every entry for which [test] returns `true`.
  ///
  /// Returns the number of entries that were removed. Entries that cannot be
  /// read are removed as well, but not counted.
  @override
  Future<int> deleteWhere(bool Function(CacheEntry entry) test) async {
    final box = await _open();
    final keys = <Object?>[];
    var count = 0;
    for (final key in box.keys) {
      final entry = _decode(box.get(key)!);
      if (entry != null && !test(entry)) continue;
      keys.add(key);
      if (entry != null) count++;
    }
    await _deleteAll(box, keys);
    return count;
  }

  @override
  Future<void> clear() async {
    final box = await _open();
    _storedAt.clear();
    await box.clear();
  }

  Future<void> _deleteAll(Box<String> box, List<Object?> keys) {
    keys.forEach(_storedAt.remove);
    return box.deleteAll(keys);
  }

  Future<void> _removeExcess(Box<String> box) async {
    final limit = maxEntries;
    if (limit == null || box.length <= limit) return;
    // Entries that cannot be read count as the oldest.
    final oldest = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
    DateTime storedAt(Object? key) =>
        _storedAt[key] ??= _decode(box.get(key) ?? '')?.storedAt ?? oldest;
    final keys = box.keys.toList()
      ..sort((a, b) => storedAt(a).compareTo(storedAt(b)));
    await _deleteAll(box, keys.sublist(0, keys.length - limit));
  }

  /// Returns the entry encoded in [json], or `null` if it is malformed, for
  /// example because the application was terminated while writing it.
  static CacheEntry? _decode(String json) {
    try {
      return switch (jsonDecode(json)) {
        final Map<String, Object?> map => CacheEntry.fromJson(map),
        _ => null,
      };
    } on FormatException {
      return null;
    }
  }
}
