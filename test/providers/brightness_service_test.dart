/*
 * Foyer
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program. If not, see <https://www.gnu.org/licenses/>.
 */

import 'package:flauncher/providers/brightness_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  const channel = MethodChannel('me.efesser.flauncher/method');
  late List<MethodCall> calls;

  setUp(() {
    calls = [];
    TestWidgetsFlutterBinding.ensureInitialized();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'readSystemBrightness':
          return {'screen_brightness': 120, 'screen_brightness_mode': 1};
        case 'checkWriteSettingsPermission':
        case 'setSystemBrightness':
        case 'restoreSystemBrightness':
          return true;
      }
      return null;
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
  });

  int count(String method) => calls.where((c) => c.method == method).length;

  testWidgets('applies the current slot at start-up and not again on every tick', (tester) async {
    SharedPreferences.setMockInitialValues({'brightness_scheduler_enabled': true});
    final service = BrightnessService(await SharedPreferences.getInstance());
    await tester.pump();
    expect(count('setSystemBrightness'), 1);

    // Five scheduler ticks later the slot is the same: the user's own setting must stay.
    await tester.pump(const Duration(minutes: 5));
    expect(count('setSystemBrightness'), 1);

    service.dispose();
  });

  testWidgets('turning the scheduler off puts the original system brightness back', (tester) async {
    SharedPreferences.setMockInitialValues({'brightness_scheduler_enabled': true});
    final prefs = await SharedPreferences.getInstance();
    final service = BrightnessService(prefs);
    await tester.pump();
    expect(prefs.getString('brightness_original_system'), isNotNull);

    // ScreenBrightness has no mock handler here; run on the real event loop so its failure path completes.
    await tester.runAsync(() => service.setEnabled(false));

    final restore = calls.singleWhere((c) => c.method == 'restoreSystemBrightness');
    expect(restore.arguments['values'], {'screen_brightness': 120, 'screen_brightness_mode': 1});
    expect(prefs.getString('brightness_original_system'), isNull);
    service.dispose();
  });

  testWidgets('the original brightness is saved once, not overwritten by a scheduled value', (tester) async {
    SharedPreferences.setMockInitialValues({'brightness_scheduler_enabled': true});
    final service = BrightnessService(await SharedPreferences.getInstance());
    await tester.pump();

    await service.applyCurrentSlotBrightness();
    await service.applyCurrentSlotBrightness();

    expect(count('readSystemBrightness'), 1);
    service.dispose();
  });
}
