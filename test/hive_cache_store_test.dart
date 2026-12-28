@TestOn('vm')
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:hive/hive.dart';
import 'package:http/http.dart' as http;
import 'package:request_interceptors/request_interceptors.dart';
import 'package:test/test.dart';

import 'support.dart';

void main() {
  late Directory directory;
  late Box<String> box;

  CacheEntry entry(int day, {String path = '/a'}) => CacheEntry(
        url: apiUrl.resolve(path),
        statusCode: 200,
        headers: const {'ETag': '"1"'},
        bodyBytes: Uint8List.fromList([0, 255]),
        storedAt: DateTime.utc(2030, 1, day),
      );

  Future<void> reopen() async {
    await box.close();
    box = await Hive.openBox<String>('cache');
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('request_interceptors');
    Hive.init(directory.path);
    box = await Hive.openBox<String>('cache');
  });

  tearDown(() async {
    await Hive.close();
    await directory.delete(recursive: true);
  });

  test('answers from disk after a restart without a connection', () async {
    final inner = FakeClient((_, __) => reply({
          'data': {'a': 1}
        }));
    InterceptedClient start() => standardClient(
          inner: inner,
          cache: CacheInterceptor(store: HiveCacheStore(boxName: 'cache')),
        );
    final online = await graphql(start(), 'query A { a }');
    await reopen();
    inner.respond = (_, __) => throw http.ClientException('offline');
    final offline = await graphql(start(), 'query A { a }');
    expect(offline.body, online.body);
    expect(offline.headers[CacheInterceptor.statusHeader], 'stale');
  });

  test('preserves, replaces, and deletes entries', () async {
    final store = HiveCacheStore(boxName: 'cache');
    await store.write('k', entry(1));
    await store.write('k', entry(2));
    expect((await store.read('k'))!.toJson(), entry(2).toJson());
    await store.delete('k');
    expect(await store.read('k'), isNull);
    await store.write('k', entry(1));
    await store.clear();
    expect(box.isEmpty, isTrue);
  });

  test('removes the oldest entries first, also after a restart', () async {
    await HiveCacheStore(boxName: 'cache').write('new', entry(3));
    await HiveCacheStore(boxName: 'cache').write('old', entry(1));
    await box.put('broken', '{"url":');
    await reopen();
    final store = HiveCacheStore(boxName: 'cache', maxEntries: 2);
    await store.write('newest', entry(4));
    expect(box.keys, unorderedEquals(['new', 'newest']));
    await store.write('new', entry(5));
    await store.write('last', entry(6));
    expect(box.keys, unorderedEquals(['new', 'last']));
  });

  test('deletes entries selectively', () async {
    final store = HiveCacheStore(boxName: 'cache');
    await store.write('a', entry(1));
    await store.write('b', entry(1, path: '/b'));
    await box.put('broken', '[]');
    expect(await store.deleteWhere((e) => e.url.path == '/b'), 1);
    expect(box.keys, ['a']);
  });

  test('opens its own box, even for concurrent calls', () async {
    final store = HiveCacheStore();
    await Future.wait([
      for (var i = 0; i < 5; i++) store.write('$i', entry(1)),
    ]);
    expect(Hive.isBoxOpen('fetch_kit_cache'), isTrue);
    await Hive.close();
    expect(await store.read('3'), isNotNull, reason: 'the box is reopened');
    box = await Hive.openBox<String>('cache');
  });

  test('a box that cannot be opened does not affect requests', () async {
    // A file where the directory should be.
    final file = File('${directory.path}/file')..createSync();
    final errors = <Object>[];
    final inner = FakeClient((_, __) => reply('ok'));
    final client = standardClient(
      inner: inner,
      cache: CacheInterceptor(
        store: HiveCacheStore(boxName: 'broken', path: file.path),
        onError: (error, _) => errors.add(error),
      ),
    );
    final responses =
        await Future.wait([client.get(apiUrl), client.get(apiUrl)]);
    expect(responses.map((r) => r.body), everyElement('ok'));
    expect(errors, isNotEmpty);

    // It works as soon as the problem is solved.
    file.deleteSync();
    await client.get(apiUrl);
    inner.respond = (_, __) => throw http.ClientException('offline');
    expect((await client.get(apiUrl)).body, 'ok');
  });

  test('encrypts entries', () async {
    final cipher = HiveAesCipher(Hive.generateSecureKey());
    final store = HiveCacheStore(boxName: 'secret', encryptionCipher: cipher);
    await store.write('k', entry(1, path: '/visible'));
    expect((await store.read('k'))!.url.path, '/visible');
    await Hive.box<String>('secret').close();
    final bytes = File('${directory.path}/secret.hive').readAsBytesSync();
    expect(String.fromCharCodes(bytes), isNot(contains('visible')));
  });

  test('treats malformed entries as missing, and removes them', () async {
    final store = HiveCacheStore(boxName: 'cache');
    for (final text in [
      '',
      '{"url":',
      '[]',
      '{}',
      '{"url":"/","statusCode":200,"headers":{},"body":"","storedAt":0,'
          '"operationName":1}',
    ]) {
      await box.put('k', text);
      expect(await store.read('k'), isNull, reason: text);
      expect(box.isEmpty, isTrue);
    }
  });
}
