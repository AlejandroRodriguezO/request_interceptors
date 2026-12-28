import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:gql/language.dart';
import 'package:gql_dio_link/gql_dio_link.dart';
import 'package:gql_exec/gql_exec.dart' as gql;
import 'package:request_interceptors/dio.dart' as kit show Interceptor;
import 'package:request_interceptors/dio.dart' hide Interceptor;
import 'package:test/test.dart';

import 'auth_test.dart' show FakeTokens;
import 'support.dart' show noWait;

typedef Respond = FutureOr<ResponseBody> Function(
    RequestOptions options, String? body);

class FakeAdapter implements HttpClientAdapter {
  FakeAdapter(this.respond);
  Respond respond;
  final List<RequestOptions> requests = [];
  final List<String?> bodies = [];
  bool isClosed = false;
  int cancelled = 0;
  int get count => requests.length;

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    requests.add(options);
    cancelFuture?.then((_) => cancelled++).ignore();
    final body = requestStream == null
        ? null
        : utf8.decode(await requestStream.expand((c) => c).toList());
    bodies.add(body);
    return respond(options, body);
  }

  @override
  void close({bool force = false}) => isClosed = true;
}

ResponseBody json(Object? body,
        {int status = 200, Map<String, List<String>> headers = const {}}) =>
    ResponseBody.fromString(jsonEncode(body), status, headers: {
      'content-type': ['application/json'],
      ...headers,
    });

