import 'package:flutter_test/flutter_test.dart';

import 'package:flight_vis/services/distress_upload_gate.dart';

void main() {
  test('raise upload block lasts at most 15 seconds (L-121)', () {
  DistressUploadGate.nowMsProvider = () => 1_000_000;
    DistressUploadGate.armRaiseUploadBlock(nowMs: 1_000_000);
    expect(DistressUploadGate.blocksFixUpload, isTrue);
    DistressUploadGate.nowMsProvider = () => 1_000_000 + 14_999;
    expect(DistressUploadGate.blocksFixUpload, isTrue);
    DistressUploadGate.nowMsProvider = () => 1_000_000 + 15_000;
    expect(DistressUploadGate.blocksFixUpload, isFalse);
    DistressUploadGate.clear();
  });
}