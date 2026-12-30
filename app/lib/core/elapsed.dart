/// Time since the first call. Never slower than the monotonic clock, so setting
/// the date back extends nothing. Also counts deep sleep, in which Android stops
/// that clock, by taking the wall clock's steps when they are larger.
Duration Function() elapsedWithSleep({
  Duration Function()? monotonic,
  DateTime Function() wall = DateTime.now,
}) {
  final watch = Stopwatch()..start();
  final read = monotonic ?? () => watch.elapsed;
  var lastMonotonic = read();
  var lastWall = wall();
  var total = Duration.zero;
  return () {
    final (m, w) = (read(), wall());
    final (step, wallStep) = (m - lastMonotonic, w.difference(lastWall));
    (lastMonotonic, lastWall) = (m, w);
    return total += wallStep > step ? wallStep : step;
  };
}
