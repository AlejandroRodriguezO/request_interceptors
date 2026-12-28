/// Whether [error] is a failed connection reported by the platform.
///
/// Platforms without `dart:io` do not have such errors.
bool isPlatformConnectionFailure(Object error) => false;
