import 'shards/shard_1_test.dart' show shard1Suites;
import 'shards/shard_2_test.dart' show shard2Suites;
import 'shards/shard_3_test.dart' show shard3Suites;
import 'shards/shard_4_test.dart' show shard4Suites;
import 'shards/shard_harness.dart';

/// Single-isolate entrypoint reusing the canonical 4-shard Flutter suite lists.
/// Parallel execution (`just test-flutter`) runs `test/shards/` across 4 isolates;
/// each `*_test.dart` suite stays independently runnable via `flutter test test/<suite>_test.dart`.
void main() {
  runShard(const <ShardSuite>[
    ...shard1Suites,
    ...shard2Suites,
    ...shard3Suites,
    ...shard4Suites,
  ]);
}
