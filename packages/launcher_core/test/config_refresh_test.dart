import 'dart:convert';
import 'dart:io';

import 'package:launcher_core/launcher_core.dart';
import 'package:test/test.dart';

void main() {
  late Directory temp;
  late BindingStore store;
  late String statePath;
  late List<(String, Set<String>)> pruned;

  setUp(() async {
    temp = Directory.systemTemp.createTempSync('config-refresh-test');
    store = await BindingStore.load('${temp.path}/bindings.json');
    statePath = '${temp.path}/config_refresh_state.json';
    pruned = [];
  });

  tearDown(() {
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  Future<ConfigRefresher> newRefresher() => ConfigRefresher.load(
    store,
    statePath,
    prunePreferences: (projectId, removed) async {
      pruned.add((projectId, removed));
    },
  );

  String writeManifest(
    String dirName,
    Map<String, Object?> content, {
    String projectDir = 'proj',
  }) {
    final dir = Directory('${temp.path}/$projectDir')..createSync();
    final file = File('${dir.path}/$kManifestFileName');
    file.writeAsStringSync(const JsonEncoder.withIndent('  ').convert(content));
    return file.path;
  }

  Map<String, Object?> manifest({
    String id = 'proj-a',
    String name = '项目 A',
    List<Map<String, String>> services = const [
      {'id': 'svc-1', 'name': '服务一'},
      {'id': 'svc-2', 'name': '服务二'},
    ],
  }) => {
    'schemaVersion': 1,
    'project': {'id': id, 'name': name},
    'services': services,
    'integration': {'type': 'sdk'},
  };

  Future<ProjectBinding> bind(String path) => store.associate(path);

  group('valid refresh', () {
    test('applies added/removed/name diffs and preserves boundAt', () async {
      final path = writeManifest('v1', manifest());
      final binding = await bind(path);
      final refresher = await newRefresher();

      writeManifest(
        'v2',
        manifest(
          name: '项目 A2',
          services: [
            {'id': 'svc-2', 'name': '服务二'},
            {'id': 'svc-3', 'name': '服务三'},
          ],
        ),
      );
      final result = await refresher.refresh('proj-a');

      expect(result, isA<RefreshApplied>());
      final applied = result as RefreshApplied;
      expect(applied.added.map((s) => s.id), ['svc-3']);
      expect(applied.removed.map((s) => s.id), ['svc-1']);
      expect(applied.nameChanged, isTrue);

      final updated = store.byProjectId('proj-a')!;
      expect(updated.name, '项目 A2');
      expect(updated.services.map((s) => s.id), ['svc-2', 'svc-3']);
      expect(updated.boundAt, binding.boundAt);

      // Persisted: a fresh store instance sees the same record.
      final reloaded = await BindingStore.load('${temp.path}/bindings.json');
      expect(reloaded.byProjectId('proj-a')!.name, '项目 A2');
    });

    test('is idempotent: second refresh reports unchanged', () async {
      final path = writeManifest('v1', manifest());
      await bind(path);
      final refresher = await newRefresher();

      writeManifest('v2', manifest(name: '新名字'));
      expect(await refresher.refresh('proj-a'), isA<RefreshApplied>());
      expect(await refresher.refresh('proj-a'), isA<RefreshUnchanged>());
    });

    test('removed services are pruned and retained read-only; re-adding restores them', () async {
      final path = writeManifest('v1', manifest());
      await bind(path);
      final refresher = await newRefresher();

      writeManifest(
        'v2',
        manifest(
          services: [
            {'id': 'svc-2', 'name': '服务二'},
          ],
        ),
      );
      await refresher.refresh('proj-a');

      expect(pruned, hasLength(1));
      expect(pruned.single.$1, 'proj-a');
      expect(pruned.single.$2, {'svc-1'});

      final retained = refresher.retainedServices('proj-a');
      expect(retained.single.id, 'svc-1');
      expect(retained.single.name, '服务一');

      // Re-adding the declaration clears the read-only leftover.
      writeManifest('v3', manifest());
      await refresher.refresh('proj-a');
      expect(refresher.retainedServices('proj-a'), isEmpty);
    });

    test(
      'pure metadata: no state-dependent side effects on unknown services',
      () async {
        // A service whose state is UNKNOWN at refresh time must not trigger
        // anything beyond store/prefs bookkeeping. ConfigRefresher holds no
        // operations/registry references, so the only observable effects are
        // the store record and the prune hook.
        final path = writeManifest('v1', manifest());
        await bind(path);
        final refresher = await newRefresher();

        writeManifest('v2', manifest(name: '改名'));
        await refresher.refresh('proj-a');

        expect(pruned, isEmpty); // nothing removed → no pruning
        expect(store.byProjectId('proj-a')!.name, '改名');
        expect(File(statePath).existsSync(), isFalse); // no invalid/retained
      },
    );
  });

  group('invalid or missing manifest', () {
    test(
      'deleted manifest keeps the binding with a typed reason, no prune',
      () async {
        final path = writeManifest('v1', manifest());
        await bind(path);
        final refresher = await newRefresher();

        File(path).deleteSync();
        final result = await refresher.refresh('proj-a');

        expect(result, isA<RefreshInvalid>());
        expect((result as RefreshInvalid).reason, ManifestRejection.unreadable);
        // Binding KEPT, last valid display intact, preferences untouched.
        expect(store.byProjectId('proj-a'), isNotNull);
        expect(store.byProjectId('proj-a')!.services, hasLength(2));
        expect(pruned, isEmpty);
        expect(
          refresher.invalidReason('proj-a')!.reason,
          ManifestRejection.unreadable,
        );

        // The flag survives a reload (UI can show it after a restart).
        final again = await newRefresher();
        expect(
          again.invalidReason('proj-a')!.reason,
          ManifestRejection.unreadable,
        );

        // Fixing the file restores start eligibility — and nothing implicit.
        writeManifest('v3', manifest());
        final fixed = await again.refresh('proj-a');
        expect(fixed, isA<RefreshUnchanged>());
        expect(again.invalidReason('proj-a'), isNull);
      },
    );

    test('invalid JSON / unknown version keep binding and services', () async {
      final path = writeManifest('v1', manifest());
      await bind(path);
      final refresher = await newRefresher();

      File(path).writeAsStringSync('{not json');
      var result = await refresher.refresh('proj-a');
      expect((result as RefreshInvalid).reason, ManifestRejection.invalidJson);

      writeManifest('v2', {'schemaVersion': 99});
      result = await refresher.refresh('proj-a') as RefreshInvalid;
      expect(result.reason, ManifestRejection.unknownVersion);

      expect(store.byProjectId('proj-a')!.services.map((s) => s.id), [
        'svc-1',
        'svc-2',
      ]);
      expect(pruned, isEmpty);
      expect(refresher.retainedServices('proj-a'), isEmpty);
    });

    test(
      'duplicate service ids are rejected without touching the binding',
      () async {
        final path = writeManifest('v1', manifest());
        await bind(path);
        final refresher = await newRefresher();

        writeManifest(
          'v2',
          manifest(
            services: [
              {'id': 'dup', 'name': 'one'},
              {'id': 'dup', 'name': 'two'},
            ],
          ),
        );
        final result = await refresher.refresh('proj-a');
        expect(
          (result as RefreshInvalid).reason,
          ManifestRejection.duplicateServiceId,
        );
        expect(store.byProjectId('proj-a')!.services, hasLength(2));
      },
    );
  });

  group('identity drift', () {
    test(
      'a different identity at the bound path is surfaced, never applied',
      () async {
        final path = writeManifest('v1', manifest());
        await bind(path);
        final refresher = await newRefresher();

        writeManifest('v2', manifest(id: 'someone-else'));
        final result = await refresher.refresh('proj-a');

        expect(result, isA<RefreshIdentityMismatch>());
        expect(
          (result as RefreshIdentityMismatch).declaredProjectId,
          'someone-else',
        );
        expect(store.byProjectId('proj-a'), isNotNull);
        expect(store.byProjectId('someone-else'), isNull);
        expect(pruned, isEmpty);
      },
    );
  });

  group('purge', () {
    test(
      'clears invalid and retained state for the project, persisted',
      () async {
        final path = writeManifest('v1', manifest());
        await bind(path);
        final other = writeManifest(
          'o1',
          manifest(id: 'proj-b', name: '项目 B'),
          projectDir: 'proj-b',
        );
        await bind(other);
        final refresher = await newRefresher();

        // Seed retained: svc-1 declaration disappears.
        writeManifest(
          'v2',
          manifest(
            services: [
              {'id': 'svc-2', 'name': '服务二'},
            ],
          ),
        );
        await refresher.refresh('proj-a');
        // Seed invalid: the manifest becomes unreadable.
        File(path).deleteSync();
        await refresher.refresh('proj-a');
        // Seed invalid for the other project too.
        File(other).deleteSync();
        await refresher.refresh('proj-b');

        expect(refresher.invalidReason('proj-a'), isNotNull);
        expect(refresher.retainedServices('proj-a'), hasLength(1));

        await refresher.purge('proj-a');

        expect(refresher.invalidReason('proj-a'), isNull);
        expect(refresher.retainedServices('proj-a'), isEmpty);
        // Other projects are untouched.
        expect(refresher.invalidReason('proj-b'), isNotNull);

        // Persisted: a fresh refresher no longer sees the purged state.
        final again = await newRefresher();
        expect(again.invalidReason('proj-a'), isNull);
        expect(again.retainedServices('proj-a'), isEmpty);
        expect(again.invalidReason('proj-b'), isNotNull);
      },
    );

    test('purging a project without state is a no-op', () async {
      final path = writeManifest('v1', manifest());
      await bind(path);
      final refresher = await newRefresher();

      await refresher.purge('proj-a');
      await refresher.purge('ghost');

      expect(File(statePath).existsSync(), isFalse);
      expect(store.byProjectId('proj-a'), isNotNull);
    });
  });

  group('removeRetained', () {
    test('drops one retained record and keeps the rest, persisted', () async {
      final path = writeManifest('v1', manifest());
      await bind(path);
      final refresher = await newRefresher();

      writeManifest('v2', manifest(services: const []));
      await refresher.refresh('proj-a');
      expect(refresher.retainedServices('proj-a'), hasLength(2));

      await refresher.removeRetained('proj-a', 'svc-1');

      final retained = refresher.retainedServices('proj-a');
      expect(retained.single.id, 'svc-2');

      // Persisted: a fresh refresher sees the same remaining record.
      final again = await newRefresher();
      expect(again.retainedServices('proj-a').single.id, 'svc-2');
    });

    test('removing an unknown retained record is a no-op', () async {
      final path = writeManifest('v1', manifest());
      await bind(path);
      final refresher = await newRefresher();

      writeManifest('v2', manifest(services: const []));
      await refresher.refresh('proj-a');

      await refresher.removeRetained('proj-a', 'ghost');
      await refresher.removeRetained('ghost', 'svc-1');

      expect(refresher.retainedServices('proj-a'), hasLength(2));
    });
  });

  group('clearRetained', () {
    test('clears only this project history; keeps binding, live services and other projects', () async {
      final pathA = writeManifest('a1', manifest());
      await bind(pathA);
      final pathB = writeManifest(
        'b1',
        manifest(id: 'proj-b', name: '项目 B'),
        projectDir: 'proj-b',
      );
      await bind(pathB);
      final refresher = await newRefresher();

      writeManifest(
        'a2',
        manifest(
          services: [
            {'id': 'svc-2', 'name': '服务二'},
          ],
        ),
      );
      await refresher.refresh('proj-a');
      writeManifest(
        'b2',
        manifest(
          id: 'proj-b',
          name: '项目 B',
          services: [
            {'id': 'svc-2', 'name': '服务二'},
          ],
        ),
        projectDir: 'proj-b',
      );
      await refresher.refresh('proj-b');
      expect(pruned.map((entry) => entry.$1), ['proj-a', 'proj-b']);
      final pruneCallsBeforeClear = pruned.length;

      final snapshot = refresher.retainedServices('proj-a');
      expect(snapshot.single.id, 'svc-1');
      final removed = await refresher.clearRetained(
        'proj-a',
        snapshot: snapshot,
      );

      expect(removed, 1);
      expect(refresher.retainedServices('proj-a'), isEmpty);
      // Other projects keep their history.
      expect(refresher.retainedServices('proj-b').single.id, 'svc-1');
      // Current declarations and the binding itself stay untouched.
      final bindingA = store.byProjectId('proj-a')!;
      expect(bindingA.services.map((s) => s.id), ['svc-2']);
      expect(bindingA.manifestPath, isNotNull);
      expect(store.byProjectId('proj-b')!.services.map((s) => s.id), ['svc-2']);
      // Clearing history is metadata-only: no extra preference pruning.
      expect(pruned.length, pruneCallsBeforeClear);

      // Persisted readback: project-a cleared, project-b still present.
      final again = await newRefresher();
      expect(again.retainedServices('proj-a'), isEmpty);
      expect(again.retainedServices('proj-b').single.id, 'svc-1');
    });

    test('snapshot scope keeps history arriving before confirmation and same-id re-removals', () async {
      final path = writeManifest('v1', manifest());
      await bind(path);
      final refresher = await newRefresher();

      // First removal seeds svc-1; snapshot is taken for the confirmation.
      writeManifest(
        'v2',
        manifest(
          services: [
            {'id': 'svc-2', 'name': '服务二'},
          ],
        ),
      );
      await refresher.refresh('proj-a');
      final firstSnapshot = refresher.retainedServices('proj-a');
      expect(firstSnapshot.map((r) => r.id), ['svc-1']);

      // While the confirmation is open, svc-2 disappears as well.
      writeManifest('v3', manifest(services: const []));
      await refresher.refresh('proj-a');
      expect(refresher.retainedServices('proj-a').map((r) => r.id), [
        'svc-1',
        'svc-2',
      ]);

      expect(
        await refresher.clearRetained('proj-a', snapshot: firstSnapshot),
        1,
      );
      // The record that arrived during confirmation stays.
      expect(refresher.retainedServices('proj-a').map((r) => r.id), ['svc-2']);

      // Same service id returning and disappearing again is a new record:
      // the stale snapshot must not delete the new removal.
      final oldSvc2 = refresher.retainedServices('proj-a');
      writeManifest(
        'v4',
        manifest(
          services: [
            {'id': 'svc-2', 'name': '服务二'},
          ],
        ),
      );
      await refresher.refresh('proj-a');
      expect(refresher.retainedServices('proj-a'), isEmpty);
      writeManifest('v5', manifest(services: const []));
      await refresher.refresh('proj-a');
      final newSvc2 = refresher.retainedServices('proj-a').single;
      expect(newSvc2.id, 'svc-2');
      expect(identical(oldSvc2.single, newSvc2), isFalse);

      expect(await refresher.clearRetained('proj-a', snapshot: oldSvc2), 0);
      expect(refresher.retainedServices('proj-a').single.id, 'svc-2');
      final again = await newRefresher();
      expect(again.retainedServices('proj-a').single.id, 'svc-2');
    });

    test('is idempotent and writes nothing when there is no history', () async {
      final path = writeManifest('v1', manifest());
      await bind(path);
      final refresher = await newRefresher();

      expect(await refresher.clearRetained('proj-a'), 0);
      expect(await refresher.clearRetained('ghost'), 0);
      expect(await refresher.clearRetained('proj-a', snapshot: const []), 0);
      expect(File(statePath).existsSync(), isFalse);

      writeManifest(
        'v2',
        manifest(
          services: [
            {'id': 'svc-2', 'name': '服务二'},
          ],
        ),
      );
      await refresher.refresh('proj-a');
      final snapshot = refresher.retainedServices('proj-a');
      expect(await refresher.clearRetained('proj-a', snapshot: snapshot), 1);
      final clearedState = File(statePath).readAsStringSync();

      // Replayed snapshot and project-wide clear are no-ops without a write.
      expect(await refresher.clearRetained('proj-a', snapshot: snapshot), 0);
      expect(await refresher.clearRetained('proj-a'), 0);
      expect(await refresher.clearRetained('ghost'), 0);
      expect(File(statePath).readAsStringSync(), clearedState);
      expect(refresher.retainedServices('proj-a'), isEmpty);
    });

    test(
      'persistence failure keeps memory and disk records for a retry',
      () async {
        final path = writeManifest('v1', manifest());
        await bind(path);
        final refresher = await newRefresher();
        writeManifest(
          'v2',
          manifest(
            services: [
              {'id': 'svc-2', 'name': '服务二'},
            ],
          ),
        );
        await refresher.refresh('proj-a');
        final snapshot = refresher.retainedServices('proj-a');
        final before = File(statePath).readAsStringSync();

        // A directory at the temporary path makes the write fail before the
        // live state file is replaced.
        final blocker = Directory('$statePath.tmp')..createSync();
        await expectLater(
          refresher.clearRetained('proj-a', snapshot: snapshot),
          throwsA(isA<FileSystemException>()),
        );
        expect(refresher.retainedServices('proj-a').single.id, 'svc-1');
        expect(File(statePath).readAsStringSync(), before);
        final reloaded = await newRefresher();
        expect(reloaded.retainedServices('proj-a').single.id, 'svc-1');

        blocker.deleteSync(recursive: true);
        expect(await refresher.clearRetained('proj-a', snapshot: snapshot), 1);
        expect(refresher.retainedServices('proj-a'), isEmpty);
        final afterRetry = await newRefresher();
        expect(afterRetry.retainedServices('proj-a'), isEmpty);
      },
    );

    test('single-row persistence failure also rolls back for retry', () async {
      final path = writeManifest('v1', manifest());
      await bind(path);
      final refresher = await newRefresher();
      writeManifest('v2', manifest(services: const []));
      await refresher.refresh('proj-a');
      final before = File(statePath).readAsStringSync();

      final blocker = Directory('$statePath.tmp')..createSync();
      await expectLater(
        refresher.removeRetained('proj-a', 'svc-1'),
        throwsA(isA<FileSystemException>()),
      );
      expect(refresher.retainedServices('proj-a').map((r) => r.id), [
        'svc-1',
        'svc-2',
      ]);
      expect(File(statePath).readAsStringSync(), before);

      blocker.deleteSync(recursive: true);
      await refresher.removeRetained('proj-a', 'svc-1');
      expect(refresher.retainedServices('proj-a').single.id, 'svc-2');
      final afterRetry = await newRefresher();
      expect(afterRetry.retainedServices('proj-a').single.id, 'svc-2');
    });

    test(
      'concurrent duplicate clears remove the snapshot exactly once',
      () async {
        final path = writeManifest('v1', manifest());
        await bind(path);
        final refresher = await newRefresher();
        writeManifest('v2', manifest(services: const []));
        await refresher.refresh('proj-a');
        final snapshot = refresher.retainedServices('proj-a');
        expect(snapshot, hasLength(2));

        final first = refresher.clearRetained('proj-a', snapshot: snapshot);
        final second = refresher.clearRetained('proj-a', snapshot: snapshot);
        expect(await first, 2);
        expect(await second, 0);
        expect(refresher.retainedServices('proj-a'), isEmpty);
        final again = await newRefresher();
        expect(again.retainedServices('proj-a'), isEmpty);
      },
    );
  });

  group('refreshAll', () {
    test('covers every binding and reports per project', () async {
      final pathA = writeManifest('a1', manifest(), projectDir: 'proj');
      await bind(pathA);
      final pathB = writeManifest(
        'b1',
        manifest(id: 'proj-b', name: '项目 B'),
        projectDir: 'proj-b',
      );
      await bind(pathB);
      final refresher = await newRefresher();

      File(pathA).deleteSync();
      writeManifest(
        'b2',
        manifest(
          id: 'proj-b',
          name: '项目 B',
          services: [
            {'id': 'svc-9', 'name': '新服务'},
          ],
        ),
        projectDir: 'proj-b',
      );

      final results = await refresher.refreshAll();
      expect(results.keys, {'proj-a', 'proj-b'});
      expect(results['proj-a'], isA<RefreshInvalid>());
      final appliedB = results['proj-b'] as RefreshApplied;
      expect(
        appliedB.removed.map((s) => s.id),
        unorderedEquals(['svc-1', 'svc-2']),
      );
      expect(appliedB.added.map((s) => s.id), ['svc-9']);
    });

    test('unknown project reports not-bound', () async {
      final refresher = await newRefresher();
      expect(await refresher.refresh('ghost'), isA<RefreshNotBound>());
    });
  });
  group('corrupted storage', () {
    test('malformed JSON is backed up and the state starts empty', () async {
      File(statePath).writeAsStringSync('not json');

      final refresher = await newRefresher();

      expect(refresher.invalidReason('proj-a'), isNull);
      expect(refresher.retainedServices('proj-a'), isEmpty);
      final report = refresher.corruptionReport;
      expect(report, isNotNull);
      expect(report!.filePath, statePath);
      expect(report.skippedRecords, 0);
      expect(File(statePath).existsSync(), isFalse);
      expect(report.backupPath, isNotNull);
      expect(report.backupPath, contains('.corrupt-'));
      expect(File(report.backupPath!).readAsStringSync(), 'not json');
    });

    test(
      'a non-map top level is backed up and the state starts empty',
      () async {
        File(statePath).writeAsStringSync('[{"invalid": {}}]');

        final refresher = await newRefresher();

        expect(refresher.corruptionReport, isNotNull);
        expect(refresher.corruptionReport!.backupPath, isNotNull);
        expect(File(statePath).existsSync(), isFalse);
        expect(
          File(refresher.corruptionReport!.backupPath!).readAsStringSync(),
          '[{"invalid": {}}]',
        );
      },
    );

    test(
      'a section container of the wrong type is skipped, not fatal',
      () async {
        // Hand-editing can turn a whole section into an array or scalar;
        // loading must survive that the same way it survives a bad record
        // (#42: loading never throws for damaged content).
        File(statePath).writeAsStringSync(
          const JsonEncoder.withIndent('  ').convert({
            'invalid': ['not', 'a', 'map'],
            'retained': 'not a map either',
          }),
        );

        final refresher = await newRefresher();

        expect(refresher.invalidReason('proj-a'), isNull);
        expect(refresher.retainedServices('proj-a'), isEmpty);
        expect(File(statePath).existsSync(), isTrue);
        final report = refresher.corruptionReport;
        expect(report, isNotNull);
        expect(report!.filePath, statePath);
        expect(report.backupPath, isNull);
        expect(report.skippedRecords, 2);
      },
    );

    test('invalid entries are skipped while good entries are kept', () async {
      File(statePath).writeAsStringSync(
        const JsonEncoder.withIndent('  ').convert({
          'invalid': {
            'proj-good': {
              'reason': 'invalidStructure',
              'detail': 'broken edit',
            },
            'proj-bad': 'not a record',
          },
          'retained': {
            'proj-good': [
              {'id': 'svc-1', 'name': '服务一', 'removedAt': 'bad date'},
              'not a retained record',
            ],
            'proj-bad': 'not a list',
          },
        }),
      );

      final refresher = await newRefresher();

      expect(refresher.invalidReason('proj-good'), isNotNull);
      expect(refresher.invalidReason('proj-good')!.detail, 'broken edit');
      expect(refresher.invalidReason('proj-bad'), isNull);
      final retained = refresher.retainedServices('proj-good');
      expect(retained, hasLength(1));
      expect(retained.single.id, 'svc-1');
      expect(refresher.retainedServices('proj-bad'), isEmpty);
      expect(File(statePath).existsSync(), isTrue);
      final report = refresher.corruptionReport;
      expect(report, isNotNull);
      expect(report!.filePath, statePath);
      expect(report.backupPath, isNull);
      expect(report.skippedRecords, 3);
    });
  });
}
