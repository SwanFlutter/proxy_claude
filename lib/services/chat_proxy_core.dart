import 'dart:async';
import 'dart:convert';
import 'package:http/http.dart' as http;
import '../core/failure_classifier.dart';
import '../core/model_router.dart';
import '../core/utils.dart';
import '../models/claude_prefs.dart';
import '../models/log_entry.dart';
import '../models/model_info.dart';
import '../models/provider_config.dart';
import 'log_service.dart';
import 'model_registry.dart';
import 'stream_guard.dart';
import 'upstream_api_adapter.dart';
import 'upstream_client.dart';

/// One (provider, model) hop in the failover chain.
class FailoverCandidate {
  final ProviderConfig provider;
  final ModelInfo model;
  const FailoverCandidate(this.provider, this.model);
}

/// What the virtual `auto` model decided for one request.
class AutoDecision {
  /// Tier the chain starts from (`auto:strong` → strong, smart → task-based).
  final ModelTier targetTier;

  /// True when the tier came from an explicit alias instead of the classifier.
  final bool tierForced;
  final AutoPlan plan;

  const AutoDecision({
    required this.targetTier,
    required this.tierForced,
    required this.plan,
  });
}

/// Chain plus (optional) auto-routing decision, for logging and headers.
class ChainResult {
  final List<FailoverCandidate> chain;
  final AutoDecision? auto;

  const ChainResult({required this.chain, this.auto});
}

/// Candidate ordering when the virtual `auto` model is requested.
///
/// All models of every **enabled** provider compete:
///  1. closest capability tier to the target (equidistant tiers escalate
///     upwards first, so failures make the request stronger, not weaker);
///  2. inside a tier: free ▸ no-pricing-metadata (private gateways, manual
///     models) ▸ known-paid, then the estimated capability score;
///  3. known-paid models only as a final safety net (`AutoChain.maxPaid`), so a
///     huge paid catalogue can never crowd out models that actually answer.
///
/// When [targetTier] is null the tier is picked by [TaskRouter.assess] (smart
/// routing) or defaults to the strongest tier.
List<FailoverCandidate> buildAutoChain({
  required List<ModelInfo> models,
  required List<ProviderConfig> providers,
  ModelTier? targetTier,
  AutoPlan? plan,
  ProviderConfig? forcedProvider,
  int maxCandidates = 10,
  int minContext = 0,
  Set<String>? skipKeys,
}) {
  final allowed = <String>{for (final p in providers) p.id};
  bool eligible(ModelInfo m) =>
      allowed.contains(m.providerId) &&
      (forcedProvider == null || m.providerId == forcedProvider.id) &&
      !(skipKeys?.contains(m.key) ?? false);
  // Models in cooldown are skipped — unless that would leave nothing at all.
  var pool = models.where(eligible).toList();
  if (pool.isEmpty && skipKeys != null && skipKeys.isNotEmpty) {
    pool = models
        .where((m) =>
            allowed.contains(m.providerId) &&
            (forcedProvider == null || m.providerId == forcedProvider.id))
        .toList();
  }

  final target = targetTier ??
      (plan != null
          ? plan.targetTier
          : ModelTier.strong); // "strongest first" when nothing is known

  final byId = <String, ProviderConfig>{for (final p in providers) p.id: p};
  // Models of a custom provider are the user's own gateway + own credit plan:
  // they must not be demoted behind the "known-paid" safety cap.
  final consented = <String>{
    for (final m in pool)
      if (byId[m.providerId]?.isCustom ?? false) m.key,
  };
  final ordered = AutoChain.order(
    models: pool,
    target: target,
    maxCandidates: maxCandidates,
    consented: consented,
    minContext: minContext,
    // Every enabled provider keeps one slot even when its models rank below
    // the cap: a dead key / exhausted quota on the first provider must never
    // leave the chain with nothing else to switch to.
    diversify: true,
  );

  final chain = <FailoverCandidate>[];
  for (final m in ordered) {
    final p = byId[m.providerId];
    if (p == null) continue;
    chain.add(FailoverCandidate(p, m));
  }
  return chain;
}

/// How a client-supplied model name resolves against the routing pool.
class ModelLookup {
  /// The requested name, Claude Code's `[1m]` suffix stripped.
  final String requested;

  /// The model id without a `<providerId>/` prefix.
  final String alias;

  /// Provider pinned by a `<providerId>/` prefix, if any.
  final ProviderConfig? provider;

