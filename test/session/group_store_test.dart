import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/ble/ephemeral_id.dart';
import 'package:offline_location/session/group.dart';
import 'package:offline_location/session/group_store.dart';

MemberId _m(int n) => MemberId(n.toRadixString(16).padLeft(16, '0'));

Group _group(int seed, {String name = 'the pub'}) => Group(
      key: SessionKey(Uint8List.fromList(List.generate(32, (i) => i + seed))),
      self: _m(1),
      createdAt: DateTime.utc(2026, 8, 30),
      name: name,
      members: {_m(1): GroupMember(id: _m(1), name: 'me')},
    );

void main() {
  late Directory temp;
  late GroupStore store;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('groups');
    store = GroupStore(directory: () async => temp.path);
  });

  tearDown(() async {
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  test('an install with no groups loads an empty, growable list', () async {
    final groups = await store.load();
    expect(groups, isEmpty);
    // The mutators read through this and edit what comes back, so a const []
    // would turn making your first group into a runtime error.
    expect(() => groups.add(_group(0)), returnsNormally);
  });

  test('a group survives being written and read back', () async {
    final g = _group(0).invite(_m(2), name: 'bob');
    await store.save(g);

    final back = await store.load();
    expect(back, hasLength(1));
    expect(back.single.id, g.id);
    expect(back.single.others.map((m) => m.name), ['bob']);
  });

  /// A group whose membership changed is the same group, identified by the same
  /// key. Landing it beside its former self would leave two rosters for one
  /// group, converging separately.
  test('saving a changed group replaces it rather than duplicating it', () async {
    await store.save(_group(0));
    await store.save(_group(0).invite(_m(2), name: 'bob'));

    final back = await store.load();
    expect(back, hasLength(1));
    expect(back.single.others.map((m) => m.name), ['bob']);
  });

  test('two different groups both survive', () async {
    await store.save(_group(0, name: 'flatmates'));
    await store.save(_group(50, name: 'festival'));

    final back = await store.load();
    expect(back.map((g) => g.name), containsAll(['flatmates', 'festival']));
  });

  test('forgetting one group leaves the others', () async {
    await store.save(_group(0, name: 'flatmates'));
    final festival = _group(50, name: 'festival');
    await store.save(festival);

    await store.forget(festival.id);
    final back = await store.load();
    expect(back.map((g) => g.name), ['flatmates']);
  });

  test('forgetting the last group removes the file, keys and all', () async {
    final g = _group(0);
    await store.save(g);
    final file = File('${temp.path}${Platform.pathSeparator}${GroupStore.fileName}');
    expect(await file.exists(), isTrue);

    await store.forget(g.id);
    expect(await file.exists(), isFalse);
  });

  test('one unreadable group costs that group and not the list', () async {
    await store.save(_group(0, name: 'flatmates'));

    final file =
        File('${temp.path}${Platform.pathSeparator}${GroupStore.fileName}');
    final json = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
    (json['groups'] as List<dynamic>).add({'nonsense': true});
    await file.writeAsString(jsonEncode(json));

    final back = await store.load();
    expect(back.map((g) => g.name), ['flatmates']);
  });

  test('a file that is not JSON at all is scrubbed rather than thrown on',
      () async {
    final file =
        File('${temp.path}${Platform.pathSeparator}${GroupStore.fileName}');
    await file.writeAsString('not json');

    expect(await store.load(), isEmpty);
    expect(await file.exists(), isFalse);
  });

  /// Removing one group of two rewrites the file shorter. Without the
  /// overwrite, the tail of the old file — holding the key just deleted — stays
  /// on disk behind the new content.
  test('a forgotten key is not left in the tail of the file', () async {
    final flatmates = _group(0, name: 'flatmates');
    final festival = _group(50, name: 'festival');
    await store.save(flatmates);
    await store.save(festival);

    await store.forget(festival.id);

    final file =
        File('${temp.path}${Platform.pathSeparator}${GroupStore.fileName}');
    expect(await file.readAsString(), isNot(contains(festival.key.toBase64())));
  });
}
