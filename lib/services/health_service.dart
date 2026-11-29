import 'dart:async';

import 'package:http/http.dart' as http;

import '../core/failure_classifier.dart';
import '../models/log_entry.dart';
import '../models/model_info.dart';
import '../models/provider_config.dart';
import 'log_service.dart';
import 'model_registry.dart';
import 'upstream_client.dart';

enum ProbeOutcome { ok, notFree, accountLimit, auth, badRequest, transient, error }

/// Result of one tiny test request sent to one model.
class ProbeResult {
  final ModelInfo model;
  final ProbeOutcome outcome;
  final int? status;
  final String detail;
  final int latencyMs;

  /// True when this probe took the model out of the pool.
  final bool retired;

  const ProbeResult({
    required this.model,
    required this.outcome,
    required this.detail,
    required this.latencyMs,
    this.status,
    this.retired = false,
  });

  bool get ok => outcome == ProbeOutcome.ok;
}

/// Active health checks: sends a one-token "ping" to each model and
/// **retires** the ones that answer "no longer free" / "discontinued", so a
/// dead free model never sits in the pool just because the provider still
/// lists it.
///
/// Runs after every model sync for models that were never probed or whose last
/// probe is older than a day (new models are therefore verified the moment
/// they are discovered). Rate limits and timeouts only cool a model down.
class ModelHealthService {
  ModelHealthService({
    required this.registry,
    required this.upstream,
    required this.logs,
  });

  final ModelRegistry registry;
  final UpstreamClient upstream;
  final LogService logs;

  /// A model is probed again after this long.
  static const Duration staleAfter = Duration(hours: 24);

  /// Models that are due: never probed, or last probe older than [staleAfter].
  static List<ModelInfo> due(
    List<ModelInfo> models, {
    DateTime? now,
    Duration staleAfter = staleAfter,
  }) {
    final n = now ?? DateTime.now();
    return models.where((m) {
      final last = m.lastProbeAt;
      return last == null || n.difference(last) >= staleAfter;
    }).toList();
  }

  /// Probes [models] (default: every cached model of [p]) with a small worker
  /// pool, then applies the outcome:
  ///  * `notFree`  → [ModelRegistry.retire] (unless *every* model answered
  ///    with the very same status — that is a provider/account problem, not
  ///    N dead models, and nothing is retired);
  ///  * `transient` → cooldown bookkeeping only;
  ///  * `accountLimit` / `auth` → one provider-level warning, models untouched.
  Future<List<ProbeResult>> probeProvider(
    ProviderConfig p, {
    List<ModelInfo>? models,
    int concurrency = 4,
    Duration timeout = const Duration(seconds: 30),
    bool retire = true,
    DateTime? now,
    http.Client? client,
  }) async {
    final targets = models ?? registry.forProvider(p.id);
    if (targets.isEmpty) return const [];

    final raw = <_RawProbe>[];
    var cursor = 0;
    Future<void> worker() async {
      while (true) {
        final i = cursor++;
        if (i >= targets.length) return;
        raw.add(await _probeOne(p, targets[i], timeout, client));
      }
    }

    final workers = concurrency.clamp(1, targets.length);
    await Future.wait([for (var i = 0; i < workers; i++) worker()]);
    raw.sort((a, b) => a.model.id.compareTo(b.model.id));

    final n = now ?? DateTime.now();
    final dead = raw.where((r) => r.outcome == ProbeOutcome.notFree).toList();
    // Provider-wide guard: every model answering the identical status means
    // the key / plan / endpoint changed, not that the whole catalogue died.
    final providerWide = dead.length >= 2 &&
        dead.length == raw.length &&
        dead.map((r) => r.status).toSet().length == 1;

    final results = <ProbeResult>[];
    var okCount = 0;
    var transientCount = 0;
    final providerIssues = <String, int>{};
    for (final r in raw) {
      var retired = false;
      switch (r.outcome) {
        case ProbeOutcome.ok:
          okCount++;
          registry.recordSuccess(r.model.key, now: n);
          registry.markProbed(r.model, now: n);
        case ProbeOutcome.notFree:
          if (providerWide) {
            registry.markProbed(r.model, now: n, failureReason: r.detail);
            break;
          }
          if (retire) {
            retired = registry.retire(p.id, r.model.id, r.detail, now: n);
          } else {
            registry.markProbed(r.model, now: n, failureReason: r.detail);
          }
        case ProbeOutcome.transient:
        case ProbeOutcome.error:
          transientCount++;
          registry.recordTransientFailure(r.model.key, r.detail, now: n);
          registry.markProbed(r.model, now: n, failureReason: r.detail);
        case ProbeOutcome.accountLimit:
        case ProbeOutcome.auth:
        case ProbeOutcome.badRequest:
          providerIssues[r.outcome.name] =
              (providerIssues[r.outcome.name] ?? 0) + 1;
          registry.markProbed(r.model, now: n, failureReason: r.detail);
      }
      results.add(ProbeResult(
        model: r.model,
        outcome: r.outcome,
        status: r.status,
        detail: r.detail,
        latencyMs: r.latencyMs,
        retired: retired,
      ));
    }

    final parts = <String>[
      '$okCount ok',
      if (dead.isNotEmpty)
        providerWide
            ? '${dead.length} refused — provider-wide, nothing retired'
            : '${dead.length} retired',
      if (transientCount > 0) '$transientCount rate-limited / slow',
      for (final e in providerIssues.entries) '${e.value} ${e.key}',
    ];
    final summary = 'Health probe · ${p.name}: ${parts.join(' · ')}';
    if (providerWide) {
      logs.error(LogCategory.provider,
          '$summary — every model answered HTTP ${dead.first.status}; check the '
          'API key / plan / base URL of this provider (nothing was removed)');
    } else if (dead.isNotEmpty) {
      logs.warn(LogCategory.provider, summary);
    } else {
      logs.info(LogCategory.provider, summary);
    }
    return results;
  }