  /// Every model of an **enabled** provider whose upstream id is [alias].
  final List<ModelInfo> matches;

  const ModelLookup({
    required this.requested,
    required this.alias,
    required this.provider,
    required this.matches,
  });

  /// The virtual router should handle it (`auto`, `auto:strong`, `<p>/auto` …).
  bool get isAuto => matches.isEmpty && AutoModel.matches(alias);

  /// Neither a known model nor an auto alias.
  bool get isUnknown => matches.isEmpty && !isAuto;
}

/// Resolves [requested] against the pool.
///
/// Order matters, because both forms contain a slash:
///  1. **exact upstream id** — `openai/gpt-4o` on OpenRouter is a model id,
///     never "model `gpt-4o` of the provider called `openai`";
///  2. **`<providerId>/<modelId>`** — pins one provider. This is how
///     `/v1/models` advertises an id that several providers share, so every
///     provider's copy stays independently selectable.
///
/// A real model always wins over the virtual one (a provider could literally
/// expose a model called `auto`).
ModelLookup lookupModel({
  required List<ModelInfo> models,
  required List<ProviderConfig> providers,
  required String requested,
}) {
  // Claude Code appends a `[1m]` context-window suffix to model names
  // (e.g. "model:free[1m]") — strip it for exact registry matching.
  final name = requested.trim().replaceFirst(RegExp(r'\[\d+m\]$'), '');

  ProviderConfig? byId(String id) {
    for (final p in providers) {
      if (p.id == id) return p;
    }
    return null;
  }

  final exact = <ModelInfo>[
    for (final m in models)
      if (m.id == name && byId(m.providerId) != null) m,
  ];
  if (exact.isNotEmpty) {
    return ModelLookup(
        requested: name, alias: name, provider: null, matches: exact);
  }

  final slash = name.indexOf('/');
  if (slash > 0) {
    final pinned = byId(name.substring(0, slash));
    if (pinned != null) {
      final rest = name.substring(slash + 1);
      return ModelLookup(
        requested: name,
        alias: rest,
        provider: pinned,
        matches: <ModelInfo>[
          for (final m in models)
            if (m.providerId == pinned.id && m.id == rest) m,
        ],
      );
    }
  }

  return ModelLookup(
      requested: name, alias: name, provider: null, matches: const []);
}

/// Claude tab state for one request: maps a Claude model name to the pool
/// models that actually answer it.
///
/// * no mapping and approval on → null (default routing stays untouched);
/// * mapping → the ordered `providerId|modelId` chain (failover between them),
///   with the row's own copies kept behind it as a safety net;
/// * approval off without a mapping → empty (the name answers nothing).
class ClaudeTargetResolver {
  final ClaudeModelSettings settings;
  const ClaudeTargetResolver(this.settings);

  List<ModelInfo>? resolve(
    String target, {
    required List<ModelInfo> claudeCopies,
    required List<ModelInfo> pool,
  }) {
    final mapped = settings.behindOf(target);
    final approved = settings.isApproved(target);
    if (mapped.isEmpty && approved) return null;
    if (mapped.isEmpty) return const [];
    final byKey = {for (final m in pool) m.key: m};
    final resolved = <ModelInfo>[
      // A mapped model that left the pool (provider removed, retired…) is
      // skipped instead of failing the whole request.
      for (final k in mapped) ?byKey[k],
    ];
    // The user's chain answers first, but the row's own copies stay behind it:
    // when every mapped model is transiently down (a busy gateway queue, a
    // 503), the request must still be answered by the real model instead of
    // failing outright with "all attempts failed".
    final out = [...resolved];
    final seen = {for (final m in resolved) m.key};
    for (final m in claudeCopies) {
      if (seen.add(m.key)) out.add(m);
    }
    return out.isEmpty ? claudeCopies : out;
  }
}

