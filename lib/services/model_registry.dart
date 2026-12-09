import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import '../core/free_model_filter.dart';
import '../models/log_entry.dart';
import '../models/model_info.dart';
import '../models/provider_config.dart';
import 'log_service.dart';
import 'upstream_client.dart';

class ProviderSyncEntry {
  final String providerId;
  final String providerName;
  final bool ok;
  final int modelCount;
  final List<String> added;
  final List<String> removed;
  final String? error;

  const ProviderSyncEntry({
    required this.providerId,
    required this.providerName,
    required this.ok,
    required this.modelCount,
    required this.added,
    required this.removed,
    this.error,
  });
}

class SyncReport {
  final List<ProviderSyncEntry> entries;
  const SyncReport({required this.entries});

  int get addedTotal =>
      entries.fold(0, (sum, e) => sum + e.added.length);
  int get removedTotal =>
      entries.fold(0, (sum, e) => sum + e.removed.length);
  bool get allOk => entries.every((e) => e.ok);
}

/// A model that stopped working for free and was taken out of the pool.
///
/// Kept (and persisted) so that the next `/models` sync does not re-add it
/// right away: the provider usually keeps listing a discontinued `:free`
/// variant for days. After [ModelRegistry.retiredRecheck] it is admitted
/// again and re-probed, so a model that *comes back* returns on its own.
class RetiredModel {
  final String providerId;
  final String modelId;
  final DateTime retiredAt;
  final String reason;

  const RetiredModel({
    required this.providerId,
    required this.modelId,
    required this.retiredAt,
    required this.reason,
  });

  String get key => '$providerId|$modelId';

  Map<String, dynamic> toJson() => {
        'providerId': providerId,
        'modelId': modelId,
        'retiredAt': retiredAt.toIso8601String(),
        'reason': reason,
      };

  factory RetiredModel.fromJson(Map<String, dynamic> j) => RetiredModel(
        providerId: j['providerId'] as String,
        modelId: j['modelId'] as String,
        retiredAt: DateTime.tryParse((j['retiredAt'] ?? '') as String) ??
            DateTime.now(),
        reason: (j['reason'] ?? '') as String,
      );
}

/// Local routing cache of all models across all providers.
///
/// - Auto-sync replaces each provider's model set and **logs additions and
///   deletions** (deletion detection & addition detection requirement).
/// - Models that stop working for free are **retired** ([retire]): they leave
///   the pool immediately and are held back from the next sync for a day.
/// - Models with repeated *transient* failures are **cooled down** for a few
///   minutes (skipped by routing, never removed).
/// - The cache is persisted to `<cacheDir>/models.json` (+ `retired.json`) so
///   the proxy can serve `/v1/models` immediately after restart.
class ModelRegistry {
  ModelRegistry(this._logs, {required this.cacheDir});

  final LogService _logs;
  final String cacheDir;
  final Map<String, ModelInfo> _byKey = {};
  final Map<String, RetiredModel> _retired = {};
  final Map<String, int> _transientFailures = {};
  final Map<String, DateTime> _cooldownUntil = {};
  final StreamController<List<ModelInfo>> _changes =
      StreamController<List<ModelInfo>>.broadcast();

  /// How long a retired model is kept out of the pool before it is admitted
  /// (and probed) again.
  static const Duration retiredRecheck = Duration(hours: 24);

  /// Consecutive transient failures (rate limit / timeout / 5xx) before a
  /// model is skipped for [cooldown].
  static const int transientFailuresBeforeCooldown = 2;
  static const Duration cooldown = Duration(minutes: 10);

  List<ModelInfo> get snapshot => _byKey.values.toList();

  /// Models that are not cooling down — what routing should use. Falls back
  /// to the full snapshot only when *everything* is cooling down, so a request
  /// is never rejected just because of the cooldown bookkeeping.
  List<ModelInfo> get routable {
    final ok = snapshot.where((m) => !isCoolingDown(m.key)).toList();
    return ok.isEmpty ? snapshot : ok;
  }

  Set<String> get coolingDownKeys =>
      _byKey.values.where((m) => isCoolingDown(m.key)).map((m) => m.key).toSet();

