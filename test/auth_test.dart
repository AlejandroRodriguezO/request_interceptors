import 'dart:async';

import 'package:http/http.dart' as http;
import 'package:request_interceptors/request_interceptors.dart';
import 'package:test/test.dart';

import 'support.dart';

class FakeTokens implements TokenSource {
  FakeTokens(this.token, {this.onRefresh});

  String? token;
  Future<String?> Function()? onRefresh;
  int refreshes = 0;

  @override
  Future<String?> read() async => token;

  @override
  Future<String?> refresh(String rejectedToken) async {
    refreshes++;
    await Future<void>.delayed(const Duration(milliseconds: 5));
    return token = await (onRefresh?.call() ?? Future.value('new'));
  }
}

void main() {
  http.StreamedResponse requireNew(http.BaseRequest request, String _) =>
      request.headers['authorization'] == 'Bearer new'
          ? reply('ok')
          : reply('no', status: 401);

  InterceptedClient build(
    FakeTokens tokens,
    FakeClient inner, {
    void Function()? onSessionExpired,
    void Function(Object, StackTrace)? onRefreshError,
  }) =>
      chainClient(
        inner: inner,
        interceptors: [
          AuthInterceptor(
            tokenSource: tokens,
            hosts: {'API.test'},
            onSessionExpired: onSessionExpired,
            onRefreshError: onRefreshError,
          ),
        ],
      );

  test('refreshes once for concurrent rejections, and repeats all', () async {
    final tokens = FakeTokens('old');
    final inner = FakeClient(requireNew);
    final client = build(tokens, inner);
    final responses = await Future.wait([
      for (var i = 0; i < 6; i++)
        client.get(apiUrl.replace(queryParameters: {'id': '$i'})),
    ]);
    expect(responses.map((r) => r.body), everyElement('ok'));
    expect(tokens.refreshes, 1);
    expect(inner.count, 12);
  });

  test('refreshes credentials without replaying a write by default', () async {
    final tokens = FakeTokens('old');
    final inner = FakeClient(requireNew);
    final response = await build(tokens, inner).post(apiUrl, body: 'write');
    expect(response.statusCode, 401);
    expect(tokens.refreshes, 1);
    expect(inner.count, 1);
  });

  test('does not refresh if the token was replaced in the meantime', () async {
    final tokens = FakeTokens('old');
    final inner = FakeClient((request, body) {
      tokens.token = 'new';
      return requireNew(request, body);
    });
    expect((await build(tokens, inner).get(apiUrl)).body, 'ok');
    expect(tokens.refreshes, 0);
  });

  test('gives up after one repetition', () async {
    final tokens = FakeTokens('old');
    final inner = FakeClient((_, __) => reply('no', status: 401));
    expect((await build(tokens, inner).get(apiUrl)).statusCode, 401);
    expect(inner.count, 2);
  });

  test('sends the token only to the given hosts', () async {
    final inner = FakeClient((_, __) => reply('no', status: 401));
    final tokens = FakeTokens('old');
    await build(tokens, inner).get(Uri.parse('https://evil.test/'));
    expect(inner.requests.single.headers, isNot(contains('authorization')));
    expect(tokens.refreshes, 0);
  });

  test('keeps a header set by the caller', () async {
    final inner = FakeClient((_, __) => reply('ok'));
    await build(FakeTokens('old'), inner)
        .get(apiUrl, headers: {'AUTHORIZATION': 'Basic x'});
    expect(inner.requests.single.headers['authorization'], 'Basic x');
  });

  test('tells an expired session from a failed refresh', () async {
    var expired = 0;
    final errors = <Object>[];
    final tokens = FakeTokens('old', onRefresh: () async => null);
    final client = build(
      tokens,
      FakeClient(requireNew),
      onSessionExpired: () => expired++,
      onRefreshError: (error, _) => errors.add(error),
    );
    expect((await client.get(apiUrl)).statusCode, 401);
    expect((expired, errors.length), (1, 0));

    tokens
      ..token = 'old'
      ..onRefresh = () => Future.error(http.ClientException('offline'));
    expect((await client.get(apiUrl)).body, 'no');
    expect((expired, errors.length), (1, 1));

    tokens.onRefresh = null;
    expect((await client.get(apiUrl)).body, 'ok');
  });

  test('does not deadlock when refresh uses the same client', () async {
    final tokens = FakeTokens('old');
    late final InterceptedClient client;
    tokens.onRefresh = () async {
      final response = await client.post(apiUrl.resolve('/refresh'));
      return response.statusCode == 200 ? 'new' : null;
    };
    client = build(tokens, FakeClient(requireNew));
    final response =
        await client.get(apiUrl).timeout(const Duration(seconds: 2));
    expect(response.statusCode, 401);
  });

  test('refreshes but does not repeat a streamed request', () async {
    final tokens = FakeTokens('old');
    final inner = FakeClient(requireNew);
    final request = http.StreamedRequest('POST', apiUrl);
    request.sink.add([65]);
    unawaited(request.sink.close());
    expect((await build(tokens, inner).send(request)).statusCode, 401);
    expect((inner.count, tokens.refreshes, inner.bodies.single), (1, 1, 'A'));
  });

  test('refreshes after a GraphQL error with status code 200', () async {
    final tokens = FakeTokens('old');
    final inner = FakeClient(
      (request, _) => request.headers['authorization'] == 'Bearer new'
          ? reply({
              'data': {'a': 1}
            })
          : reply({
              'errors': [
                {
                  'extensions': {'code': 'UNAUTHENTICATED'}
                }
              ]
            }),
    );
    final client = build(tokens, inner);
    for (final query in ['{ a }', 'query Q { a }']) {
      tokens.token = 'old';
      expect((await graphql(client, query)).body, contains('data'));
    }
    expect(tokens.refreshes, 2);
  });

  test('recognizes the codes that a server uses', () async {
    final tokens = FakeTokens('old');
    final inner =
        FakeClient((request, _) => switch (request.headers['authorization']) {
              'Bearer new' => reply({
                  'data': {'a': 1}
                }),
              _ when request.method == 'GET' => reply('no', status: 419),
              _ => reply({
                  'errors': [
                    {
                      'extensions': {'code': 'invalid-jwt'}
                    }
                  ]
                }),
            });
    final client = chainClient(inner: inner, interceptors: [
      AuthInterceptor(
        tokenSource: tokens,
        hosts: {'api.test'},
        unauthenticatedStatusCodes: {401, 419},
        unauthenticatedErrorCodes: {'invalid-jwt'},
      ),
    ]);
    expect((await client.get(apiUrl)).statusCode, 200);
    tokens.token = 'old';
    expect((await graphql(client, '{ a }')).body, contains('data'));
    expect(tokens.refreshes, 2);
  });
}