/// Resolves [requestedModel] into an ordered candidate chain.
///
/// **Explicit model** (`gpt-4o`, or `p2/gpt-4o` to pin one provider): the
/// request is answered by that model and nothing else. Every enabled provider
/// exposing the id is a candidate (a pinned id only ever uses its own
/// provider), but a *different* model — or another provider's key for a pinned
/// id — is never substituted: picking another model in the client has to
/// change what answers. Failover across models is what the virtual `auto`
/// model is for.
///
/// **Virtual `auto` model** (`auto`, `auto:strong`, `auto:fast`,
/// `<provider>/auto`) and **unknown names** (a stale client model name):
///  → [buildAutoChain] with a tier chosen by smart routing (or forced by the
///    alias), so **all providers' models stay reachable without the client
///    having to pick one**.
ChainResult buildChain({
  required List<ModelInfo> models,
  required List<ProviderConfig> providers,
  required String requestedModel,
  String? defaultModel,
  int maxCandidates = 6,
  int autoMaxCandidates = 10,
  bool smartTaskRouting = true,
  Map<String, dynamic>? requestBody,

  /// Models currently cooling down (repeated rate limits / timeouts). They
  /// are skipped for *auto* routing; an explicitly requested model is still
  /// honoured (only sorted behind its healthy copies).
  Set<String>? skipKeys,

  /// Claude tab state per target: approval + mapped `providerId|modelId`
  /// chain. Only consulted when an explicit Claude model is requested.
  ClaudeTargetResolver? claudeTargets,
}) {
  final chain = <FailoverCandidate>[];
  final seen = <String>{};

  ProviderConfig? providerById(String id) {
    for (final p in providers) {
      if (p.id == id) return p;
    }
    return null;
  }

  var cap = maxCandidates;
  void push(ProviderConfig p, ModelInfo m, {bool force = false}) {
    if (seen.contains(m.key)) return;
    if (!force && chain.length >= cap) return;
    seen.add(m.key);
    chain.add(FailoverCandidate(p, m));
  }

  bool skipped(ModelInfo m) => skipKeys?.contains(m.key) ?? false;

  final lookup =
      lookupModel(models: models, providers: providers, requested: requestedModel);
  final bare = lookup.alias;
  final forced = lookup.provider;

  if (lookup.matches.isNotEmpty) {
    // Explicit selection: exactly the requested model, on the provider(s) that
    // expose it. Provider order decides who answers first; a copy that is
    // cooling down goes last but is never dropped.
    final order = <String, int>{
      for (var i = 0; i < providers.length; i++) providers[i].id: i,
    };
    final candidates = [...lookup.matches]..sort((a, b) {
      final cool = (skipped(a) ? 1 : 0).compareTo(skipped(b) ? 1 : 0);
      if (cool != 0) return cool;
      return (order[a.providerId] ?? providers.length)
          .compareTo(order[b.providerId] ?? providers.length);
    });
    // Claude tab mapping: the name may be answered by other pool models
    // (an ordered failover chain) ahead of the provider's own copies, which
    // stay behind the mapped chain as a safety net.
    final target = ClaudeModels.groupKey(candidates.first);
    final claude = target == null
        ? null
        : claudeTargets?.resolve(target, claudeCopies: candidates, pool: models);
    if (claude != null) {
      if (claude.isEmpty) return ChainResult(chain: chain);
      final mapped = claude.where((m) => !skipped(m)).toList();
      for (final m in mapped.isEmpty ? claude : mapped) {
        final p = providerById(m.providerId);
        if (p != null) chain.add(FailoverCandidate(p, m));
      }
      return ChainResult(chain: chain);
    }
    // One advertised id stands for the whole Claude row: if the request names
    // an approved Claude model (possibly only one provider's spelling of it,
    // e.g. `claude-opus-5-5` while another provider exposes
    // `claude.opus.5.5`), answer with that row's copies as a failover chain.
    // A non-approved row, or a mapping, was handled above and is never widened.
    if (ClaudeModels.isClaude(candidates.first) &&
        target != null &&
        (claudeTargets == null || claudeTargets.settings.isApproved(target))) {
      final row = ClaudeModels.group(models)[target] ?? candidates;
      final enabledIds = {for (final p in providers) p.id};
      final rowCandidates = [
        ...row.where((m) => enabledIds.contains(m.providerId)),
      ]..sort((a, b) {
        final cool = (skipped(a) ? 1 : 0).compareTo(skipped(b) ? 1 : 0);
        if (cool != 0) return cool;
        return (order[a.providerId] ?? providers.length)
            .compareTo(order[b.providerId] ?? providers.length);
      });
      if (rowCandidates.isNotEmpty) {
        for (final m in rowCandidates) {
          final p = providerById(m.providerId);
          if (p != null) chain.add(FailoverCandidate(p, m));
        }
        return ChainResult(chain: chain);
      }
    }
    for (final m in candidates) {
      final p = providerById(m.providerId);
      if (p != null) chain.add(FailoverCandidate(p, m));
    }
    return ChainResult(chain: chain);
  }

  final wantsAuto = lookup.isAuto;
  final unknownModel = lookup.isUnknown;

  // How big the prompt is: an `auto` chain must start with models whose
  // context window can actually hold it, not with a small free model that
  // answers 400 to every large agentic request.
  final promptTokens =
      requestBody == null ? 0 : AutoChain.estimateRequestTokens(requestBody);

  if (wantsAuto || (unknownModel && (defaultModel == null || defaultModel.isEmpty))) {
    // Virtual model (and unknown models without a configured default):
    // rank every enabled provider's models by capability + cost.
    AutoPlan plan;
    ModelTier? target;
    var forcedTier = false;
    final pinned = AutoModel.forcedTier(bare);
    if (pinned != null) {
      target = pinned;
      forcedTier = true;
      plan = AutoPlan(
        complexity: TaskComplexity.complex,
        targetTier: pinned,
        reason: 'tier pinned by "$bare"',
      );
    } else if (smartTaskRouting && requestBody != null) {
      plan = TaskRouter.assess(requestBody);
      target = plan.targetTier;
    } else {
      plan = const AutoPlan(
        complexity: TaskComplexity.complex,
        targetTier: ModelTier.strong,
        reason: 'smart routing off — strongest first',
      );
      target = ModelTier.strong;
    }
    final autoChain = buildAutoChain(
      models: models,
      providers: providers,
      targetTier: target,
      forcedProvider: forced,
      maxCandidates: autoMaxCandidates,
      minContext: promptTokens,
      skipKeys: skipKeys,
    );
    return ChainResult(
      chain: autoChain,
      auto: AutoDecision(
          targetTier: target, tierForced: forcedTier, plan: plan),
    );
  }

  // Unknown model with a configured default: known-good default first, then
  // the smart auto chain behind it (so a stale Claude Code model name still
  // reaches every provider instead of 404-ing). Resolved with the same rules
  // as a request, so a `<providerId>/<modelId>` default stays pinned.
  final defaultLookup = lookupModel(
      models: models, providers: providers, requested: defaultModel ?? '');
  if (defaultLookup.matches.isNotEmpty) {
    final first = defaultLookup.matches.first;
    final p = providerById(first.providerId);
    if (p != null) push(p, first);
  }
  cap = autoMaxCandidates;
  final plan = smartTaskRouting && requestBody != null
      ? TaskRouter.assess(requestBody)
      : const AutoPlan(
          complexity: TaskComplexity.complex,
          targetTier: ModelTier.strong,
          reason: 'smart routing off — strongest first',
        );
  for (final c in buildAutoChain(
    models: models,
    providers: providers,
    targetTier: plan.targetTier,
    forcedProvider: forced,
    maxCandidates: autoMaxCandidates,
    minContext: promptTokens,
    skipKeys: skipKeys,
  )) {
    push(c.provider, c.model);
  }
  return ChainResult(
    chain: chain,
    auto: AutoDecision(
        targetTier: plan.targetTier, tierForced: false, plan: plan),
  );
}

