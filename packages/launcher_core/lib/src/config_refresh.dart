import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'binding_store.dart';
import 'manifest.dart';
import 'storage_corruption.dart';

/// Outcome of re-reading one binding's manifest.
sealed class RefreshResult {
  const RefreshResult();
}

/// The re-read manifest was valid and the binding record now reflects it.
class RefreshApplied extends RefreshResult {
  const RefreshApplied({
    required this.added,
    required this.removed,
    required this.nameChanged,
  });

  /// Newly declared services.
  final List<ManifestService> added;

  /// Services whose declaration disappeared. Their records are retained as
  /// read-only (removal never proves a run terminated); they simply stop
  /// being start/recycle/notification targets.
  final List<ManifestService> removed;

  final bool nameChanged;
}

/// The manifest still says exactly what the binding already records.
class RefreshUnchanged extends RefreshResult {
  const RefreshUnchanged();
}

/// The manifest is missing, unreadable or invalid. The binding, its last
/// valid display data and every confirmed run record are KEPT — a broken
/// configuration never deletes a binding, never prunes a preference and
/// never touches a running business. New starts stay paused until a valid
/// refresh clears the reason.
class RefreshInvalid extends RefreshResult {
  const RefreshInvalid(this.reason, this.detail);

  final ManifestRejection reason;
  final String detail;
}

/// The manifest at the bound path now declares a DIFFERENT project identity.
/// The binding is kept untouched; resolving this is the explicit
/// migrate/new-project flow, never an automatic rewrite.
class RefreshIdentityMismatch extends RefreshResult {
  const RefreshIdentityMismatch(this.declaredProjectId);

  final String declaredProjectId;
}

/// No binding exists for the requested project.
class RefreshNotBound extends RefreshResult {
  const RefreshNotBound();
}

/// Read-only record of a service whose declaration was removed. It remains
/// visible so users can tell "declaration removed" apart from "run
/// terminated"; while the app still offers the capability, status/logs stay
/// queryable through the operations layer.
///
/// Records are immutable instances: a snapshot of instances obtained from
/// [ConfigRefresher.retainedServices] identifies exactly those records, so a
/// later removal of the same service id produces a new record that a scoped
/// clear leaves intact.
class RetainedService {
  const RetainedService({
    required this.id,
    required this.name,
    required this.removedAt,
  });

  final String id;
  final String name;
  final DateTime removedAt;

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'removedAt': removedAt.toUtc().toIso8601String(),
  };

  static RetainedService fromJson(Map<String, Object?> json) => RetainedService(
    id: json['id'] as String? ?? '',
    name: json['name'] as String? ?? '',
    removedAt:
        DateTime.tryParse(json['removedAt'] as String? ?? '')?.toUtc() ??
        DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
  );
}

/// Re-reads project manifests and applies configuration changes to the
/// binding store.
///
/// Pure metadata maintenance: it holds no reference to operations, sessions
/// or the registry, so a refresh — including one that observes UNKNOWN or
/// failed service states — can never auto-start, auto-recycle or otherwise
/// touch a running business. Fixing a configuration restores start
/// eligibility; it never triggers an implicit recycle or restart.
///
/// Preferences integration is injected: [prunePreferences] receives the
/// removed service ids after an applied refresh. Note the autostart path
/// already filters out declarations that disappeared, so a conservative
/// adapter may keep preferences intact against accidental edits.
class ConfigRefresher {
  ConfigRefresher._(
    this._store,
    this._stateFile,
    this._prunePreferences,
    this._invalid,
    this._retained,
    this.corruptionReport,
  );

  final BindingStore _store;
  final File _stateFile;
  final Future<void> Function(String projectId, Set<String> removedServiceIds)?
  _prunePreferences;

  /// projectId → why its manifest is currently unusable.
  final Map<String, RefreshInvalid> _invalid;

  /// projectId → retained read-only records of removed services.
  final Map<String, List<RetainedService>> _retained;

  /// Serializes state mutations and their disk writes. A refresh and a
  /// history clear must not interleave their read-modify-write cycles, and
  /// duplicate clear submissions must observe each other's committed state.
  Future<void> _mutationQueue = Future.value();

  /// Damage found while loading, or null when the file was fully healthy.
  final StorageCorruptionReport? corruptionReport;

