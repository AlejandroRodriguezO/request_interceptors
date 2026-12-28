import 'cache_entry.dart';
import 'cache_store.dart';

/// A [CacheStore] that keeps entries in memory until the application exits.
///
/// When either limit is exceeded, the entries that have not been used for the
/// longest time are removed first.
final class MemoryCacheStore implements CacheStore {
  /// Creates an empty store.
  ///
  /// The [maxEntries] is the largest number of entries to keep.
  ///
  /// The [maxBytes] is the largest total size of the bodies to keep. A body
  /// that is larger than this on its own is not stored.
  MemoryCacheStore({this.maxEntries = 256, this.maxBytes = 16 * 1024 * 1024})
      : assert(maxEntries > 0, 'maxEntries must be positive'),
        assert(maxBytes > 0, 'maxBytes must be positive');

  /// The largest number of entries to keep.
  final int maxEntries;

  /// The largest total size of the bodies to keep, in bytes.
  final int maxBytes;

  /// The entries, from the least to the most recently used.
  final Map<String, CacheEntry> _entries = {};
  int _bytes = 0;

  /// The number of entries in the store.
  int get length => _entries.length;

  @override
  Future<CacheEntry?> read(String key) async {
    final entry = _entries.remove(key);
    if (entry != null) _entries[key] = entry;
    return entry;
  }

  @override
  Future<void> write(String key, CacheEntry entry) async {
    _remove(key);
    if (entry.bodyBytes.length > maxBytes) return;
    _entries[key] = entry;
    _bytes += entry.bodyBytes.length;
    while (_entries.length > maxEntries || _bytes > maxBytes) {
      _remove(_entries.keys.first);
    }
  }

  @override
  Future<void> delete(String key) async => _remove(key);

  @override
  Future<int> deleteWhere(bool Function(CacheEntry entry) test) async {
    final keys = [
      for (final MapEntry(:key, :value) in _entries.entries)
        if (test(value)) key,
    ];
    keys.forEach(_remove);
    return keys.length;
  }

  @override
  Future<void> clear() async {
    _entries.clear();
    _bytes = 0;
  }

  void _remove(String key) =>
      _bytes -= _entries.remove(key)?.bodyBytes.length ?? 0;
}