void main() {
  late FakeAdapter inner;

  Dio build({
    AuthInterceptor? auth,
    CacheInterceptor? cache,
    DeduplicationInterceptor? deduplication,
    CircuitBreakerInterceptor? circuitBreaker,
    RetryInterceptor? retry,
    TimeoutInterceptor? timeout,
    BaseOptions? options,
  }) =>
      Dio(options ?? BaseOptions(baseUrl: 'https://api.test'))
        ..httpClientAdapter = inner
        ..addInterceptors([
          ...[timeout, retry, circuitBreaker, deduplication, cache, auth]
              .whereType<kit.Interceptor>(),
        ]);

  Matcher fails(DioExceptionType type, [Object? cause]) =>
      throwsA(isA<DioException>()
          .having((e) => e.type, 'type', type)
          .having((e) => e.error, 'error', cause ?? anything));

  Future<Response<Object?>> query(Dio dio, String text) =>
      dio.post('/graphql', data: {'query': text});

  setUp(() {
    var version = 0;
    inner = FakeAdapter((_, __) => json({'v': ++version}));
  });

  test('preserves requests and responses', () async {
    inner.respond = (_, __) => ResponseBody.fromString('{"a":1}', 201,
            statusMessage: 'Created',
            isRedirect: true,
            headers: {
              'content-type': ['application/json'],
              'set-cookie': [
                'a=1; Expires=Wed, 21 Oct 2030 07:28:00 GMT',
                'b=2; Path=/',
              ],
            })
          ..extra['httpVersion'] = '1.1'
          ..redirects = [
            RedirectRecord(302, 'GET', Uri.parse('https://b.test/')),
          ];
    final response = await build().put<Map<String, Object?>>('/x',
        data: {'k': 'é'},
        queryParameters: {
          'q': ['1', '2']
        },
        options: Options(headers: {'X-A': 1, 'X-B': null}));
    final sent = inner.requests.single;
    expect(sent.method, 'PUT');
    expect(sent.uri, Uri.parse('https://api.test/x?q=1&q=2'));
    expect(sent.headers['X-A'], '1');
    expect(sent.headers, isNot(contains('X-B')));
    expect(sent.contentType, startsWith('application/json'));
    expect(inner.bodies.single, '{"k":"é"}');
    expect(response.data, {'a': 1});
    expect((response.statusCode, response.statusMessage), (201, 'Created'));
    expect(response.realUri, Uri.parse('https://b.test/'));
    expect(response.extra['httpVersion'], '1.1');
    expect(response.headers['set-cookie'], hasLength(2));
  });

  test('preserves repeated headers and closes the original body', () async {
    var closed = 0;
    inner.respond = (_, __) => ResponseBody.fromString(
          'rejected',
          418,
          headers: {
            'x-values': ['a,b', 'c']
          },
          onClose: () => closed++,
        );
    final dio = build();
    final response = await dio.get<String>('/x',
        options: Options(
          responseType: ResponseType.plain,
          validateStatus: (_) => true,
        ));
    expect(response.headers['x-values'], ['a,b', 'c']);
    expect(closed, 1);
  });

  test('closes an unconsumed original body on a Dio status rejection',
      () async {
    var closed = 0;
    inner.respond = (_, __) => ResponseBody.fromString(
          'rejected',
          418,
          onClose: () => closed++,
        );
    await expectLater(
        build().get<Object?>('/x',
            options: Options(
              responseType: ResponseType.stream,
              receiveDataWhenStatusError: false,
            )),
        fails(DioExceptionType.badResponse));
    expect(closed, 1);
  });

  test('sends no body if there is none', () async {
    await build().get<Object?>('/x');
    expect(inner.bodies, [null]);
  });

  test('refreshes the token once, and repeats FormData', () async {
    inner.respond = (options, _) =>
        options.headers['Authorization'] == 'Bearer new'
            ? json('ok')
            : json('no', status: 401);
    final tokens = FakeTokens('old');
    final dio = build(
        auth: AuthInterceptor(
      tokenSource: tokens,
      hosts: {'api.test'},
      shouldReplay: (request) => request.method == 'POST',
    ));
    final responses = await Future.wait([
      for (var i = 0; i < 3; i++)
        dio.post<Object?>('/x', data: FormData.fromMap({'field': 'value$i'})),
    ]);
    expect(responses.map((r) => r.data), everyElement('ok'));
    expect(tokens.refreshes, 1);
    expect(inner.bodies.where((b) => b!.contains('value1')), hasLength(2));
  });

  test('streams large FormData, and does not repeat it', () async {
    inner.respond = (_, __) => json('no', status: 401);
    final tokens = FakeTokens('old');
    final dio = Dio(BaseOptions(baseUrl: 'https://api.test'))
      ..httpClientAdapter = inner
      ..addInterceptors(
        [
          AuthInterceptor(tokenSource: tokens, hosts: {'api.test'})
        ],
        maxBufferedBodyBytes: 1,
      );
    await expectLater(
      dio.post<Object?>('/x', data: FormData.fromMap({'field': 'value'})),
      fails(DioExceptionType.badResponse),
    );
    expect(inner.bodies.single, contains('value'));
    expect(tokens.refreshes, 1);
  });

  test('retries, and then reports the original error', () async {
    inner.respond = (options, _) => throw DioException.connectionTimeout(
        timeout: const Duration(seconds: 1), requestOptions: options);
    final dio = build(retry: const RetryInterceptor(policy: noWait));
    await expectLater(
        dio.get<Object?>('/x'), fails(DioExceptionType.connectionTimeout));
    expect(inner.count, 3);

    inner.requests.clear();
    inner.respond = (_, __) => json('busy', status: 503);
    await expectLater(
        dio.get<Object?>('/x'),
        throwsA(isA<DioException>()
            .having((e) => e.type, 'type', DioExceptionType.badResponse)
            .having((e) => e.response?.data, 'data', 'busy')));
    expect(inner.count, 3);
  });

  test('does not retry a bad certificate', () async {
    inner.respond = (options, _) =>
        throw DioException.badCertificate(requestOptions: options);
    await expectLater(
      build(retry: const RetryInterceptor(policy: noWait)).get<Object?>('/x'),
      fails(DioExceptionType.badCertificate),
    );
    expect(inner.count, 1);
  });

  test('reports an open circuit as a connection error', () async {
    inner.respond = (_, __) => json('x', status: 500);
    final dio =
        build(circuitBreaker: CircuitBreakerInterceptor(failureThreshold: 1));
    await expectLater(
        dio.get<Object?>('/x'), fails(DioExceptionType.badResponse));
    await expectLater(dio.get<Object?>('/x'),
        fails(DioExceptionType.connectionError, isA<CircuitOpenException>()));
  });

  test('limits the time of a request', () async {
    inner.respond = (_, __) => Completer<ResponseBody>().future;
    await expectLater(
      build(
        timeout: const TimeoutInterceptor(timeout: Duration(milliseconds: 20)),
      ).get<Object?>('/x'),
      fails(DioExceptionType.receiveTimeout),
    );
    expect(inner.cancelled, 1);
  });

  test('applies receiveTimeout to a body that stalls', () async {
    inner.respond =
        (_, __) => ResponseBody(StreamController<Uint8List>().stream, 200);
    final dio = build(
        options: BaseOptions(
            baseUrl: 'https://api.test',
            receiveTimeout: const Duration(milliseconds: 20)));
    await expectLater(
        dio.get<Object?>('/x').timeout(const Duration(seconds: 2)),
        fails(DioExceptionType.receiveTimeout));
  });

  test('cancelling reaches the inner adapter, but not other callers', () async {
    final gate = Completer<void>();
    inner.respond = (_, __) => gate.future.then((_) => json('ok'));
    final dio = build(deduplication: DeduplicationInterceptor());
    final token = CancelToken();
    final first = dio.get<Object?>('/x', cancelToken: token);
    final second = dio.get<Object?>('/x');
    final check = expectLater(first, fails(DioExceptionType.cancel));
    await pumpEventQueue();
    expect(inner.count, 1);
    token.cancel();
    await check;
    gate.complete();
    expect((await second).data, 'ok');
    expect(inner.cancelled, 1);
  });

  test('delivers downloads and progress as they arrive', () async {
    final body = StreamController<Uint8List>();
    inner.respond = (_, __) => ResponseBody(body.stream, 200);
    final dio = build(
      cache: CacheInterceptor(store: MemoryCacheStore()),
      deduplication: DeduplicationInterceptor(),
    );
    final response = await dio.get<ResponseBody>('/file',
        options: Options(responseType: ResponseType.stream));
    final chunks = StreamIterator(response.data!.stream);
    body.add(Uint8List(3));
    expect(await chunks.moveNext(), isTrue);
    await chunks.cancel();

    inner.respond = (_, __) =>
        ResponseBody(Stream.fromIterable([Uint8List(1), Uint8List(2)]), 200);
    final progress = <int>[];
    await dio.get<Object?>('/other',
        options: Options(responseType: ResponseType.bytes),
        onReceiveProgress: (count, _) => progress.add(count));
    expect(progress, [1, 3]);
  });

  test('a policy can be chosen for each request', () async {
    final dio = build(
        cache: CacheInterceptor(
            store: MemoryCacheStore(), policy: const CachePolicy.noCache()));
    final options = const CachePolicy.cacheFirst()
        .toOptions(Options(extra: {'mine': 1}, headers: {'x': 'y'}));
    expect(options.extra!['mine'], 1);
    for (var i = 0; i < 2; i++) {
      expect((await dio.get<Object?>('/x', options: options)).data, {'v': 1});
    }
    expect((await dio.get<Object?>('/x')).data, {'v': 2});
  });

  test('interceptors can be added one at a time, next to those of Dio',
      () async {
    final seen = <String>[];
    final dio = Dio(BaseOptions(baseUrl: 'https://api.test'))
      ..httpClientAdapter = inner
      ..interceptors.add(InterceptorsWrapper(
        onRequest: (options, handler) {
          seen.add('request');
          options.headers['x-mine'] = '1';
          handler.next(options);
        },
        onResponse: (response, handler) {
          seen.add('response');
          handler.next(response);
        },
      ))
      ..addInterceptor(const RetryInterceptor(policy: noWait))
      ..addInterceptor(CacheInterceptor(
          store: MemoryCacheStore(), policy: const CachePolicy.cacheFirst()));
    inner.respond = (_, __) => json('x', status: inner.count < 3 ? 503 : 200);
    await dio.get<Object?>('/x');
    expect(inner.count, 3);
    expect(inner.requests.last.headers['x-mine'], '1');
    await dio.get<Object?>('/x');
    expect(inner.count, 3, reason: 'answered from the cache');
    expect(seen, ['request', 'response', 'request', 'response']);
  });

  test('GraphQL queries are cached and retried, mutations are not', () async {
    inner.respond = (_, __) => json({
          'data': {'n': inner.count}
        });
    final dio = build(
      cache: CacheInterceptor(
          store: MemoryCacheStore(), policy: const CachePolicy.cacheFirst()),
      retry: const RetryInterceptor(policy: noWait),
    );
    expect((await query(dio, '{ n }')).data, (await query(dio, '{ n }')).data);
    expect(inner.count, 1);
    await query(dio, 'mutation { n }');
    await query(dio, 'mutation { n }');
    expect(inner.count, 3);
    inner.respond = (_, __) => json('x', status: 503);
    await expectLater(
        query(dio, 'mutation { x }'), fails(DioExceptionType.badResponse));
    expect(inner.count, 4);
  });

  test('works with a GraphQL client for Dio', () async {
    inner.respond =
        (options, _) => options.headers['Authorization'] == 'Bearer new'
            ? json({
                'data': {'a': 1}
              })
            : json({
                'errors': [
                  {
                    'message': 'x',
                    'extensions': {'code': 'UNAUTHENTICATED'}
                  }
                ]
              });
    final link = DioLink(
      'https://api.test/graphql',
      client: build(
        auth: AuthInterceptor(
            tokenSource: FakeTokens('old'), hosts: {'api.test'}),
      ),
    );
    final response = await link
        .request(gql.Request(
            operation: gql.Operation(document: parseString('query A { a }'))))
        .first;
    expect(response.data, {'a': 1});
  });

  test('closes the inner adapter', () {
    build().close();
    expect(inner.isClosed, isTrue);
  });
}