  /// Loads the refresh state, tolerating damage: unparseable JSON or a
  /// non-map top level moves the original aside to `.corrupt-<timestamp>`
  /// and starts empty; individually invalid entries are skipped while good
  /// entries load normally. Either shape is exposed via
  /// [corruptionReport]; loading never throws for damaged content.
  static Future<ConfigRefresher> load(
    BindingStore store,
    String stateFilePath, {
    Future<void> Function(String projectId, Set<String> removedServiceIds)?
    prunePreferences,
  }) async {
    final file = File(stateFilePath);
    final invalid = <String, RefreshInvalid>{};
    final retained = <String, List<RetainedService>>{};
    StorageCorruptionReport? report;
    if (file.existsSync()) {
      final decode = await decodeStoreFile(
        file,
        isValidTopLevel: (decoded) => decoded is Map,
      );
      final wholeFileDamage = decode.wholeFileDamage;
      if (wholeFileDamage != null) {
        report = wholeFileDamage;
      } else {
        var skipped = 0;
        final map = (decode.decoded! as Map).cast<String, Object?>();
        // A section container of the wrong type (e.g. a hand-edited array)
        // is skipped like a bad record: it never aborts the load.
        final invalidSection = map['invalid'];
        if (invalidSection != null && invalidSection is! Map) {
          skipped++;
        }
        if (invalidSection is Map) {
          for (final entry in invalidSection.cast<String, Object?>().entries) {
            if (entry.value is! Map) {
              skipped++;
              continue;
            }
            final value = (entry.value! as Map).cast<String, Object?>();
            invalid[entry.key] = RefreshInvalid(
              ManifestRejection.values.asNameMap()[value['reason']] ??
                  ManifestRejection.invalidStructure,
              value['detail'] as String? ?? '',
            );
          }
        }
        final retainedSection = map['retained'];
        if (retainedSection != null && retainedSection is! Map) {
          skipped++;
        }
        if (retainedSection is Map) {
          for (final entry in retainedSection.cast<String, Object?>().entries) {
            if (entry.value is! List) {
              skipped++;
              continue;
            }
            final services = <RetainedService>[];
            for (final element in entry.value! as List) {
              if (element is! Map) {
                skipped++;
                continue;
              }
              try {
                services.add(
                  RetainedService.fromJson(element.cast<String, Object?>()),
                );
              } catch (_) {
                skipped++;
              }
            }
            if (services.isNotEmpty) retained[entry.key] = services;
          }
        }
        report = skippedRecordsReport(file, skipped);
      }
    }
    return ConfigRefresher._(
      store,
      file,
      prunePreferences,
      invalid,
      retained,
      report,
    );
  }

  /// Why [projectId]'s manifest is currently unusable, or null when valid.
  RefreshInvalid? invalidReason(String projectId) => _invalid[projectId];

  /// Read-only records of services removed from the declaration.
  List<RetainedService> retainedServices(String projectId) =>
      List.unmodifiable(_retained[projectId] ?? const []);

  /// Re-reads and applies the manifest for one bound project.
  ///
  /// Runtime bindings own no manifest and are skipped here; their service
  /// set is maintained from each handshake via [applyRuntimeHello].
  Future<RefreshResult> refresh(String projectId) =>
      _serialize(() => _refresh(projectId));

  Future<RefreshResult> _refresh(String projectId) async {
    final binding = _store.byProjectId(projectId);
    if (binding == null) return const RefreshNotBound();
    if (binding.origin == BindingOrigin.runtime) {
      return const RefreshUnchanged();
    }

    final ProjectManifest manifest;
    try {
      // Config bindings always carry a manifest path (store invariant).
      manifest = await ProjectManifest.read(binding.manifestPath!);
    } on ManifestException catch (e) {
      final result = RefreshInvalid(e.reason, e.detail);
      final hadPrevious = _invalid.containsKey(projectId);
      final previous = _invalid[projectId];
      _invalid[projectId] = result;
      try {
        await _saveState();
      } catch (_) {
        if (hadPrevious) {
          _invalid[projectId] = previous!;
        } else {
          _invalid.remove(projectId);
        }
        rethrow;
      }
      return result;
    }

    if (manifest.projectId != projectId) {
      // Identity drift is not an "edit": keep everything, surface for the
      // explicit migration/new-project choice.
      return RefreshIdentityMismatch(manifest.projectId);
    }

    return _applyServices(
      projectId,
      binding,
      manifest.services,
      manifest.projectName,
    );
  }

  /// Applies the service set self-reported in a runtime binding's latest
  /// handshake. Same semantics as a manifest refresh: newly declared
  /// services join the binding, disappeared ones become retained read-only
  /// records and their login-start preferences are pruned, and a service
  /// that comes back stops being a leftover. Config bindings are skipped —
  /// their manifest, not the handshake, decides their service set.
  Future<RefreshResult> applyRuntimeHello(
    String projectId,
    List<ManifestService> services, {
    String? projectName,
  }) => _serialize(
    () => _applyRuntimeHello(projectId, services, projectName: projectName),
  );

