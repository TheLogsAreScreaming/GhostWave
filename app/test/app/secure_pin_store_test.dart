// Clearing saved PINs (as restoring a backup does) must leave the other
// secrets in the same secure storage alone.
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghostwave_app/src/app/providers.dart';
import 'package:ghostwave_app/src/app/sarneg_controller.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('clearing PINs keeps the SARNEG code words', () async {
    FlutterSecureStorage.setMockInitialValues({});
    const pins = SecurePinStore();
    const sarneg = SecureSarnegStore();
    await pins.write('AA:BB:CC:DD:EE:01', '123456');
    await pins.write('AA:BB:CC:DD:EE:02', '654321');
    await sarneg.write('{"words":["BLACKHORSE"]}');

    await pins.clear();

    expect(await pins.read('AA:BB:CC:DD:EE:01'), isNull);
    expect(await pins.read('AA:BB:CC:DD:EE:02'), isNull);
    expect(await sarneg.read(), '{"words":["BLACKHORSE"]}');
  });

  test('clearing with nothing saved is harmless', () async {
    FlutterSecureStorage.setMockInitialValues({'other': 'kept'});
    await const SecurePinStore().clear();
    expect(await const FlutterSecureStorage().read(key: 'other'), 'kept');
  });
}