  int get count => _byKey.length;
  List<ModelInfo> get freeModels =>
      snapshot.where((m) => m.isFree).toList();
  Stream<List<ModelInfo>> get changes => _changes.stream;

  /// Newest first.
  List<RetiredModel> get retired {
    final list = _retired.values.toList()
      ..sort((a, b) => b.retiredAt.compareTo(a.retiredAt));
    return list;
  }

  int get retiredCount => _retired.length;

  ModelInfo? find(String providerId, String id) => _byKey['$providerId|$id'];

  ModelInfo? resolveAny(String id) {
    for (final m in _byKey.values) {
      if (m.id == id) return m;
    }
    return null;
  }

  /// How many providers currently expose each model id — optionally limited to
  /// [providerIds] (e.g. the enabled ones, which are the only ones routing can
  /// reach).
  Map<String, int> idUsage({Set<String>? providerIds}) {
    final usage = <String, int>{};
    for (final m in _byKey.values) {
      if (providerIds != null && !providerIds.contains(m.providerId)) continue;
      usage[m.id] = (usage[m.id] ?? 0) + 1;
    }
    return usage;
  }

  /// The name a client must send to reach **exactly** [m].
  ///
  /// While an upstream id is unique it is served as-is. As soon as a second
  /// provider exposes the same id (`gpt-4o` on three gateways), the copies are
  /// addressed as `<providerId>/<id>` so every provider's model stays
  /// independently selectable instead of one provider silently winning.
  String addressOf(ModelInfo m, {Set<String>? providerIds, Map<String, int>? usage}) {
    final count = (usage ?? idUsage(providerIds: providerIds))[m.id] ?? 0;
    return count > 1 ? '${m.providerId}/${m.id}' : m.id;
  }

  List<ModelInfo> forProvider(String providerId) =>
      snapshot.where((m) => m.providerId == providerId).toList();

  void _emit() => _changes.add(snapshot);

  /// Used after loading the persisted cache so subscribers get an initial
  /// snapshot.
  void notifyListeners() => _emit();

  // ── Retired models ────────────────────────────────────────────────────────

  /// True while [providerId]/[modelId] is retired and its re-check window has
  /// not elapsed yet.
  bool isRetired(String providerId, String modelId, {DateTime? now}) {
    final r = _retired['$providerId|$modelId'];
    if (r == null) return false;
    final n = now ?? DateTime.now();
    return n.isBefore(r.retiredAt.add(retiredRecheck));
  }

  /// Takes a model out of the pool because it no longer works for free
  /// (or no longer exists). Idempotent; returns true when something changed.
  bool retire(
    String providerId,
    String modelId,
    String reason, {
    DateTime? now,
    bool persist = true,
  }) {
    final key = '$providerId|$modelId';
    final n = now ?? DateTime.now();
    final existing = _retired[key];
    if (existing != null && n.isBefore(existing.retiredAt.add(retiredRecheck))) {
      return false;
    }
    final removed = _byKey.remove(key);
    _transientFailures.remove(key);
    _cooldownUntil.remove(key);
    _retired[key] = RetiredModel(
      providerId: providerId,
      modelId: modelId,
      retiredAt: n,
      reason: reason,
    );
    final label = (removed?.providerName.isNotEmpty ?? false)
        ? removed!.providerName
        : _providerLabel(providerId);
    _logs.warn(LogCategory.sync,
        '$label: retired $modelId — $reason (re-checked after ${retiredRecheck.inHours}h)');
    if (removed != null) _emit();
    if (persist) unawaited(persistCache());
    return true;
  }

  /// Puts a retired model back: it returns on the next sync (or immediately
  /// when [model] is given).
  void restore(String providerId, String modelId, {ModelInfo? model}) {
    final key = '$providerId|$modelId';
    if (_retired.remove(key) == null) return;
    if (model != null) _byKey[key] = model;
    _logs.info(LogCategory.sync,
        '${_providerLabel(providerId)}: restored $modelId');
    _emit();
    unawaited(persistCache());
  }

  int restoreAll() {
    final n = _retired.length;
    if (n == 0) return 0;
    _retired.clear();
    _logs.info(LogCategory.sync, 'Restored $n retired model(s) — back on the next sync');
    unawaited(persistCache());
    return n;
  }

