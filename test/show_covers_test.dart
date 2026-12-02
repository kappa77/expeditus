import 'dart:io';

import 'package:expeditus/src/data/database.dart';
import 'package:expeditus/src/services/cover_cache.dart';
import 'package:expeditus/src/state/app_state.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory temp;
  late AppDatabase db;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('expeditus_show_covers_');
    db = AppDatabase(pathOverride: p.join(temp.path, 'test.sqlite'));
    await db.open();
  });

  tearDown(() async {
    await db.close();
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  Future<AppState> createState({CoverCache? coverCache}) async {
    final state = AppState(db, coverCache: coverCache);
    await state.init();
    // Let the unawaited initial feed refresh finish before the test (or the
    // next AppState) touches the temporary database.
    await Future<void>.delayed(const Duration(milliseconds: 50));
    addTearDown(state.dispose);
    return state;
  }

  test('le copertine sono accese di default', () async {
    final state = await createState();

    expect(state.showCovers, isTrue);
  });

  test('l interruttore viene salvato e ricaricato', () async {
    final state = await createState();

    await state.setShowCovers(false);

    expect((await db.getSettings())['showCovers'], '0');

    final reloaded = await createState();
    expect(reloaded.showCovers, isFalse);
  });

  test('lo stato espone la cache delle copertine', () async {
    final injected = CoverCache();
    addTearDown(injected.close);

    final state = await createState(coverCache: injected);

    expect(identical(state.coverCache, injected), isTrue);
  });
}
