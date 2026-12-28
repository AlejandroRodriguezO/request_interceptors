import 'dart:async';

import 'package:clock/clock.dart';
import 'package:fake_async/fake_async.dart';
import 'package:http/http.dart' as http;
import 'package:request_interceptors/request_interceptors.dart';
import 'package:request_interceptors/src/interceptors/circuit_breaker/circuit_breaker.dart';
import 'package:test/test.dart';

import 'support.dart';

void main() {
  group('RetryInterceptor', () {
    InterceptedClient build(FakeClient inner, RetryPolicy policy,
            {void Function(RetryEvent)? onRetry}) =>
        chainClient(
          inner: inner,
          interceptors: [RetryInterceptor(policy: policy, onRetry: onRetry)],
        );

    test('retries errors and status codes, then passes on the last', () async {
      final events = <RetryEvent>[];
      var n = 0;
      final inner = FakeClient((_, __) => ++n == 1
          ? throw http.ClientException('down')
          : reply('busy', status: 503));
      final response =
          await build(inner, noWait, onRetry: events.add).get(apiUrl);
      expect(
          (response.statusCode, response.body, inner.count), (503, 'busy', 3));
      expect(events.map((e) => (e.attempt, e.statusCode, e.error != null)),
          [(1, null, true), (2, 503, false)]);
    });

    test('has no hidden limit on the number of attempts', () async {
      final inner = FakeClient((_, __) => throw http.ClientException('down'));
      await expectLater(
        build(inner,
                const RetryPolicy(maxAttempts: 20, baseDelay: Duration.zero))
            .get(apiUrl),
        throwsA(isA<http.ClientException>()),
      );
      expect(inner.count, 20);
    });

    test('repeats GraphQL queries, but no writes', () async {
      final inner = FakeClient((_, __) => reply('x', status: 503));
      final client = build(inner, noWait);
      Future<int> count(Future<Object?> Function() send) async {
        inner.requests.clear();
        await send();
        return inner.count;
      }

      expect(await count(() => client.post(apiUrl)), 1);
      expect(await count(() => client.put(apiUrl)), 1);
      expect(await count(() => graphql(client, 'mutation { a }')), 1);
      expect(await count(() => graphql(client, '{ a }')), 3);
    });

    test('cancelling ends the wait between attempts', () {
      fakeAsync((async) {
        final inner = FakeClient((_, __) => reply('x', status: 503));
        final abort = Completer<void>();
        Object? error;
        build(
          inner,
          const RetryPolicy(baseDelay: Duration(seconds: 10), useJitter: false),
        )
            .send(http.AbortableRequest('GET', apiUrl,
                abortTrigger: abort.future))
            .then<void>((_) {}, onError: (Object e) => error = e);
        async.elapse(const Duration(seconds: 1));
        abort.complete();
        async.flushMicrotasks();
        expect(error, isA<http.RequestAbortedException>());
        async.elapse(const Duration(minutes: 1));
        expect(inner.count, 1);
      });
    });

    test('calculates delays', () {
      InterceptedResponse busy([String? after]) =>
          toInterceptedResponse(reply('',
              status: 503, headers: {if (after != null) 'retry-after': after}));
      const policy = RetryPolicy(
          maxAttempts: 100,
          baseDelay: Duration(seconds: 1),
          maxDelay: Duration(seconds: 10),
          useJitter: false);
      Duration? after(int attempt) =>
          policy.delayAfterResponse(busy(), attempt);
      expect(
          [1, 2, 3, 5, 99].map((a) => after(a)!.inSeconds), [1, 2, 4, 10, 10]);
      expect(after(100), isNull);
      expect(
          policy.delayAfterResponse(busy('7'), 1), const Duration(seconds: 7));
      expect(policy.delayAfterResponse(busy('86400'), 1), isNull);
      expect(policy.delayAfterResponse(busy('soon'), 1),
          const Duration(seconds: 1));
      withClock(Clock.fixed(DateTime.utc(1994, 11, 6, 8, 49, 30)), () {
        expect(
            policy.delayAfterResponse(busy('Sun, 06 Nov 1994 08:49:37 GMT'), 1),
            const Duration(seconds: 7));
      });
    });
  });

  group('DeduplicationInterceptor', () {
    late Completer<http.StreamedResponse> gate;
    late FakeClient inner;
    late InterceptedClient client;

    setUp(() {
      gate = Completer();
      inner = FakeClient((_, __) => gate.future);
      client = chainClient(
        inner: inner,
        interceptors: [DeduplicationInterceptor()],
      );
    });

    test('shares responses to identical requests only', () async {
      final same = [client.get(apiUrl), client.get(apiUrl)];
      final other = [
        graphql(client, '{ a }'),
        graphql(client, '{ a }'),
        graphql(client, '{ b }'),
        graphql(client, 'mutation { c }'),
        graphql(client, 'mutation { c }'),
      ];
      await pumpEventQueue();
      expect(inner.count, 5);
      Future.wait([...same, ...other]).ignore();
    });

    test('delivers the body to every caller, and then starts over', () async {
      final callers = [for (var i = 0; i < 3; i++) client.get(apiUrl)];
      await pumpEventQueue();
      gate.complete(reply('x'));
      expect(
          (await Future.wait(callers)).map((r) => r.body), everyElement('x'));
      expect(inner.count, 1);
      inner.respond = (_, __) => reply('y');
      expect((await client.get(apiUrl)).body, 'y');
    });

    for (final announceLength in [true, false]) {
      test('does not share oversized bodies (length: $announceLength)',
          () async {
        final limited = chainClient(inner: inner, interceptors: [
          DeduplicationInterceptor(maxSharedBytes: 1),
          const BufferingInterceptor(maxBytes: 1),
        ]);
        final callers = [limited.get(apiUrl), limited.get(apiUrl)];
        await pumpEventQueue();
        expect(inner.count, 1);
        var nextReply = 0;
        inner.respond = (_, __) =>
            reply('new ${++nextReply}', announceLength: announceLength);
        gate.complete(reply('original', announceLength: announceLength));
        final responses = await Future.wait(callers);
        expect(
            responses.map((response) => response.body), ['original', 'new 1']);
        expect(inner.count, 2);
      });
    }

    test('does not share a response buffered above the deduplication limit',
        () async {
      final limited = chainClient(inner: inner, interceptors: [
        DeduplicationInterceptor(maxSharedBytes: 1),
      ]);
      final callers = [limited.get(apiUrl), limited.get(apiUrl)];
      await pumpEventQueue();
      inner.respond = (_, __) => reply('separate');
      gate.complete(reply('original'));
      final responses = await Future.wait(callers);
      expect(
          responses.map((response) => response.body), ['original', 'separate']);
    });

    test('does not join a request from another scope', () async {
      var scope = 'alice';
      final scoped = chainClient(inner: inner, interceptors: [
        DeduplicationInterceptor(scopeFor: (_) => scope),
      ]);
      final first = scoped.get(apiUrl);
      await pumpEventQueue();
      scope = 'bob';
      inner.respond = (_, __) => reply('bob');
      final second = await scoped.get(apiUrl);
      expect(second.body, 'bob');
      gate.complete(reply('alice'));
      expect((await first).body, 'alice');
    });

    test('shares failures without unhandled errors', () async {
      final alone = client.get(apiUrl);
      final other = client.get(apiUrl);
      await pumpEventQueue();
      gate.completeError(http.ClientException('down'));
      await expectLater(alone, throwsA(isA<http.ClientException>()));
      await expectLater(other, throwsA(isA<http.ClientException>()));
    });

    test('cancelling one caller does not affect the others', () async {
      final leaderAbort = Completer<void>();
      final followerAbort = Completer<void>();
      Future<http.StreamedResponse> send(Future<void>? trigger) => client
          .send(http.AbortableRequest('GET', apiUrl, abortTrigger: trigger));
      final leader = send(leaderAbort.future);
      final cancelled = send(followerAbort.future);
      final survivors = [send(null), send(null)];
      await pumpEventQueue();
      followerAbort.complete();
      await expectLater(
          cancelled, throwsA(isA<http.RequestAbortedException>()));
      leaderAbort.complete();
      await expectLater(leader, throwsA(isA<http.RequestAbortedException>()));
      await pumpEventQueue();
      expect(inner.count, 2, reason: 'one survivor sends the request again');
      gate.complete(reply('x'));
      for (final survivor in survivors) {
        expect(await (await survivor).stream.bytesToString(), 'x');
      }
    });
  });

  group('CircuitBreakerInterceptor', () {
    test('opens, tests, and closes', () {
      fakeAsync((async) {
        final states = <String>[];
        var isDown = true;
        final inner = FakeClient(
            (_, __) => isDown ? reply('x', status: 500) : reply('ok'));
        final client = chainClient(inner: inner, interceptors: [
          CircuitBreakerInterceptor(
            failureThreshold: 2,
            cooldown: const Duration(seconds: 10),
            onStateChanged: (server, state) =>
                states.add('$server ${state.name}'),
          ),
        ]);
        Object? result;
        void get([Uri? url]) {
          client.get(url ?? apiUrl).then<void>((r) => result = r.statusCode,
              onError: (Object e) => result = e);
          async.flushMicrotasks();
        }

        get();
        get();
        get();
        expect(result, isA<CircuitOpenException>());
        expect((result! as CircuitOpenException).retryAfter,
            const Duration(seconds: 10));
        expect(inner.count, 2);
        get(Uri.parse('https://other.test/'));
        expect(result, 500, reason: 'servers are independent');

        async.elapse(const Duration(seconds: 10));
        get();
        expect(result, 500, reason: 'the test request is sent');
        get();
        expect(result, isA<CircuitOpenException>());

        isDown = false;
        async.elapse(const Duration(seconds: 10));
        get();
        get();
        expect(result, 200);
        expect(states, [
          'api.test:443 open',
          'api.test:443 halfOpen',
          'api.test:443 open',
          'api.test:443 halfOpen',
          'api.test:443 closed',
        ]);
      });
    });

    test('ignores late outcomes, and replaces a cancelled test', () {
      fakeAsync((async) {
        final breaker = CircuitBreaker(
            failureThreshold: 1, cooldown: const Duration(seconds: 1));
        final late = breaker.tryAcquire()!;
        final later = breaker.tryAcquire()!;
        breaker.tryAcquire()!.fail();
        late.succeed();
        expect(breaker.state, CircuitState.open);
        async.elapse(const Duration(seconds: 1));
        final probe = breaker.tryAcquire()!;
        later.succeed();
        expect(breaker.state, CircuitState.halfOpen);
        expect(breaker.tryAcquire(), isNull);
        probe.release();
        breaker.tryAcquire()!.succeed();
        expect(breaker.state, CircuitState.closed);
      });
    });

    test('an open circuit is not retried, but is answered from the cache',
        () async {
      final inner = FakeClient((_, __) => reply('v1'));
      final client = standardClient(
        inner: inner,
        cache: CacheInterceptor(store: MemoryCacheStore()),
        circuitBreaker: CircuitBreakerInterceptor(failureThreshold: 1),
        retry: const RetryInterceptor(policy: noWait),
      );
      await client.get(apiUrl);
      inner.respond = (_, __) => throw http.ClientException('down');
      expect((await client.get(apiUrl)).body, 'v1');
      expect(inner.count, 4);
      expect((await client.get(apiUrl)).body, 'v1');
      expect(inner.count, 4);
    });
  });

  group('TimeoutInterceptor', () {
    test('cancels each attempt, and is retried', () {
      fakeAsync((async) {
        final inner =
            FakeClient((_, __) => Completer<http.StreamedResponse>().future);
        Object? error;
        standardClient(
          inner: inner,
          retry: const RetryInterceptor(policy: noWait),
          timeout: const TimeoutInterceptor(timeout: Duration(seconds: 5)),
        ).get(apiUrl).then<void>((_) {}, onError: (Object e) => error = e);
        async.elapse(const Duration(seconds: 14));
        expect(error, isNull);
        async.elapse(const Duration(seconds: 2));
        expect(error, isA<TimeoutException>());
        expect(inner.count, 3);
      });
    });

    test('covers a body that stalls', () {
      fakeAsync((async) {
        Object? error;
        standardClient(
          inner: FakeClient((_, __) =>
              http.StreamedResponse(StreamController<List<int>>().stream, 200)),
          timeout: const TimeoutInterceptor(timeout: Duration(seconds: 5)),
        ).get(apiUrl).then<void>((_) {}, onError: (Object e) => error = e);
        async.elapse(const Duration(seconds: 6));
        expect(error, isA<TimeoutException>());
      });
    });

    test('still lets the caller cancel', () async {
      final abort = Completer<void>();
      final pending = standardClient(
        inner: FakeClient((_, __) => Completer<http.StreamedResponse>().future),
        timeout: const TimeoutInterceptor(),
      ).send(http.AbortableRequest('GET', apiUrl, abortTrigger: abort.future));
      abort.complete();
      await expectLater(pending, throwsA(isA<http.RequestAbortedException>()));
    });
  });
}