  Future<_RawProbe> _probeOne(
    ProviderConfig p,
    ModelInfo m,
    Duration timeout,
    http.Client? client,
  ) async {
    final sw = Stopwatch()..start();
    http.StreamedResponse resp;
    try {
      resp = await upstream.sendChat(
        p,
        m.id,
        {
          'model': m.id,
          'messages': [
            {'role': 'user', 'content': 'ping'}
          ],
          'max_tokens': 4,
          'stream': false,
        },
        timeout: timeout,
        client: client,
      );
    } on TimeoutException {
      return _RawProbe(
        model: m,
        outcome: ProbeOutcome.transient,
        status: null,
        detail: 'timeout after ${timeout.inSeconds}s',
        latencyMs: sw.elapsedMilliseconds,
      );
    } catch (e) {
      return _RawProbe(
        model: m,
        outcome: ProbeOutcome.error,
        status: null,
        detail: 'network error: $e',
        latencyMs: sw.elapsedMilliseconds,
      );
    }

    var body = '';
    try {
      body = await resp.stream.bytesToString().timeout(timeout);
    } on TimeoutException {
      body = '';
    } catch (_) {
      body = '';
    }
    final status = resp.statusCode;
    if (status >= 200 && status < 300) {
      return _RawProbe(
        model: m,
        outcome: ProbeOutcome.ok,
        status: status,
        detail: 'HTTP $status',
        latencyMs: sw.elapsedMilliseconds,
      );
    }
    final kind = FailureClassifier.classify(status: status, body: body);
    final outcome = switch (kind) {
      FailureKind.notFree => ProbeOutcome.notFree,
      FailureKind.accountLimit => ProbeOutcome.accountLimit,
      FailureKind.auth => ProbeOutcome.auth,
      FailureKind.badRequest => ProbeOutcome.badRequest,
      FailureKind.transient => ProbeOutcome.transient,
    };
    return _RawProbe(
      model: m,
      outcome: outcome,
      status: status,
      detail: FailureClassifier.describe(kind, status, body),
      latencyMs: sw.elapsedMilliseconds,
    );
  }
}

class _RawProbe {
  final ModelInfo model;
  final ProbeOutcome outcome;
  final int? status;
  final String detail;
  final int latencyMs;

  const _RawProbe({
    required this.model,
    required this.outcome,
    required this.status,
    required this.detail,
    required this.latencyMs,
  });
}

/// Convenience for the UI: a one-line summary of a probe round.
String probeSummary(List<ProbeResult> results) {
  if (results.isEmpty) return 'nothing to probe';
  final ok = results.where((r) => r.ok).length;
  final retired = results.where((r) => r.retired).length;
  final rest = results.length - ok - retired;
  return '$ok ok · $retired retired'
      '${rest > 0 ? ' · $rest skipped (limits / errors)' : ''}';
}
