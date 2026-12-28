import 'cache_entry.dart';

/// A place to keep cached responses.
///
/// Use `MemoryCacheStore` to keep responses until the application exits, or
/// `HiveCacheStore` to keep them across restarts. Implement this interface to use
/// another kind of storage. Keys are short strings of hexadecimal digits, and entries can be converted to
/// JSON with [CacheEntry.toJson].
///
/// Errors thrown by an implementation do not affect requests: they are treated
/// as a missing entry.
abstract interface class CacheStore {
  /// Returns the entry stored under [key], or `null` if there is none.
  Future<CacheEntry?> read(String key);

  /// Stores [entry] under [key], replacing any previous entry.
  Future<void> write(String key, CacheEntry entry);

  /// Removes the entry stored under [key], if there is one.
  Future<void> delete(String key);

  /// Removes every entry for which [test] returns `true`.
  ///
  /// Returns the number of entries that were removed.
  Future<int> deleteWhere(bool Function(CacheEntry entry) test);

  /// Removes every entry.
  Future<void> clear();
}
