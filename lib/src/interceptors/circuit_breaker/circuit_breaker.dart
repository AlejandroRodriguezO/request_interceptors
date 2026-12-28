import 'package:clock/clock.dart';

/// The state of a [CircuitBreaker].
enum CircuitState {
  /// Calls are allowed, and consecutive failures are counted.
  closed,

  /// Calls are rejected until the cooldown has passed.
  open,

  /// A single call is allowed, to test whether the problem is over.
  halfOpen,
}

/// Stops calls to something that keeps failing, until it recovers.
///
/// This class contains the logic of the pattern and knows nothing about HTTP.
/// Use `CircuitBreakerInterceptor` to protect requests.
///
/// ```dart
/// final permit = breaker.tryAcquire();
/// if (permit == null) return fallback;
/// try {
///   final result = await call();
///   permit.succeed();
///   return result;
/// } catch (_) {
///   permit.fail();
///   rethrow;
/// }
/// ```
final class CircuitBreaker {
  /// Creates a closed circuit breaker.
  ///
  /// The [failureThreshold] is the number of consecutive failures that opens
  /// it.
  ///
  /// The [cooldown] is how long it rejects calls before it allows one to test
  /// whether the problem is over.
  ///
  /// The [onStateChanged] callback receives every new state.
  CircuitBreaker({
    required this.failureThreshold,
    required this.cooldown,
    this.onStateChanged,
  })  : assert(failureThreshold > 0, 'failureThreshold must be positive'),
        assert(cooldown > Duration.zero, 'cooldown must be positive');

  /// The number of consecutive failures that opens the circuit breaker.
  final int failureThreshold;

  /// How long calls are rejected before one is allowed as a test.
  final Duration cooldown;

  /// Called with every new state.
  final void Function(CircuitState state)? onStateChanged;

  /// Measures the time since the breaker opened. Unlike the time of day, a
  /// stopwatch is not affected when the clock of the device is adjusted.
  final Stopwatch _sinceOpened = clock.stopwatch();

  CircuitState _state = CircuitState.closed;
  int _failures = 0;
  bool _isTesting = false;

  /// Incremented on every change of state, so that the outcome of a call that
  /// started in an earlier state is ignored.
  int _generation = 0;

  /// The current state.
  ///
  /// The change from [CircuitState.open] to [CircuitState.halfOpen] happens
  /// when a call is attempted after the cooldown, not when the cooldown ends.
  CircuitState get state => _state;

  /// The time left until a call is allowed as a test.
  ///
  /// This is [Duration.zero] unless the state is [CircuitState.open].
  Duration get remainingCooldown {
    if (_state != CircuitState.open) return Duration.zero;
    final remaining = cooldown - _sinceOpened.elapsed;
    return remaining.isNegative ? Duration.zero : remaining;
  }

  /// Returns permission to make a call, or `null` if the call is rejected.
  ///
  /// The caller must report the outcome of the call by calling exactly one
  /// method of the returned [CircuitPermit].
  CircuitPermit? tryAcquire() {
    if (_state == CircuitState.open && remainingCooldown == Duration.zero) {
      _changeState(CircuitState.halfOpen);
    }
    switch (_state) {
      case CircuitState.closed:
        return CircuitPermit._(this, _generation);
      case CircuitState.halfOpen when !_isTesting:
        _isTesting = true;
        return CircuitPermit._(this, _generation);
      case CircuitState.halfOpen:
      case CircuitState.open:
        return null;
    }
  }

  void _changeState(CircuitState state) {
    _state = state;
    _generation++;
    _failures = 0;
    _isTesting = false;
    if (state == CircuitState.open) {
      _sinceOpened
        ..reset()
        ..start();
    }
    onStateChanged?.call(state);
  }

  void _succeed() {
    _failures = 0;
    if (_state == CircuitState.halfOpen) _changeState(CircuitState.closed);
  }

  void _fail() {
    if (_state == CircuitState.halfOpen || ++_failures >= failureThreshold) {
      _changeState(CircuitState.open);
    }
  }
}

/// Permission to make one call through a [CircuitBreaker].
final class CircuitPermit {
  CircuitPermit._(this._breaker, this._generation);

  final CircuitBreaker _breaker;
  final int _generation;
  bool _isUsed = false;

  /// Reports that the call succeeded.
  void succeed() => _report(_breaker._succeed);

  /// Reports that the call failed.
  void fail() => _report(_breaker._fail);

  /// Reports that the call ended without showing whether the problem is over,
  /// for example because it was cancelled.
  void release() => _report(() => _breaker._isTesting = false);

  void _report(void Function() action) {
    if (_isUsed) return;
    _isUsed = true;
    if (_generation == _breaker._generation) action();
  }
}