  String _providerLabel(String providerId) {
    for (final m in _byKey.values) {
      if (m.providerId == providerId && m.providerName.isNotEmpty) {
        return m.providerName;
      }
    }
    return providerId;
  }

  /// Sync admission: drops freshly listed models whose retirement is still in
  /// effect, and re-admits the ones whose window has elapsed (they are then
  /// probed again). Expired entries are pruned here.
  List<ModelInfo> admit(String providerId, List<ModelInfo> fresh,
      {DateTime? now}) {
    if (_retired.isEmpty) return fresh;
    final n = now ?? DateTime.now();
    _retired.removeWhere((_, r) => !n.isBefore(r.retiredAt.add(retiredRecheck)));
    if (_retired.isEmpty) return fresh;
    final held = <String>[];
    final out = <ModelInfo>[];
    for (final m in fresh) {
      if (_retired.containsKey(m.key)) {
        held.add(m.id);
      } else {
        out.add(m);
      }
    }
    if (held.isNotEmpty) {
      _logs.info(LogCategory.sync,
          '${_providerLabel(providerId)}: ${held.length} retired model(s) held back${_shortList(held)}');
    }
    return out;
  }

  // ── Transient-failure cooldown ────────────────────────────────────────────

  bool isCoolingDown(String key, {DateTime? now}) {
    final until = _cooldownUntil[key];
    if (until == null) return false;
    final n = now ?? DateTime.now();
    if (!n.isBefore(until)) {
      _cooldownUntil.remove(key);
      return false;
    }
    return true;
  }

  /// A request or probe succeeded on this model: forget the trouble.
  void recordSuccess(String key, {DateTime? now}) {
    _transientFailures.remove(key);
    _cooldownUntil.remove(key);
    final m = _byKey[key];
    if (m != null && m.lastFailureReason != null) {
      _byKey[key] = m.copyWith(clearFailure: true);
    }
  }

  /// Rate limit / timeout / 5xx: after [transientFailuresBeforeCooldown] in a
  /// row the model is skipped for [cooldown]. Never removes it.
  void recordTransientFailure(String key, String reason, {DateTime? now}) {
    final n = now ?? DateTime.now();
    final count = (_transientFailures[key] ?? 0) + 1;
    _transientFailures[key] = count;
    final m = _byKey[key];
    if (m != null) _byKey[key] = m.copyWith(lastFailureReason: reason);
    if (count >= transientFailuresBeforeCooldown && m != null) {
      _cooldownUntil[key] = n.add(cooldown);
      _logs.warn(LogCategory.request,
          '${m.providerName} · ${m.id}: $count failures in a row — cooling down for ${cooldown.inMinutes} min ($reason)');
      _emit();
    }
  }

  /// The model died **after** it had started answering (stream broke, stalled
  /// or was truncated). That cost a whole generation, so unlike a refused
  /// request it cools the model down right away: the client's own retry
  /// (Claude Code retries on its own) then lands on the next model instead
  /// of the one that just cut the work short.
  void recordStreamBreak(String key, String reason, {DateTime? now}) {
    final n = now ?? DateTime.now();
    _transientFailures[key] = (_transientFailures[key] ?? 0) + 1;
    final m = _byKey[key];
    if (m == null) return;
    _byKey[key] = m.copyWith(lastFailureReason: reason);
    _cooldownUntil[key] = n.add(cooldown);
    _logs.warn(LogCategory.request,
        '${m.providerName} · ${m.id}: stream broke mid-response — cooling down '
        'for ${cooldown.inMinutes} min ($reason)');
    _emit();
  }

  /// Marks the model as probed at [now] (health service only).
  void markProbed(ModelInfo model, {DateTime? now, String? failureReason}) {
    final existing = _byKey[model.key];
    if (existing == null) return;
    _byKey[model.key] = existing.copyWith(
      lastProbeAt: now ?? DateTime.now(),
      lastFailureReason: failureReason,
      clearFailure: failureReason == null,
    );
  }

  // ── Sync ──────────────────────────────────────────────────────────────────

  /// Pure addition/removal detection between two id sets.
  static ({List<String> added, List<String> removed}) diffIds(
      Set<String> oldIds, Set<String> newIds) {
    return (
      added: newIds.difference(oldIds).toList()..sort(),
      removed: oldIds.difference(newIds).toList()..sort(),
    );
  }

