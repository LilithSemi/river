@Timeout(Duration(minutes: 60))
library;

import 'package:river/river.dart' show RiverPipelineStages;
import 'package:test/test.dart';

import 'ssaia_harbor_cases.dart';

void main() => harborCases(RiverPipelineStages.single);
