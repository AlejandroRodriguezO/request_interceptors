import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:http/http.dart' as http;
import 'package:request_interceptors/request_interceptors.dart';
import 'package:test/test.dart';

import 'support.dart';

class _BrokenStore implements CacheStore {
  Never _fail() => throw StateError('disk full');
  @override
  Future<CacheEntry?> read(String key) async => _fail();
  @override
  Future<void> write(String key, CacheEntry entry) async => _fail();
  @override
  Future<void> delete(String key) async => _fail();
  @override
  Future<int> deleteWhere(bool Function(CacheEntry entry) test) async =>
      _fail();
  @override
  Future<void> clear() async => _fail();
}

void main() {
  var now = DateTime.utc(2030);
  void advance(Duration duration) => now = now.add(duration);
  T timed<T>(T Function() body) => withClock(Clock(() => now), body);

  late MemoryCacheStore store;
  late CacheInterceptor cache;
  late FakeClient inner;

  InterceptedClient build(
    CachePolicy policy, {
    bool buffered = false,
    int maxEntryBytes = 1000,
    CacheStore? customStore,
  }) {
    cache = CacheInterceptor(
      store: customStore ?? store,
      policy: policy,
      maxEntryBytes: maxEntryBytes,
    );
    return chainClient(
      inner: inner,
      interceptors: [
        cache,
        BufferingInterceptor(shouldBuffer: (_) => buffered)
      ],
    );
  }

  String? status(http.Response response) =>
      response.headers[CacheInterceptor.statusHeader];

  setUp(() {
    store = MemoryCacheStore();
    var version = 0;
    inner = FakeClient((_, __) => reply('v${++version}'));
  });

  for (final buffered in [true, false]) {
    test('cacheFirst uses fresh entries only (buffered: $buffered)', () {
      return timed(() async {
        final client = build(
            const CachePolicy.cacheFirst(ttl: Duration(minutes: 1)),
            buffered: buffered);
        expect((await client.get(apiUrl)).body, 'v1');
        final hit = await client.get(apiUrl);
        expect((hit.body, status(hit)), ('v1', 'fresh'));
        advance(const Duration(minutes: 1));
        expect((await client.get(apiUrl)).body, 'v2');
      });
    });
  }

  test('cacheAndNetwork with a ttl updates old entries in the background', () {
    return timed(() async {
      final client =
          build(const CachePolicy.cacheAndNetwork(ttl: Duration(minutes: 1)));
      await client.get(apiUrl);
      advance(const Duration(minutes: 2));
      final stale = await Future.wait([client.get(apiUrl), client.get(apiUrl)]);
      expect(
          stale.map((r) => (r.body, status(r))), everyElement(('v1', 'stale')));
      await pumpEventQueue();
      expect(inner.count, 2, reason: 'refreshes are shared');
      final fresh = await client.get(apiUrl);
      expect((fresh.body, status(fresh)), ('v2', 'fresh'));
    });
  });

  test('networkFirst falls back to the cache, within maxStale', () {
    return timed(() async {
      final client =
          build(const CachePolicy.networkFirst(maxStale: Duration(hours: 1)));
      expect((await client.get(apiUrl)).body, 'v1');
      expect((await client.get(apiUrl)).body, 'v2');
      inner.respond = (_, __) => throw http.ClientException('offline');
      final stale = await client.get(apiUrl);
      expect((stale.body, status(stale)), ('v2', 'stale'));
      advance(const Duration(hours: 2));
      await expectLater(
          client.get(apiUrl), throwsA(isA<http.ClientException>()));
    });
  });

  test('cacheOnly never uses the network', () async {
    final miss = await build(const CachePolicy.cacheOnly()).get(apiUrl);
    expect((miss.statusCode, status(miss), inner.count), (504, 'miss', 0));
    await build(const CachePolicy.networkFirst()).get(apiUrl);
    final hit = await build(const CachePolicy.cacheOnly()).get(apiUrl);
    expect((hit.body, inner.count), ('v1', 1));
  });

  test('validates a stale entry with its ETag', () {
    return timed(() async {
      inner.respond = (request, _) => request.headers['if-none-match'] == '"1"'
          ? reply('', status: 304, headers: {'etag': '"1"'})
          : reply('body', headers: {'etag': '"1"'});
      final client =
          build(const CachePolicy.cacheFirst(ttl: Duration(minutes: 1)));
      await client.get(apiUrl);
      advance(const Duration(minutes: 2));
      final confirmed = await client.get(apiUrl);
      expect((confirmed.statusCode, confirmed.body, status(confirmed)),
          (200, 'body', 'revalidated'));
      expect(status(await client.get(apiUrl)), 'fresh');
      expect(inner.count, 2);
    });
  });

  test('leaves conditional and range requests to the caller', () async {
    final client = build(const CachePolicy.cacheFirst());
    for (final name in ['If-None-Match', 'Range']) {
      await client.get(apiUrl, headers: {name: 'x'});
    }
    expect((inner.count, store.length), (2, 0));
  });

  test('obeys Cache-Control unless told otherwise', () {
    return timed(() async {
      Future<int> requestsFor(String header, {bool respect = true}) async {
        store = MemoryCacheStore();
        inner = FakeClient(
            (_, __) => reply('x', headers: {'cache-control': header}));
        final client =
            build(CachePolicy.cacheFirst(respectCacheControl: respect));
        await client.get(apiUrl);
        advance(const Duration(seconds: 30));
        await client.get(apiUrl);
        return inner.count;
      }

      expect(await requestsFor('no-store'), 2);
      expect(await requestsFor('no-cache'), 2);
      expect(await requestsFor('max-age=10'), 2);
      expect(await requestsFor('private, max-age=60'), 1);
      expect(await requestsFor('no-store', respect: false), 1);
    });
  });

  test('a request can force the use of the network', () async {
    final client = build(const CachePolicy.cacheFirst());
    await client.get(apiUrl);
    final forced =
        await client.get(apiUrl, headers: {'Cache-Control': 'no-cache'});
    expect(forced.body, 'v2');
    expect((await client.get(apiUrl)).body, 'v2', reason: 'entry is replaced');
  });

  test('stores only complete and successful responses', () async {
    final client = build(const CachePolicy.cacheFirst(), maxEntryBytes: 5);
    inner.respond = (_, __) => reply('no', status: 500);
    await client.get(apiUrl);
    inner.respond = (_, __) => reply('too large', announceLength: false);
    expect((await client.get(apiUrl)).body, 'too large');
    inner.respond = (_, __) => http.StreamedResponse(
        Stream.fromFutures([
          Future.value([1]),
          Future.error('broken')
        ]),
        200);
    await expectLater(client.get(apiUrl), throwsA('broken'));
    inner.respond = (_, __) => reply('ok', headers: {'set-cookie': 's=1'});
    final aborted = await client.send(http.Request('GET', apiUrl));
    await aborted.stream.listen(null).cancel();
    expect(store.length, 0);
    await client.get(apiUrl);
    final hit = await client.get(apiUrl);
    expect(status(hit), 'fresh');
    expect(hit.headers, isNot(contains('set-cookie')));
  });

  test('keeps users apart', () async {
    final client = build(const CachePolicy.cacheFirst());
    expect(
        (await client.get(apiUrl, headers: {'Authorization': 'a'})).body, 'v1');
    expect(
        (await client.get(apiUrl, headers: {'Authorization': 'b'})).body, 'v2');
  });

  test('does not store a response requested before an eviction', () async {
    final gate = Completer<http.StreamedResponse>();
    inner.respond = (_, __) => gate.future;
    final client = build(const CachePolicy.cacheFirst());
    final pending = client.get(apiUrl);
    await pumpEventQueue();
    await cache.evictWhere((entry) => entry.url.path == '/items');
    gate.complete(reply('old'));
    await pending;
    expect(store.length, 0);
  });

  test('a broken store does not affect requests', () async {
    final client =
        build(const CachePolicy.cacheFirst(), customStore: _BrokenStore());
    expect((await client.get(apiUrl)).body, 'v1');
  });

  test('caches GraphQL queries by variables, and never errors or mutations',
      () async {
    inner.respond = (_, body) => body.contains('bad')
        ? reply({
            'data': null,
            'errors': [
              {'message': 'x'}
            ]
          })
        : reply({
            'data': {'n': inner.count}
          });
    final client = build(const CachePolicy.cacheFirst());
    const query = r'query Get($id: ID) { item(id: $id) }';
    final a = await graphql(client, query, variables: {'id': 1});
    final b = await graphql(client, query, variables: {'id': 2});
    expect(a.body, isNot(b.body));
    expect((await graphql(client, query, variables: {'id': 1})).body, a.body);
    expect(inner.count, 2);

    await graphql(client, '{ bad }');
    await graphql(client, 'mutation { x }');
    expect(store.length, 2);
    expect(await cache.evictOperation('Get'), 2);
  });

  test('cacheFirst without a ttl never expires', () {
    return timed(() async {
      final client = build(const CachePolicy.cacheFirst());
      await client.get(apiUrl);
      advance(const Duration(days: 1000));
      expect((await client.get(apiUrl)).body, 'v1');
    });
  });

  test('cacheAndNetwork without a ttl updates the entry every time', () async {
    final client = build(const CachePolicy.cacheAndNetwork());
    final bodies = <String>[];
    for (var i = 0; i < 3; i++) {
      bodies.add((await client.get(apiUrl)).body);
      await pumpEventQueue();
    }
    expect(bodies, ['v1', 'v1', 'v2']);
    expect(inner.count, 3);
  });

  test('networkOnly stores responses, but never uses them', () async {
    final client = build(const CachePolicy.networkOnly());
    await client.get(apiUrl);
    expect((await client.get(apiUrl)).body, 'v2');
    expect(store.length, 1);
    inner.respond = (_, __) => throw http.ClientException('offline');
    await expectLater(client.get(apiUrl), throwsA(isA<http.ClientException>()));
  });

  test('networkOnly skips cached validators', () async {
    inner.respond = (_, __) => reply('first', headers: {'etag': '"first"'});
    await build(const CachePolicy.cacheFirst()).get(apiUrl);

    inner.respond = (request, _) {
      expect(request.headers, isNot(contains('if-none-match')));
      return reply('second');
    };
    expect((await build(const CachePolicy.networkOnly()).get(apiUrl)).body,
        'second');
  });

  test('cache scope separates sessions with hidden credentials', () async {
    String? scope = 'alice';
    final client = chainClient(inner: inner, interceptors: [
      CacheInterceptor(
        store: store,
        policy: const CachePolicy.cacheFirst(),
        scopeFor: (_) => scope,
      ),
    ]);
    expect((await client.get(apiUrl)).body, 'v1');
    scope = 'bob';
    expect((await client.get(apiUrl)).body, 'v2');
    scope = 'alice';
    expect((await client.get(apiUrl)).body, 'v1');
    scope = null;
    expect((await client.get(apiUrl)).body, 'v3');
    expect(store.length, 2);
  });

  test('does not cache a GraphQL object without data', () async {
    inner.respond = (_, __) => reply(<String, Object?>{});
    final client = build(const CachePolicy.cacheFirst());
    await graphql(client, '{ a }');
    await graphql(client, '{ a }');
    expect(inner.count, 2);
    expect(store.length, 0);
  });

  test('noCache neither reads nor writes', () async {
    await build(const CachePolicy.noCache()).get(apiUrl);
    expect(store.length, 0);
    await build(const CachePolicy.networkOnly()).get(apiUrl);
    final response = await build(const CachePolicy.noCache()).get(apiUrl);
    expect(response.body, 'v3');
  });

  test('ignores the Cache-Control header of GraphQL responses by default',
      () async {
    inner.respond = (_, __) => reply({
          'data': {'a': 1}
        }, headers: {
          'cache-control': 'no-store'
        });
    for (final (respect, requests) in [(null, 1), (true, 3)]) {
      final client =
          build(CachePolicy.cacheFirst(respectCacheControl: respect));
      await graphql(client, '{ a }');
      await graphql(client, '{ a }');
      expect(inner.count, requests);
      await cache.clear();
    }
  });

  test('CacheEntry survives a round trip through JSON', () {
    final entry = CacheEntry(
      url: apiUrl,
      operationName: 'A',
      statusCode: 200,
      headers: {'ETag': '"1"'},
      bodyBytes: Uint8List.fromList([0, 255]),
      storedAt: DateTime.utc(2030),
    );
    final copy = CacheEntry.fromJson(
        jsonDecode(jsonEncode(entry.toJson())) as Map<String, Object?>);
    expect(copy.toJson(), entry.toJson());
    expect(copy.etag, '"1"');
    expect(() => CacheEntry.fromJson({}), throwsFormatException);
  });

  test('MemoryCacheStore evicts the least recently used entries', () async {
    CacheEntry entry(int size) => CacheEntry(
        url: apiUrl,
        statusCode: 200,
        headers: {},
        bodyBytes: Uint8List(size),
        storedAt: now);
    final store = MemoryCacheStore(maxEntries: 2, maxBytes: 10);
    await store.write('a', entry(1));
    await store.write('b', entry(1));
    await store.read('a');
    await store.write('c', entry(1));
    expect(await store.read('b'), isNull);
    await store.write('d', entry(9));
    expect(store.length, 2);
    await store.write('e', entry(11));
    expect(await store.read('e'), isNull);
    expect(store.length, 2);
  });
}