  Future<RefreshResult> _applyRuntimeHello(
    String projectId,
    List<ManifestService> services, {
    String? projectName,
  }) async {
    final binding = _store.byProjectId(projectId);
    if (binding == null) return const RefreshNotBound();
    if (binding.origin != BindingOrigin.runtime) {
      return const RefreshUnchanged();
    }
    return _applyServices(
      projectId,
      binding,
      services,
      projectName != null && projectName.isNotEmpty
          ? projectName
          : binding.name,
    );
  }

  /// Shared diff core for manifest refreshes and runtime handshakes.
  Future<RefreshResult> _applyServices(
    String projectId,
    ProjectBinding binding,
    List<ManifestService> newServices,
    String newName,
  ) async {
    final oldById = {for (final s in binding.services) s.id: s};
    final newById = {for (final s in newServices) s.id: s};
    final added = [
      for (final s in newServices)
        if (!oldById.containsKey(s.id)) s,
    ];
    final removed = [
      for (final s in binding.services)
        if (!newById.containsKey(s.id)) s,
    ];
    final nameChanged = newName != binding.name;

    if (added.isEmpty && removed.isEmpty && !nameChanged) {
      // A previously invalid configuration that now matches the binding is
      // valid again: clear the reason, nothing else changes.
      if (_invalid.containsKey(projectId)) {
        final previousInvalid = _invalid[projectId]!;
        _invalid.remove(projectId);
        try {
          await _saveState();
        } catch (_) {
          _invalid[projectId] = previousInvalid;
          rethrow;
        }
      }
      return const RefreshUnchanged();
    }

    final previousRetained = _retained[projectId];
    final hadInvalid = _invalid.containsKey(projectId);
    final previousInvalid = _invalid[projectId];
    var nextRetained = previousRetained == null
        ? <RetainedService>[]
        : List<RetainedService>.of(previousRetained);
    var retainedChanged = false;
    if (removed.isNotEmpty) {
      for (final service in removed) {
        if (!nextRetained.any((r) => r.id == service.id)) {
          nextRetained.add(
            RetainedService(
              id: service.id,
              name: service.name,
              removedAt: DateTime.now().toUtc(),
            ),
          );
          retainedChanged = true;
        }
      }
    }
    if (added.isNotEmpty && nextRetained.isNotEmpty) {
      // A service that comes back is a live declaration again, not a
      // read-only leftover.
      final before = nextRetained.length;
      nextRetained.removeWhere((r) => added.any((a) => a.id == r.id));
      retainedChanged = retainedChanged || nextRetained.length != before;
    }

    await _store.replace(
      ProjectBinding(
        projectId: binding.projectId,
        name: newName,
        manifestPath: binding.manifestPath,
        services: newServices,
        // The stable record: preferences and run history hang off it.
        boundAt: binding.boundAt,
        origin: binding.origin,
        learnedEntry: binding.learnedEntry,
      ),
    );

    if (retainedChanged) {
      if (nextRetained.isEmpty) {
        _retained.remove(projectId);
      } else {
        _retained[projectId] = nextRetained;
      }
    }
    if (hadInvalid) _invalid.remove(projectId);
    if (hadInvalid || retainedChanged) {
      try {
        await _saveState();
      } catch (_) {
        // Keep memory and disk aligned for retry: restore the refresh state
        // and best-effort restore the binding record already replaced above.
        if (previousRetained == null) {
          _retained.remove(projectId);
        } else {
          _retained[projectId] = previousRetained;
        }
        if (hadInvalid) _invalid[projectId] = previousInvalid!;
        try {
          await _store.replace(binding);
        } catch (_) {}
        rethrow;
      }
    }
    if (removed.isNotEmpty) {
      await _prunePreferences?.call(projectId, {for (final s in removed) s.id});
    }

    return RefreshApplied(
      added: added,
      removed: removed,
      nameChanged: nameChanged,
    );
  }

  /// Refreshes every binding, keyed by project identity.
  Future<Map<String, RefreshResult>> refreshAll() async {
    final results = <String, RefreshResult>{};
    for (final binding in _store.bindings) {
      results[binding.projectId] = await refresh(binding.projectId);
    }
    return results;
  }

  /// Unbind path: drops all refresh state (invalid/retained) for the
  /// project and persists the removal. No-op (no write) when the project
  /// has no recorded state.
  Future<void> purge(String projectId) => _serialize(() => _purge(projectId));

