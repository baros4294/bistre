import 'package:flutter_driver/flutter_driver.dart' as driver;
import 'package:integration_test/integration_test_driver.dart';

/// Host side of `flutter drive --profile`: prints the benchmark's `reportData` and writes the
/// UI frame-jank trace timeline (`build/ui_frame_jank_trace.timeline.json` plus its summary),
/// including when a budget assertion fails.
Future<void> main() => integrationDriver(
  writeResponseOnFailure: true,
  responseDataCallback: (Map<String, dynamic>? data) async {
    final timeline = data?['timeline'];
    if (timeline is Map<String, dynamic>) {
      final summary = driver.TimelineSummary.summarize(
        driver.Timeline.fromJson(timeline),
      );
      await summary.writeTimelineToFile('ui_frame_jank_trace');
    }
    await writeResponseData(data);
  },
);