/// Backwards-compatible helper: just the candidate list.
List<FailoverCandidate> buildFailoverChain({
  required List<ModelInfo> models,
  required List<ProviderConfig> providers,
  required String requestedModel,
  String? defaultModel,
  int maxCandidates = 6,
  bool smartTaskRouting = true,
  Map<String, dynamic>? requestBody,
}) =>
    buildChain(
      models: models,
      providers: providers,
      requestedModel: requestedModel,
      defaultModel: defaultModel,
      maxCandidates: maxCandidates,
      smartTaskRouting: smartTaskRouting,
      requestBody: requestBody,
    ).chain;

class ChatOutcome {
  final int statusCode;
  final String? contentType;
  final Stream<List<int>>? stream;
  final List<int>? bytes;
  final Map<String, String> headers;
  final String? providerId;
  final String? modelId;
  final int attempts;
  final List<String> attemptLog;
  final String? error;

  const ChatOutcome({
    required this.statusCode,
    this.contentType,
    this.stream,
    this.bytes,
    this.headers = const {},
    this.providerId,
    this.modelId,
    required this.attempts,
    this.attemptLog = const [],
    this.error,
  });

  bool get isStream => stream != null;

  factory ChatOutcome.error(
    int code,
    String message, {
    int attempts = 0,
    List<String> attemptLog = const [],
    String? providerId,
    String? modelId,
    List<int>? bodyBytes,
    String? contentType,
  }) =>
      ChatOutcome(
        statusCode: code,
        error: message,
        attempts: attempts,
        attemptLog: attemptLog,
        providerId: providerId,
        modelId: modelId,
        bytes: bodyBytes,
        contentType: contentType,
      );
}

