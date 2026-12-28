import 'package:http/http.dart' as http;
import 'package:request_interceptors/request_interceptors.dart';
import 'package:test/test.dart';

import 'support.dart';

void main() {
  test('never logs secrets', () async {
    final messages = <String>[];
    final client = standardClient(
      logging: [
        LoggingInterceptor(log: messages.add, detail: LogDetail.bodies),
        CurlInterceptor(log: messages.add),
      ],
      inner: FakeClient((_, __) => reply({
            'data': {
              'login': {'accessToken': 's3cret', 'name': 'visible'}
            }
          }, headers: {
            'Set-Cookie': 's3cret'
          })),
    );
    await client.post(
      Uri.parse('https://s3cret:s3cret@api.test/x?api_key=s3cret&page=2'),
      headers: {'AUTHORIZATION': 's3cret'},
      body: {'pass%77ord': 'x', 'password': 's3cret', 'user': "o'neil"},
    );
    await graphql(client, r'mutation Login($i: I) { login(i: $i) }',
        variables: {
          'i': {'Password': 's3cret'}
        });
    final log = messages.join('\n');
    expect(log, isNot(contains('s3cret')));
    expect(
        log,
        allOf(contains('page=2'), contains('visible'), contains('(Login)'),
            contains('<-- 200 POST')));
  });

  test('describes errors without the address', () async {
    final messages = <String>[];
    final client = chainClient(
      interceptors: [LoggingInterceptor(log: messages.add)],
      inner: FakeClient(
          (request, _) => throw http.ClientException('s3cret', request.url)),
    );
    await expectLater(client.get(apiUrl.replace(query: 'token=s3cret')),
        throwsA(isA<http.ClientException>()));
    expect(messages.last, contains('ClientException'));
    expect(messages.join(), isNot(contains('s3cret')));
  });

  test('a failing logger does not affect the request', () async {
    final client = chainClient(
      interceptors: [
        LoggingInterceptor(log: (_) => throw StateError('x')),
        CurlInterceptor(log: (_) => throw StateError('x')),
      ],
      inner: FakeClient((_, __) => reply('ok')),
    );
    expect((await client.get(apiUrl)).body, 'ok');
  });

  test('omits free text, fragments and curl bodies by default', () async {
    final messages = <String>[];
    final client = chainClient(
      interceptors: [
        CurlInterceptor(log: messages.add),
        LoggingInterceptor(log: messages.add, detail: LogDetail.bodies),
      ],
      inner: FakeClient((_, __) =>
          reply('private text', headers: {'content-type': 'text/plain'})),
    );
    await client.post(apiUrl.replace(fragment: 'secret-fragment'),
        body: 'private request');
    expect(messages.join(), isNot(contains('private')));
    expect(messages.join(), isNot(contains('secret-fragment')));
    expect(messages.join(), isNot(contains('--data-raw')));
  });

  test('quotes curl commands for the shell', () async {
    final messages = <String>[];
    final client = chainClient(
      interceptors: [
        CurlInterceptor(
            log: messages.add,
            includeBody: true,
            redactor: const Redactor(allowTextBodies: true)),
      ],
      inner: FakeClient((_, __) => reply('ok')),
    );
    await client.post(apiUrl, body: "it's");
    expect(messages.single, contains(r"--data-raw 'it'\''s'"));
  });
}