  Future<void> _purge(String projectId) async {
    final hadInvalid = _invalid.containsKey(projectId);
    final previousInvalid = _invalid[projectId];
    final hadRetained = _retained.containsKey(projectId);
    final previousRetained = _retained[projectId];
    if (!hadInvalid && !hadRetained) return;
    if (hadInvalid) _invalid.remove(projectId);
    if (hadRetained) _retained.remove(projectId);
    try {
      await _saveState();
    } catch (_) {
      if (hadInvalid) _invalid[projectId] = previousInvalid!;
      if (hadRetained) _retained[projectId] = previousRetained!;
      rethrow;
    }
  }

  /// Drops a single retained record (manual per-row 清除入口), keeping the
  /// rest. No-op when the project or the record does not exist.
  Future<void> removeRetained(String projectId, String serviceId) =>
      _serialize(() async {
        await _removeRetainedWhere(projectId, (r) => r.id == serviceId);
      });

  /// Batch history clear for one project.
  ///
  /// Only this project's removed-declaration records are considered; current
  /// declared services, bindings, login-start preferences and other projects
  /// are never touched, and no service/operations instruction is sent.
  ///
  /// When [snapshot] is supplied, only those exact record instances (as
  /// returned by [retainedServices]) are removed. Records that arrive later
  /// — including a newly removed declaration with the same service id — stay
  /// intact. With a null snapshot the project's current records are cleared.
  ///
  /// Returns the number of records removed. When nothing matches (unknown
  /// project, already cleared, duplicate submission) this is an idempotent
  /// no-op without writing the state file. On persistence failure the
  /// in-memory records are restored and the existing state file is kept, so
  /// the caller can retry.
  Future<int> clearRetained(
    String projectId, {
    Iterable<RetainedService>? snapshot,
  }) => _serialize(() async {
    if (snapshot == null) {
      return _removeRetainedWhere(projectId, (_) => true);
    }
    final scoped = Set<RetainedService>.identity()..addAll(snapshot);
    if (scoped.isEmpty) return 0;
    return _removeRetainedWhere(projectId, scoped.contains);
  });

  Future<int> _removeRetainedWhere(
    String projectId,
    bool Function(RetainedService record) shouldRemove,
  ) async {
    final retained = _retained[projectId];
    if (retained == null || retained.isEmpty) return 0;
    final remaining = <RetainedService>[];
    var removedCount = 0;
    for (final record in retained) {
      if (shouldRemove(record)) {
        removedCount++;
      } else {
        remaining.add(record);
      }
    }
    if (removedCount == 0) return 0;
    // Stage the next map and write it before publishing to memory, so an
    // in-flight or failed save never transiently hides records from the UI.
    final nextRetained = Map<String, List<RetainedService>>.of(_retained);
    if (remaining.isEmpty) {
      nextRetained.remove(projectId);
    } else {
      nextRetained[projectId] = remaining;
    }
    await _saveState(retainedOverride: nextRetained);
    if (remaining.isEmpty) {
      _retained.remove(projectId);
    } else {
      _retained[projectId] = remaining;
    }
    return removedCount;
  }

  Future<T> _serialize<T>(Future<T> Function() action) async {
    final previous = _mutationQueue;
    final gate = Completer<void>();
    _mutationQueue = gate.future;
    await previous;
    try {
      return await action();
    } finally {
      gate.complete();
    }
  }

  Future<void> _saveState({
    Map<String, List<RetainedService>>? retainedOverride,
  }) async {
    final retained = retainedOverride ?? _retained;
    final contents = const JsonEncoder.withIndent('  ').convert({
      'invalid': {
        for (final entry in _invalid.entries)
          entry.key: {
            'reason': entry.value.reason.name,
            'detail': entry.value.detail,
          },
      },
      'retained': {
        for (final entry in retained.entries)
          if (entry.value.isNotEmpty)
            entry.key: [for (final s in entry.value) s.toJson()],
      },
    });
    await _stateFile.parent.create(recursive: true);
    final tmp = File('${_stateFile.path}.tmp');
    await tmp.writeAsString(contents, flush: true);
    // Set permissions before replacing the live file so a chmod failure
    // cannot leave the new state on disk under a reported write failure.
    final result = await Process.run('chmod', ['600', tmp.path]);
    if (result.exitCode != 0) {
      throw StateError('chmod 600 ${tmp.path} failed: ${result.stderr}');
    }
    await tmp.rename(_stateFile.path);
  }
}