/// The heart of the proxy: resolves the requested model, injects provider
/// credentials, forwards the request and fails over on
/// 401/403/404/408/429/5xx/timeout/network errors.
///
/// A failure never interrupts the client while it can still be repaired:
/// * before anything has reached the client (status error, timeout, broken
///   body, or a stream that dies / carries an error object / stalls before its
///   first content event) the **next model is tried transparently** —
///   same request, same response, only `x-proxy-attempt` tells;
/// * once content is streaming the model cannot be swapped any more; the
///   break is surfaced as a real error frame (never a fake `message_stop`)
///   and the model is cooled down so the client's retry lands on the next one.
///
/// Every attempt also feeds the health bookkeeping: a model answering "no
/// longer free / discontinued" is **retired** right away (when
/// [autoRetire] is on), repeated rate limits / timeouts cool it down, and a
/// success clears both.
class ChatProxyCore {
  ChatProxyCore({
    required this.registry,
    required this.enabledProviders,
    required this.defaultModel,
    required this.upstream,
    required this.logs,
    bool Function()? smartTaskRouting,
    int Function()? autoMaxCandidates,
    bool Function()? autoRetire,
    ClaudeModelSettings Function()? claudeModels,
  })  : smartTaskRouting = smartTaskRouting ?? (() => true),
        autoMaxCandidates = autoMaxCandidates ?? (() => 10),
        autoRetire = autoRetire ?? (() => true),
        claudeModels = claudeModels ?? (() => const ClaudeModelSettings());

  final ModelRegistry registry;
  final List<ProviderConfig> Function() enabledProviders;
  final String? Function() defaultModel;
  final UpstreamClient upstream;
  final LogService logs;

  /// Classify each request and start small for trivial tasks (`auto` only).
  final bool Function() smartTaskRouting;

  /// How many models the `auto` chain may try before giving up.
  final int Function() autoMaxCandidates;

  /// Retire models that answer "payment required / no longer free / gone".
  final bool Function() autoRetire;

  /// Claude tab approval + mapping (what answers behind each Claude name).
  final ClaudeModelSettings Function() claudeModels;

  /// How long an `auto` streaming attempt may wait for the upstream to start
  /// answering before the next candidate is tried. A gateway that accepts the
  /// connection and then hangs would otherwise stall the whole request for the
  /// full [connectTimeout] (90 s) while other models are ready to answer.
  static const Duration autoAttemptTimeout = Duration(seconds: 45);

  /// Total time an `auto` request may spend *before* any content arrived
  /// looking for a candidate that answers. Once a candidate starts streaming
  /// this budget no longer applies. Keeps a dead pool from hanging a client
  /// for minutes instead of returning a retryable error.
  static const Duration autoPreContentBudget = Duration(seconds: 150);

  /// Provider-level warnings (account limit / bad key) are logged once per
  /// provider per 10 minutes instead of once per attempt.
  final Map<String, DateTime> _providerWarnings = {};

  void _warnProvider(ProviderConfig p, String message) {
    final last = _providerWarnings[p.id];
    final now = DateTime.now();
    if (last != null && now.difference(last) < const Duration(minutes: 10)) {
      return;
    }
    _providerWarnings[p.id] = now;
    logs.error(LogCategory.provider, '${p.name}: $message');
  }

