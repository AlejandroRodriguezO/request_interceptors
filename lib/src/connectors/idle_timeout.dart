import 'dart:async';

/// Returns a stream like [source] that fails if no data arrives for [limit].
///
/// The error is created by [onTimeout]. It ends the stream, and cancels the
/// subscription to [source]. No time passes while the stream is paused.
Stream<T> withIdleTimeout<T>(
  Stream<T> source,
  Duration limit,
  Object Function() onTimeout,
) {
  late final StreamController<T> controller;
  StreamSubscription<T>? subscription;
  Timer? timer;

  void restart() {
    timer?.cancel();
    timer = Timer(limit, () {
      subscription?.cancel().ignore();
      controller
        ..addError(onTimeout())
        ..close().ignore();
    });
  }

  controller = StreamController<T>(
    sync: true,
    onListen: () {
      restart();
      subscription = source.listen(
        (data) {
          restart();
          controller.add(data);
        },
        onError: controller.addError,
        onDone: () {
          timer?.cancel();
          controller.close().ignore();
        },
      );
    },
    onPause: () {
      timer?.cancel();
      subscription?.pause();
    },
    onResume: () {
      restart();
      subscription?.resume();
    },
    onCancel: () {
      timer?.cancel();
      return subscription?.cancel();
    },
  );
  return controller.stream;
}