  /// Replaces one provider's model set, logging additions/removals, and returns
  /// the diff so callers can report it (the old post-replace diff was always
  /// empty, which made the sync summary misleading).
  ///
  /// Metadata that the listing cannot know — [ModelInfo.firstSeen],
  /// [ModelInfo.created] and the last probe — is carried over from the cached
  /// entry, so "newer first" keeps working across syncs and restarts.
  ({List<String> added, List<String> removed}) replaceProviderModels(
      String providerId, List<ModelInfo> fresh,
      {String? providerLabel}) {
    final existing =
        _byKey.values.where((m) => m.providerId == providerId).toList();
    final existingByKey = {for (final m in existing) m.key: m};
    final newIds = fresh.map((m) => m.id).toSet();
    final diff = diffIds(existing.map((m) => m.id).toSet(), newIds);
    for (final m in existing) {
      if (!newIds.contains(m.id)) {
        _byKey.remove(m.key);
        _transientFailures.remove(m.key);
        _cooldownUntil.remove(m.key);
      }
    }
    for (final m in fresh) {
      final old = existingByKey[m.key];
      _byKey[m.key] = old == null
          ? m
          : m.copyWith(
              // "First seen" means the earliest sighting we know of.
              firstSeen: m.firstSeen.isBefore(old.firstSeen) ? m.firstSeen : old.firstSeen,
              created: m.created ?? old.created,
              lastProbeAt: m.lastProbeAt ?? old.lastProbeAt,
              lastFailureReason: m.lastFailureReason ?? old.lastFailureReason,
            );
    }
    final label = providerLabel ?? providerId;
    if (diff.added.isNotEmpty) {
      _logs.info(LogCategory.sync,
          '$label: +${diff.added.length} new model(s)${_shortList(diff.added)}');
    }
    if (diff.removed.isNotEmpty) {
      _logs.warn(LogCategory.sync,
          '$label: −${diff.removed.length} model(s) removed${_shortList(diff.removed)}');
    }
    return diff;
  }

  /// Converts a provider's manually-declared models into [ModelInfo]s.
  ///
  /// [excludeIds] skips ids that just came from `/models`. [replaceExisting]
  /// (curated providers) keeps every manual entry even when it is already
  /// cached, so the caller can replace the provider's whole set.
  List<ModelInfo> manualAsModelInfos(ProviderConfig p,
      {Set<String>? excludeIds, bool replaceExisting = false}) {
    final now = DateTime.now();
    final out = <ModelInfo>[];
    for (final m in p.manualModels) {
      final id = m.id.trim();
      if (id.isEmpty) continue;
      if (excludeIds?.contains(id) ?? false) continue;
      if (!replaceExisting && _byKey.containsKey('${p.id}|$id')) continue;
      final cached = _byKey['${p.id}|$id'];
      out.add(ModelInfo(
        id: id,
        providerId: p.id,
        providerName: p.name,
        displayName: m.name.trim().isEmpty ? null : m.name.trim(),
        isFree: FreeModelFilter.isFree(
            modelId: id, assumeProviderFree: p.assumeAllFree),
        manuallyAdded: true,
        created: cached?.created,
        firstSeen: cached?.firstSeen ?? now,
        lastProbeAt: cached?.lastProbeAt,
        lastSeen: now,
      ));
    }
    return out;
  }