  Future<ChatOutcome> chat(
    Map<String, dynamic> body, {
    required Duration connectTimeout,
    required Duration bodyTimeout,
  }) async {
    final providers = enabledProviders();
    final requested = (body['model'] ?? '').toString();
    final wantStream = body['stream'] == true;
    final result = buildChain(
      models: registry.snapshot,
      providers: providers,
      requestedModel: requested,
      defaultModel: defaultModel(),
      autoMaxCandidates: autoMaxCandidates(),
      smartTaskRouting: smartTaskRouting(),
      requestBody: body,
      skipKeys: registry.coolingDownKeys,
      claudeTargets: ClaudeTargetResolver(claudeModels()),
    );
    final chain = result.chain;
    final auto = result.auto;
    if (auto != null) {
      logs.info(
          LogCategory.request,
          'auto · "$requested" → ${auto.plan} · ${chain.length} candidate(s): '
          '${chain.take(4).map((c) => '${c.provider.id}/${c.model.id}').join(', ')}'
          '${chain.length > 4 ? ' …' : ''}');
    }
    if (chain.isEmpty) {
      return ChatOutcome.error(
        404,
        'No models are currently available. Enable a provider and sync models first.',
      );
    }

    final attemptLines = <String>[];
    // After an account-level limit or a rejected key, every other model of that
    // provider answers the same way — leave them for another request and move
    // on to the next provider instead of burning its limited quota.
    final blockedProviders = <String>{};
    var attempted = 0;
    var lastStatus = 0;
    String? lastSnippet;

    // The virtual `auto` model is a pool of independent upstreams: one of them
    // answering 400 (context too long, tools unsupported, a dead channel, a
    // generic gateway wrapper…) says nothing about the next one. Only an
    // explicitly selected single model keeps the old pass-the-400-through
    // behaviour; `auto` (and any chain with another candidate behind it)
    // always fails over instead of surfacing a fatal client error.
    final failoverAnyError = auto != null || chain.length > 1;
    final attemptTimeout = auto != null && wantStream &&
            connectTimeout > autoAttemptTimeout
        ? autoAttemptTimeout
        : connectTimeout;
    final budget = Stopwatch()..start();

    for (var i = 0; i < chain.length; i++) {
      final cand = chain[i];
      if (blockedProviders.contains(cand.provider.id)) continue;
      if (auto != null && budget.elapsed >= autoPreContentBudget) {
        final line = _attemptLine(
            i, chain.length, cand, 'pre-content budget exhausted', budget.elapsedMilliseconds);
        attemptLines.add(line);
        logs.warn(LogCategory.request,
            '$line — ${autoPreContentBudget.inSeconds}s spent without an answer, stopping');
        break;
      }
      attempted++;
      final sw = Stopwatch()..start();
      http.StreamedResponse resp;
      try {
        resp = await upstream.sendChat(
          cand.provider,
          cand.model.id,
          body,
          timeout: attemptTimeout,
        );
      } on TimeoutException {
        final line = _attemptLine(i, chain.length, cand, 'timeout', sw.elapsedMilliseconds);
        attemptLines.add(line);
        logs.warn(LogCategory.request, '$line — failing over');
        registry.recordTransientFailure(cand.model.key, 'timeout');
        continue;
      } catch (e) {
        final line = _attemptLine(i, chain.length, cand, 'network error', sw.elapsedMilliseconds);
        attemptLines.add(line);
        logs.warn(LogCategory.request, '$line — $e — failing over');
        registry.recordTransientFailure(cand.model.key, 'network error');
        continue;
      }

      final ttfbMs = sw.elapsedMilliseconds;
      final status = resp.statusCode;

      if (status >= 200 && status < 300) {
        if (wantStream) {
          // HTTP 200 is not a success yet: the upstream may still report a cut
          // token / exhausted quota / dead key as an error object *inside* the
          // stream, or close / stall it. Nothing has reached the client so far,
          // so the guard reads up to the first content event and a failure
          // here fails over to the next model transparently.
          final guard = SseStreamGuard(
            resp.stream,
            idleTimeout: bodyTimeout,
            // For `auto`, do not let a gateway that opened the stream and then
            // went silent hold the request for the full idle timeout — give
            // up on it quickly and let the next candidate answer.
            probeBudget: auto != null && bodyTimeout > autoAttemptTimeout
                ? autoAttemptTimeout
                : null,
            onErrorFrame: (text, code) {
              logs.warn(
                  LogCategory.request,
                  '${cand.provider.name} · ${cand.model.id}: error frame after content '
                  'started (HTTP $code) — ${UpstreamClient.snippet(text)}');
              _applyFailure(
                  cand,
                  FailureClassifier.classify(status: code, body: text),
                  code,
                  text,
                  blockedProviders);
            },
            onBreak: (reason) {
              logs.error(
                  LogCategory.request,
                  '${cand.provider.name} · ${cand.model.id}: stream broke after '
                  '${sw.elapsedMilliseconds}ms — $reason');
              registry.recordStreamBreak(cand.model.key, 'stream broke: $reason');
            },
          );
          final probe = await guard.probe();
          if (!probe.ok) {
            final kind = probe.problem == StreamProblem.errorFrame
                ? FailureClassifier.classify(
                    status: probe.errorStatus ?? 500,
                    body: probe.errorText ?? '')
                : FailureKind.transient;
            final label = switch (probe.problem) {
              StreamProblem.errorFrame =>
                'in-stream HTTP ${probe.errorStatus ?? 500}',
              StreamProblem.broke => 'stream broke',
              StreamProblem.stalled =>
                'stalled (no content for ${bodyTimeout.inSeconds}s)',
              StreamProblem.empty => 'empty stream',
              null => 'error',
            };
            final line = _attemptLine(
                i, chain.length, cand, label, sw.elapsedMilliseconds);
            attemptLines.add(line);
            final detail = probe.errorText != null
                ? ' (${UpstreamClient.snippet(probe.errorText!)})'
                : '';
            logs.warn(LogCategory.request, '$line — failing over$detail');
            if (!kind.retryable && !failoverAnyError) {
              return ChatOutcome.error(
                probe.errorStatus ?? 502,
                'Upstream returned $label: ${probe.errorText ?? ''}',
                attempts: attempted,
                attemptLog: attemptLines,
                providerId: cand.provider.id,
                modelId: cand.model.id,
                bodyBytes: utf8.encode(probe.errorText ?? ''),
                contentType: 'application/json; charset=utf-8',
              );
            }
            _applyFailure(cand, kind, probe.errorStatus ?? 500,
                probe.errorText ?? '', blockedProviders);
            continue;
          }
          registry.recordSuccess(cand.model.key);
          logs.requestLog(
            provider: cand.provider.name,
            model: cand.model.id,
            status: status,
            latencyMs: sw.elapsedMilliseconds,
            attempt: i + 1,
            total: chain.length,
            streaming: true,
          );
          return ChatOutcome(
            statusCode: status,
            contentType: 'text/event-stream; charset=utf-8',
            stream: guard.follow(),
            headers: _proxyHeaders(cand, i + 1, auto),
            providerId: cand.provider.id,
            modelId: cand.model.id,
            attempts: attempted,
            attemptLog: attemptLines,
          );
        }
        List<int> bytes;
        try {
          bytes = await resp.stream.toBytes().timeout(bodyTimeout);
        } on TimeoutException {
          final line = _attemptLine(
              i, chain.length, cand, 'body timeout', sw.elapsedMilliseconds);
          attemptLines.add(line);
          logs.warn(LogCategory.request, '$line — failing over');
          registry.recordTransientFailure(cand.model.key, 'body timeout');
          continue;
        } catch (e) {
          final line = _attemptLine(
              i, chain.length, cand, 'body broke: $e', sw.elapsedMilliseconds);
          attemptLines.add(line);
          logs.warn(LogCategory.request, '$line — failing over');
          registry.recordTransientFailure(cand.model.key, 'body broke: $e');
          continue;
        }
        // Some gateways answer HTTP 200 with an error object instead of a
        // completion — treat it exactly like the status it should have sent.
        final embedded = _embeddedError(bytes);
        if (embedded != null) {
          final (errText, errStatus) = embedded;
          final kind = FailureClassifier.classify(status: errStatus, body: errText);
          final line = _attemptLine(i, chain.length, cand,
              'HTTP 200 with error object ($errStatus)', sw.elapsedMilliseconds);
          attemptLines.add(line);
          logs.warn(LogCategory.request,
              '$line — failing over (${UpstreamClient.snippet(errText)})');
          if (!kind.retryable && !failoverAnyError) {
            return ChatOutcome.error(
              errStatus,
              'Upstream returned an error object: ${UpstreamClient.snippet(errText)}',
              attempts: attempted,
              attemptLog: attemptLines,
              providerId: cand.provider.id,
              modelId: cand.model.id,
              bodyBytes: bytes,
              contentType: resp.headers['content-type'] ?? 'application/json',
            );
          }
          _applyFailure(cand, kind, errStatus, errText, blockedProviders);
          continue;
        }
        registry.recordSuccess(cand.model.key);
        logs.requestLog(
          provider: cand.provider.name,
          model: cand.model.id,
          status: status,
          latencyMs: sw.elapsedMilliseconds,
          attempt: i + 1,
          total: chain.length,
        );
        return ChatOutcome(
          statusCode: status,
          contentType: resp.headers['content-type'] ?? 'application/json',
          bytes: bytes,
          headers: _proxyHeaders(cand, i + 1, auto),
          providerId: cand.provider.id,
          modelId: cand.model.id,
          attempts: attempted,
          attemptLog: attemptLines,
        );
      }

      // Error status: capture body, decide passthrough vs failover.
      final errText = await _drain(resp);
      lastStatus = status;
      lastSnippet = UpstreamClient.snippet(errText);

      // A 400 that clearly indicates context/token overflow IS model-specific
      // (e.g. Claude Code's huge system prompt vs a small free model) — retry
      // the next candidate. Other 400s are malformed requests → passthrough.
      final kind = FailureClassifier.classify(status: status, body: errText);
      final retryable = kind.retryable;
      if (!retryable && !failoverAnyError) {
        logs.warn(LogCategory.request, _attemptLine(i, chain.length, cand, 'HTTP $status', ttfbMs));
        return ChatOutcome.error(
          status,
          'Upstream returned HTTP $status: $lastSnippet',
          attempts: attempted,
          attemptLog: attemptLines,
          providerId: cand.provider.id,
          modelId: cand.model.id,
          bodyBytes: utf8.encode(errText),
          contentType: resp.headers['content-type'] ?? 'application/json',
        );
      }
      final line = _attemptLine(i, chain.length, cand, 'HTTP $status', ttfbMs);
      attemptLines.add(line);
      logs.warn(LogCategory.request, '$line — failing over ($lastSnippet)');

      _applyFailure(cand, kind, status, errText, blockedProviders);
    }

    return ChatOutcome.error(
      502,
      'All $attempted failover attempt(s) failed.'
      ' Last status: HTTP $lastStatus${lastSnippet != null ? ' — $lastSnippet' : ''}',
      attempts: attempted,
      attemptLog: attemptLines,
    );
  }

