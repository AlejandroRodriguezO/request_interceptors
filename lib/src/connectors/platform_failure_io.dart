import 'dart:io';

/// Whether [error] is a failed connection reported by the platform.
bool isPlatformConnectionFailure(Object error) =>
    error is SocketException || error is HttpException;