  Future<SyncReport> syncAll(
    List<ProviderConfig> providers, {
    required UpstreamClient upstream,
    http.Client? client,
    bool persist = true,
    DateTime? now,
  }) async {
    final entries = <ProviderSyncEntry>[];
    await Future.wait(providers.where((p) => p.enabled).map((p) async {
      // Curated provider ("only my listed models"): the hand-written list IS
      // the model list. /models is never called, so the provider's full
      // catalogue can never leak into the routing pool.
      if (p.manualModelsOnly && p.manualModels.isNotEmpty) {
        final curated = manualAsModelInfos(p, replaceExisting: true);
        final admitted = admit(p.id, curated, now: now);
        final diff =
            replaceProviderModels(p.id, admitted, providerLabel: p.name);
        entries.add(ProviderSyncEntry(
          providerId: p.id,
          providerName: p.name,
          ok: true,
          modelCount: admitted.length,
          added: diff.added,
          removed: diff.removed,
        ));
        return;
      }

      final outcome = await upstream.listModels(p, client: client);
      if (outcome.ok) {
        // **Known** providers (OpenRouter, Groq, Gemini, NVIDIA, OpenAI,
        // Anthropic, DeepSeek) are registered free-only: their paid catalogue
        // is noise for a personal proxy and would dominate routing.
        // A **custom** provider is the user's own gateway, so everything it
        // returns stays — free or paid (e.g. a daily-credit key) — unless the
        // user ticked *Free* in its dialog (`freeOnly`), which makes it behave
        // exactly like the built-in presets.
        var fetched = outcome.models;
        if (p.registersFreeOnly) {
          fetched = fetched.where((m) => m.isFree).toList();
          final dropped = outcome.models.length - fetched.length;
          if (dropped > 0) {
            _logs.info(
                LogCategory.sync,
                '${p.name}: skipped $dropped paid model(s) — only free '
                'models are registered');
          }
        }
        final fetchedIds = fetched.map((m) => m.id).toSet();
        final combined = [...fetched, ...manualAsModelInfos(p, excludeIds: fetchedIds)];
        final admitted = admit(p.id, combined, now: now);
        final diff =
            replaceProviderModels(p.id, admitted, providerLabel: p.name);
        entries.add(ProviderSyncEntry(
          providerId: p.id,
          providerName: p.name,
          ok: true,
          modelCount: admitted.length,
          added: diff.added,
          removed: diff.removed,
        ));
      } else {
        // Keep previously-fetched models, but make sure manually-declared
        // ones are present even when the listing endpoint fails.
        final manual = manualAsModelInfos(p);
        if (manual.isNotEmpty) {
          final combined = [...forProvider(p.id), ...manual];
          replaceProviderModels(p.id, combined, providerLabel: p.name);
        }
        entries.add(ProviderSyncEntry(
          providerId: p.id,
          providerName: p.name,
          ok: false,
          modelCount: forProvider(p.id).length,
          added: const [],
          removed: const [],
          error: outcome.error,
        ));
      }
    }));
    _emit();
    if (persist) await persistCache();
    return SyncReport(entries: entries);
  }

  // ── Persistence ───────────────────────────────────────────────────────────

  Future<void> persistCache() async {
    try {
      final f = File(p.join(cacheDir, 'models.json'));
      await f.create(recursive: true);
      await f.writeAsString(jsonEncode(snapshot.map((m) => m.toJson()).toList()));
      final r = File(p.join(cacheDir, 'retired.json'));
      await r.writeAsString(
          jsonEncode(_retired.values.map((e) => e.toJson()).toList()));
    } catch (e) {
      _logs.warn(LogCategory.sync, 'Could not persist model cache: $e');
    }
  }

  Future<void> loadCache() async {
    try {
      final f = File(p.join(cacheDir, 'models.json'));
      if (await f.exists()) {
        final list =
            (jsonDecode(await f.readAsString()) as List).cast<Map<String, dynamic>>();
        for (final j in list) {
          final m = ModelInfo.fromJson(j);
          _byKey[m.key] = m;
        }
      }
      final r = File(p.join(cacheDir, 'retired.json'));
      if (await r.exists()) {
        final list = (jsonDecode(await r.readAsString()) as List? ?? const [])
            .whereType<Map>()
            .map((e) => RetiredModel.fromJson(e.cast<String, dynamic>()));
        for (final e in list) {
          _retired[e.key] = e;
        }
      }
      _logs.info(LogCategory.system,
          'Restored ${_byKey.length} cached model(s)${_retired.isEmpty ? '' : ', ${_retired.length} retired'}');
    } catch (e) {
      _logs.warn(LogCategory.system, 'Could not load model cache: $e');
    }
  }

  static String _shortList(List<String> ids) {
    if (ids.isEmpty) return '';
    final shown = ids.take(4).join(', ');
    return ids.length <= 4 ? ' ($shown)' : ' ($shown, +${ids.length - 4} more)';
  }
}