  Map<String, String> _proxyHeaders(
    FailoverCandidate cand,
    int attempt, [
    AutoDecision? auto,
  ]) =>
      {
        'x-proxy-provider': cand.provider.id,
        'x-proxy-model': cand.model.id,
        'x-proxy-attempt': '$attempt',
        if (auto != null) ...{
          'x-proxy-auto-tier': auto.targetTier.label,
          'x-proxy-auto-task': auto.plan.complexity.label,
        },
      };

  /// Health bookkeeping for one refused attempt — retire / cool down / block
  /// the provider, depending on who is to blame (see [FailureClassifier]).
  void _applyFailure(
    FailoverCandidate cand,
    FailureKind kind,
    int status,
    String errText,
    Set<String> blockedProviders,
  ) {
    switch (kind) {
      case FailureKind.notFree:
        if (autoRetire()) {
          registry.retire(
            cand.provider.id,
            cand.model.id,
            FailureClassifier.describe(kind, status, errText),
          );
        } else {
          registry.recordTransientFailure(
              cand.model.key, FailureClassifier.describe(kind, status, errText));
        }
      case FailureKind.accountLimit:
        _warnProvider(cand.provider,
            'account limit / billing — ${UpstreamClient.snippet(errText)}');
        blockedProviders.add(cand.provider.id);
      case FailureKind.auth:
        _warnProvider(cand.provider,
            'rejected the API key (HTTP $status) — check the key in Providers');
        blockedProviders.add(cand.provider.id);
      case FailureKind.transient:
      case FailureKind.badRequest:
        registry.recordTransientFailure(
            cand.model.key, FailureClassifier.describe(kind, status, errText));
    }
  }

  /// A 200 whose body is an error object (`{"error": …}`) rather than a
  /// completion: returns the body and the HTTP status it implies, else null.
  (String, int)? _embeddedError(List<int> bytes) {
    try {
      final text = utf8.decode(bytes);
      final decoded = jsonDecode(text);
      if (decoded is Map && isErrorObject(decoded)) {
        return (text, SseStreamGuard.inferErrorStatus(decoded));
      }
    } catch (_) {}
    return null;
  }

  String _attemptLine(
      int attempt, int total, FailoverCandidate c, String result, int ms) {
    return 'attempt ${attempt + 1}/$total · ${c.provider.name} · ${c.model.id}'
        ' · $result · ${formatLatency(ms)}';
  }

  Future<String> _drain(http.StreamedResponse resp) async {
    try {
      return await resp.stream.bytesToString().timeout(const Duration(seconds: 15));
    } catch (_) {
      return '';
    }
  }
}
