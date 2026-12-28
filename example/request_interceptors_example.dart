import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:gql/language.dart';
import 'package:gql_exec/gql_exec.dart';
import 'package:gql_http_link/gql_http_link.dart';
import 'package:gql_link/gql_link.dart';
import 'package:hive/hive.dart';
import 'package:request_interceptors/dio.dart';
import 'package:request_interceptors/graphql.dart';

/// Run with `dart run example/request_interceptors_example.dart`.
Future<void> main() async {
  final directory = await Directory.systemTemp.createTemp('request_cache_demo');
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final baseUrl = 'http://${server.address.host}:${server.port}';
  var restCalls = 0;
  var graphqlCalls = 0;

  server.listen((request) async {
    await request.drain<void>();
    final response = request.response;
    response.headers.contentType = ContentType.json;

    switch ((request.method, request.uri.path)) {
      case ('GET', '/countries/CO'):
        restCalls++;
        if (restCalls == 1) {
          response.statusCode = HttpStatus.serviceUnavailable;
          response.write(jsonEncode({'error': 'Temporary outage'}));
        } else {
          response.write(jsonEncode({'name': 'Colombia'}));
        }
      case ('POST', '/graphql'):
        graphqlCalls++;
        response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
        response.write(jsonEncode({
          'data': {
            'country': {'name': 'Colombia'},
          },
        }));
      default:
        response.statusCode = HttpStatus.notFound;
    }

    await response.close();
  });

  final cache = CacheInterceptor(
    store: HiveCacheStore(path: directory.path),
    policy: const CachePolicy.cacheFirst(),
  );
  final dio = Dio(BaseOptions(baseUrl: baseUrl))
    ..addInterceptors([
      cache,
      DeduplicationInterceptor(),
      const RetryInterceptor(policy: RetryPolicy(baseDelay: Duration.zero)),
      const TimeoutInterceptor(),
    ]);

  final graphqlUrl = '$baseUrl/graphql';
  final link = Link.from([
    InterceptorLink(
      graphqlUrl,
      interceptors: [
        cache,
        const TimeoutInterceptor(),
      ],
    ),
    HttpLink(graphqlUrl, httpClient: InterceptorLinkHttpClient()),
  ]);

  try {
    // Both callers share the first attempt and the retry after HTTP 503.
    final countries = await Future.wait([
      for (var i = 0; i < 2; i++)
        dio.get<Map<String, Object?>>('/countries/CO'),
    ]);
    final cachedCountry = await dio.get<Map<String, Object?>>('/countries/CO');
    print(
        'Dio returned ${countries.map((response) => response.data).toList()}');
    print('Dio cache status: '
        '${cachedCountry.headers.value(CacheInterceptor.statusHeader)}');
    print('Dio requests received by the server: $restCalls');

    final query = Request(
      operation: Operation(
        document: parseString(r'''
          query Country($code: ID!) {
            country(code: $code) { name }
          }
        '''),
      ),
      variables: const {'code': 'CO'},
    );
    final first = await link.request(query).first;
    // The app policy caches this POST query despite the response's no-store.
    final cached = await link.request(query).first;
    print('GraphQL returned ${first.data} and ${cached.data}');
    print('GraphQL requests received by the server: $graphqlCalls');

    // Close the boxes and stop the server to verify that both clients can
    // reopen the same Hive cache and read the persisted responses offline.
    await Hive.close();
    await server.close(force: true);
    final offlineRest = await dio.get<Map<String, Object?>>('/countries/CO');
    final offlineGraph = await link.request(query).first;
    print('Dio offline from Hive: ${offlineRest.data}');
    print('GraphQL offline from Hive: ${offlineGraph.data}');
  } finally {
    dio.close();
    await link.dispose();
    await server.close(force: true);
    await Hive.close();
    await directory.delete(recursive: true);
  }
}
