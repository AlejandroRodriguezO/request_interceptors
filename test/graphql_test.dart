import 'dart:convert';
import 'dart:typed_data';

import 'package:request_interceptors/request_interceptors.dart';
import 'package:request_interceptors/src/core/graphql_document.dart';
import 'package:request_interceptors/src/core/message_inspection.dart';
import 'package:test/test.dart';

import 'support.dart';

void main() {
  group('parseGraphQLOperations', () {
    List<String>? parse(String document) => parseGraphQLOperations(document)
        ?.map((o) => '${o.type.name}:${o.name}')
        .toList();

    test('recognizes every way to write an operation', () {
      expect(parse('{ a }'), ['query:null']);
      expect(parse('query { a }'), ['query:null']);
      expect(parse('query A { a }'), ['query:A']);
      expect(parse('mutation B(\$x: Int!) @d { b(x: \$x) { id } }'),
          ['mutation:B']);
      expect(parse('subscription { c }'), ['subscription:null']);
    });

    test('is not misled by comments, strings, and input objects', () {
      expect(parse('# mutation X { a }\nquery A { a }'), ['query:A']);
      expect(
          parse(r'query A { a(s: "} mutation B { \" ") { x } }'), ['query:A']);
      expect(
          parse('query A { a(s: """} " mutation { \\""" """) }'), ['query:A']);
      expect(
          parse('query A(\$i: I = {a: {b: 1}}) { a(i: {c: 2}) }'), ['query:A']);
    });

    test('skips fragments, even ones named after keywords', () {
      expect(parse('fragment mutation on T { a } query A { ...mutation }'),
          ['query:A']);
    });

    test('finds a mutation after a query', () {
      expect(
          parse('query A { a } mutation B { b }'), ['query:A', 'mutation:B']);
    });

    test('rejects anything else', () {
      for (final text in [
        '',
        'shoes',
        'query',
        'query A { a',
        'type T { a: B }',
        '}',
        ')'
      ]) {
        expect(parse(text), isNull, reason: text);
      }
    });
  });

  group('message inspection', () {
    InterceptedRequest post(Object? body) => request(
          method: 'POST',
          url: graphqlUrl,
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode(body),
        );

    InterceptedResponse response(Object? body, {int status = 200}) =>
        InterceptedResponse.bytes(
          statusCode: status,
          bodyBytes: Uint8List.fromList(
            utf8.encode(body is String ? body : jsonEncode(body)),
          ),
        );

    bool succeeds(InterceptedRequest request, Object? body) =>
        isSuccess(request, response(body));

    bool isRejected(InterceptedRequest request, Object? body,
            {int status = 200}) =>
        isUnauthenticated(
          request,
          response(body, status: status),
          statusCodes: const {401},
          errorCodes: const {'UNAUTHENTICATED'},
        );

    test('classifies operations', () {
      expect(post({'query': '{ a }'}).semantics, RequestSemantics.safe);
      expect(
          post({'query': 'mutation { a }'}).semantics, RequestSemantics.unsafe);
      expect(post({'query': 'subscription { a }'}).semantics,
          RequestSemantics.unsafe);
    });

    test('honors operationName', () {
      const query = 'query A { a } mutation B { b }';
      expect(post({'query': query, 'operationName': 'A'}).semantics,
          RequestSemantics.safe);
      expect(post({'query': query, 'operationName': 'B'}).semantics,
          RequestSemantics.unsafe);
      expect(post({'query': query}).semantics, RequestSemantics.unsafe);
      expect(post({'query': 'query A { a }'}).operationName, 'A');
    });

    test('treats a batch as safe only if every operation is a query', () {
      expect(
          post([
            {'query': '{ a }'},
            {'query': '{ b }'}
          ]).semantics,
          RequestSemantics.safe);
      expect(
          post([
            {'query': '{ a }'},
            {'query': 'mutation { b }'}
          ]).semantics,
          RequestSemantics.unsafe);
    });

    test('treats a persisted operation of unknown type as unsafe', () {
      final persisted = {
        'operationName': 'A',
        'extensions': {
          'persistedQuery': {'version': 1, 'sha256Hash': 'x'}
        },
      };
      expect(post(persisted).semantics, RequestSemantics.unsafe);
      expect(isGraphQL(post(persisted)), isTrue);
    });

    test('recognizes a mutation sent with GET', () {
      InterceptedRequest get(String query) => request(
            url: graphqlUrl.replace(queryParameters: {'query': query}),
          );
      expect(get('{ a }').semantics, RequestSemantics.safe);
      expect(get('mutation { a }').semantics, RequestSemantics.unsafe);
      expect(get('shoes').semantics, RequestSemantics.safe);
    });

    test('leaves REST requests alone', () {
      final search = post({'query': 'shoes'});
      expect(search.semantics, RequestSemantics.unsafe);
      expect(isGraphQL(search), isFalse);
      expect(succeeds(search, 'anything'), isTrue);
      expect(request().semantics, RequestSemantics.safe);
    });

    test('interprets responses', () {
      final query = post({'query': '{ a }'});
      Object error(String code) => {
            'data': {'a': null},
            'errors': [
              {
                'message': 'x',
                'extensions': {'code': code}
              }
            ],
          };
      expect(
          succeeds(query, {
            'data': {'a': 1}
          }),
          isTrue);
      expect(succeeds(query, error('OTHER')), isFalse);
      expect(succeeds(query, '<html>'), isFalse);
      expect(
          isRejected(query, {
            'data': {'a': 1}
          }),
          isFalse);
      expect(isRejected(query, error('OTHER')), isFalse);
      expect(isRejected(query, error('UNAUTHENTICATED')), isTrue);
      expect(isRejected(query, '<html>', status: 401), isTrue);
      expect(isRejected(query, '<html>'), isFalse);
    });

    test('does not repeat a mutation that was partly executed', () {
      final mutation = post({'query': 'mutation { a b }'});
      Object result(Object? a) => {
            'data': {'a': a, 'b': null},
            'errors': [
              {
                'extensions': {'code': 'UNAUTHENTICATED'}
              }
            ],
          };
      expect(isRejected(mutation, result(1)), isFalse);
      expect(isRejected(mutation, result(null)), isTrue);
    });
  });
}
