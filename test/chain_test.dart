import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:request_interceptors/request_interceptors.dart';
import 'package:request_interceptors/src/connectors/interceptor_chain.dart';
import 'package:test/test.dart';

import 'support.dart';

final class _Recorder extends Interceptor {
  const _Recorder(this.name, this.events);
  final String name;
  final List<String> events;

  @override
  Future<InterceptedResponse> intercept(request, next) async {
    events.add('$name>');
    final response = await next(request);
    events.add('<$name');
    return response;
  }
}

final class _Tokens implements TokenSource {
  @override
  Future<String?> read() async => 't';
  @override
  Future<String?> refresh(String rejectedToken) async => null;
}

void main() {
  test('runs interceptors in order around the inner client', () async {
    final events = <String>[];
    final client = chainClient(
      inner: FakeClient((_, __) {
        events.add('send');
        return reply('ok');
      }),
      interceptors: [_Recorder('a', events), _Recorder('b', events)],
    );
    expect((await client.get(apiUrl)).body, 'ok');
    expect(events, ['a>', 'b>', 'send', '<b', '<a']);
  });

  test('sorts interceptors, and buffers by default', () async {
    final chain = InterceptorChain([
      const LoggingInterceptor(),
      const TimeoutInterceptor(),
      const RetryInterceptor(),
      CircuitBreakerInterceptor(),
      DeduplicationInterceptor(),
      CacheInterceptor(store: MemoryCacheStore()),
      AuthInterceptor(tokenSource: _Tokens(), hosts: {'api.test'}),
      const _Recorder('a', []),
      const _Recorder('b', []),
    ]);
    expect(chain.interceptors.map((i) => i.stage), [
      InterceptorStage.application,
      ...InterceptorStage.values,
    ]);
    expect(chain.interceptors.take(2).map((i) => (i as _Recorder).name),
        ['a', 'b']);
    const custom = BufferingInterceptor(maxBytes: 1);
    expect(InterceptorChain([custom]).interceptors, [same(custom)]);
  });

  test('defaultRequestKey tells requests apart', () {
    final base = defaultRequestKey(request(method: 'POST', body: 'a'));
    expect(defaultRequestKey(request(method: 'POST', body: 'b')), isNot(base));
    expect(defaultRequestKey(request(method: 'QUERY', body: 'a')), isNot(base));
    expect(
      defaultRequestKey(
          request(method: 'POST', body: 'a', headers: {'Authorization': 'x'})),
      isNot(base),
    );
    expect(
      defaultRequestKey(
          request(method: 'post', body: 'a', headers: {'X-Request-Id': '1'})),
      base,
    );
  });

  test('buffering turns a failure of the body into a failure of the request',
      () async {
    var attempts = 0;
    final client = standardClient(
      retry: const RetryInterceptor(policy: noWait),
      inner: FakeClient((_, __) => ++attempts == 1
          ? http.StreamedResponse(
              Stream.fromFutures([
                Future.value(utf8.encode('par')),
                Future.error(const FormatException('socket')),
              ]),
              200)
          : reply('complete')),
    );
    expect(await client.read(apiUrl), 'complete');
    expect(attempts, 2);
  });

  test('event streams are delivered as they arrive', () async {
    final events = StreamController<List<int>>();
    final client = standardClient(
      cache: CacheInterceptor(store: MemoryCacheStore()),
      deduplication: DeduplicationInterceptor(),
      timeout: const TimeoutInterceptor(),
      logging: [LoggingInterceptor(log: (_) {}, detail: LogDetail.bodies)],
      inner: FakeClient((_, __) => http.StreamedResponse(events.stream, 200,
          headers: {'content-type': 'text/event-stream; charset=utf-8'})),
    );
    final response = await client.send(http.Request('GET', apiUrl));
    final received = StreamIterator(response.stream);
    events.add([1]);
    expect(await received.moveNext(), isTrue);
    expect(received.current, [1]);
    await received.cancel();
  });
}
