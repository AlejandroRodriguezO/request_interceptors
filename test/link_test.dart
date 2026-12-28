import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:gql/language.dart';
import 'package:gql_exec/gql_exec.dart';
import 'package:gql_http_link/gql_http_link.dart';
import 'package:gql_link/gql_link.dart';
import 'package:http/http.dart' as http;
import 'package:request_interceptors/graphql.dart';
import 'package:test/test.dart';

import 'auth_test.dart' show FakeTokens;
import 'support.dart' show FakeClient, noWait;

void main() {
  late List<Request> sent;
  late FutureOr<Map<String, Object?>> Function(Request request) respond;

  Stream<Response> terminate(Request request, [NextLink? _]) async* {
    sent.add(request);
    yield const ResponseParser()
        .parseResponse({...await respond(request)}).withContextEntry(
            const HttpLinkResponseContext(statusCode: 200, headers: {}));
  }

  Link build(List<Interceptor> interceptors) => Link.from([
        InterceptorLink('https://api.test/graphql', interceptors: interceptors),
        Link.function(terminate),
      ]);

  Request parse(String document, {Map<String, Object?> variables = const {}}) =>
      Request(
        operation: Operation(document: parseString(document)),
        variables: {...variables},
      );

  String? token(Request request) =>
      request.context.entry<HttpLinkHeaders>()?.headers['Authorization'];

  setUp(() {
    sent = [];
    respond = (_) => {
          'data': {'n': sent.length}
        };
  });

  test('passes requests and responses on unchanged', () async {
    final request = parse(r'query Q($a: Int) { n(a: $a) }', variables: {'a': 1})
        .withContextEntry(const HttpLinkHeaders(headers: {'x-a': '1'}));
    final response =
        await build([const LoggingInterceptor()]).request(request).toList();
    expect(response.single.data, {'n': 1});
    expect(sent.single.variables, {'a': 1});
    expect(sent.single.operation, request.operation);
    expect(sent.single.context.entry<HttpLinkHeaders>()!.headers['x-a'], '1');
  });

  test('refreshes the token for queries and mutations', () async {
    respond = (request) => token(request) == 'Bearer new'
        ? {
            'data': {'ok': true}
          }
        : {
            'errors': [
              {
                'message': 'x',
                'extensions': {'code': 'UNAUTHENTICATED'}
              }
            ]
          };
    final tokens = FakeTokens('old');
    final link = build([
      AuthInterceptor(
        tokenSource: tokens,
        hosts: {'api.test'},
        shouldReplay: (_) => true,
      )
    ]);
    final responses = await Future.wait([
      link.request(parse('{ ok }')).first,
      link.request(parse('mutation { ok }')).first,
    ]);
    expect(responses.map((r) => r.data), everyElement({'ok': true}));
    expect(tokens.refreshes, 1);
  });

  test('retries queries only, and passes the original error on', () async {
    const error = ServerException(statusCode: 503);
    respond = (_) => throw error;
    final link = build([const RetryInterceptor(policy: noWait)]);
    await expectLater(link.request(parse('{ n }')), emitsError(same(error)));
    expect(sent, hasLength(3));
    await expectLater(
        link.request(parse('mutation { n }')), emitsError(same(error)));
    expect(sent, hasLength(4));

    final offline =
        ServerException(originalException: http.ClientException('offline'));
    respond = (_) => throw offline;
    await expectLater(link.request(parse('{ n }')), emitsError(same(offline)));
    expect(sent, hasLength(7));
  });

  test('does not treat a malformed success as data', () async {
    respond = (_) => throw const ServerException(statusCode: 200);
    final store = MemoryCacheStore();
    final link = build([CacheInterceptor(store: store)]);
    await expectLater(
        link.request(parse('{ n }')), emitsError(isA<ServerException>()));
    expect(store.length, 0);
  });

  test('answers from the cache, with errors for a missing entry', () async {
    final store = MemoryCacheStore();
    final link = build([
      CacheInterceptor(store: store, policy: const CachePolicy.cacheFirst())
    ]);
    final first = await link.request(parse('query A { n }')).first;
    final second = await link.request(parse('query A { n }')).first;
    expect(sent, hasLength(1));
    expect(second.data, first.data);
    expect((await link.request(parse('query A { other: n }')).first).data,
        {'n': 2});
    await expectLater(
      build([
        CacheInterceptor(
            store: MemoryCacheStore(), policy: const CachePolicy.cacheOnly()),
      ]).request(parse('{ n }')),
      emitsError(isA<ServerException>()
          .having((e) => e.statusCode, 'statusCode', 504)),
    );
  });

  test('wraps errors created by interceptors', () async {
    respond = (_) => Completer<Map<String, Object?>>().future;
    await expectLater(
      build([
        const TimeoutInterceptor(timeout: Duration(milliseconds: 10)),
      ]).request(parse('{ n }')),
      emitsError(isA<ServerException>().having((e) => e.originalException,
          'originalException', isA<TimeoutException>())),
    );
  });

  test('HttpLink cancels each timed-out HTTP attempt', () async {
    final underTest =
        FakeClient((_, __) => Completer<http.StreamedResponse>().future);
    final transport = InterceptorLinkHttpClient(inner: underTest);
    addTearDown(transport.close);
    final link = Link.from([
      InterceptorLink('https://api.test/graphql', interceptors: [
        const RetryInterceptor(
            policy: RetryPolicy(
          maxAttempts: 2,
          baseDelay: Duration.zero,
        )),
        const TimeoutInterceptor(timeout: Duration(milliseconds: 20)),
      ]),
      HttpLink('https://api.test/graphql', httpClient: transport),
    ]);

    await expectLater(
        link.request(parse('{ n }')),
        emitsError(isA<ServerException>().having(
            (e) => e.originalException, 'cause', isA<TimeoutException>())));
    expect(underTest.count, 2);
    await Future.wait(underTest.requests
            .map((request) => (request as http.Abortable).abortTrigger!))
        .timeout(const Duration(seconds: 1));
  });

  test('preserves all incremental emissions', () async {
    Stream<Response> multiple(Request _, [NextLink? forward]) =>
        Stream.fromIterable([
          const Response(response: {
            'data': {'n': 1}
          }),
          const Response(response: {'incremental': <Object?>[]}),
        ]);
    final link = Link.from([
      InterceptorLink('https://api.test/graphql', interceptors: const []),
      Link.function(multiple),
    ]);
    final response = await link.request(parse('{ ... @defer { n } }')).toList();
    expect(response, hasLength(2));
  });

  test('stops when the listener cancels', () {
    fakeAsync((async) {
      respond = (_) => throw const ServerException(statusCode: 503);
      final subscription = build([
        const RetryInterceptor(
          policy: RetryPolicy(
            baseDelay: Duration(seconds: 10),
            useJitter: false,
          ),
        ),
      ])
          .request(parse('{ n }'))
          .listen(null, onError: (Object e) => fail('$e'));
      async.elapse(const Duration(seconds: 1));
      expect(sent, hasLength(1));
      subscription.cancel();
      async.elapse(const Duration(minutes: 1));
      expect(sent, hasLength(1));
    });
  });

  test('does not repeat uploads', () async {
    respond = (_) => throw const ServerException(statusCode: 503);
    final file = http.MultipartFile.fromString('f', 'content');
    await expectLater(
      build([const RetryInterceptor(policy: noWait)]).request(
          parse(r'query Q($f: Upload) { n(f: $f) }', variables: {'f': file})),
      emitsError(isA<ServerException>()),
    );
    expect(sent.single.variables['f'], same(file));
  });

  test('passes subscriptions on', () async {
    final events = StreamController<Response>();
    final link = Link.from([
      InterceptorLink('https://api.test',
          interceptors: [DeduplicationInterceptor()]),
      Link.function((_, [__]) => events.stream),
    ]);
    events
      ..add(const Response(response: {}, data: {'a': 1}))
      ..add(const Response(response: {}, data: {'a': 2}))
      ..close().ignore();
    expect(
        await link.request(parse('subscription { a }')).toList(), hasLength(2));
  });
}
