/// Connects the interceptors of this package to Dio.
///
/// Use `addInterceptor` or `addInterceptors` on a Dio client.
///
/// Dio has a class called `Interceptor` too. To write your own interceptor in a
/// file that uses both packages, hide the one of Dio:
///
/// ```dart
/// import 'package:dio/dio.dart' hide Interceptor;
/// import 'package:request_interceptors/dio.dart';
/// ```
library;

export 'request_interceptors.dart';
export 'src/connectors/dio_extensions.dart';
