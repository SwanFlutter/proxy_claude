import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:proxy_claude/core/failure_classifier.dart';
import 'package:proxy_claude/core/model_router.dart';
import 'package:proxy_claude/models/model_info.dart';
import 'package:proxy_claude/models/provider_config.dart';
import 'package:proxy_claude/models/settings.dart';
import 'package:proxy_claude/services/chat_proxy_core.dart';
import 'package:proxy_claude/services/health_service.dart';
import 'package:proxy_claude/services/log_service.dart';
import 'package:proxy_claude/services/model_registry.dart';
import 'package:proxy_claude/services/tunnel_manager.dart';
import 'package:proxy_claude/services/upstream_client.dart';

ModelInfo _m(
  String id,
  String pid, {
  bool free = true,
  int? ctx,
  int? created,
  DateTime? firstSeen,
  DateTime? lastProbeAt,
}) =>
    ModelInfo(
      id: id,
      providerId: pid,
      providerName: pid.toUpperCase(),
      isFree: free,
      contextLength: ctx,
      created: created,
      firstSeen: firstSeen,
      lastProbeAt: lastProbeAt,
      lastSeen: DateTime(2026, 11, 29),
    );

ProviderConfig _p(String id, {bool custom = false}) => ProviderConfig(
      id: id,
      name: id.toUpperCase(),
      preset: custom ? ProviderPreset.custom : ProviderPreset.openRouter,
      baseUrl: 'https://$id.invalid/v1',
      modelsPath: '/models',
      chatPath: '/chat/completions',
      enabled: true,
      assumeAllFree: false,
      apiKey: 'k-$id',
    );

http.StreamedResponse _resp(int status, [String body = '']) =>
    http.StreamedResponse(
      Stream.value(utf8.encode(body)),
      status,
      headers: {'content-type': 'application/json'},
    );

String _messages(LogService logs) =>
    logs.entries.map((e) => e.message).join('\n');

void main() {
  group('FailureClassifier', () {
    FailureKind c(int status, String body) =>
        FailureClassifier.classify(status: status, body: body);

    test('"no longer free" answers retire the model', () {
      expect(c(402, ''), FailureKind.notFree);
      expect(c(403, 'This model is no longer free. Upgrade to a paid plan.'),
          FailureKind.notFree);
      expect(c(404, 'No endpoints found for vendor/model:free'),
          FailureKind.notFree);
      expect(c(404, '{"error":{"message":"Model deprecated"}}'),
          FailureKind.notFree);
      expect(c(404, ''), FailureKind.notFree);
      expect(c(410, 'gone'), FailureKind.notFree);
    });

    test('rate limits, timeouts and 5xx are transient', () {
      expect(c(429, 'Rate limit exceeded: free-models-per-day'), FailureKind.transient);
      expect(c(408, ''), FailureKind.transient);
      expect(c(500, 'internal error'), FailureKind.transient);
      expect(c(503, 'upstream overloaded'), FailureKind.transient);
      expect(
          c(400, 'prompt is too long: 250000 tokens > maximum context length'),
          FailureKind.transient,
          reason: 'context overflow is model-specific for this request only');
    });

    test('account / key problems are never blamed on the model', () {
      expect(c(403, 'You exceeded your current quota, insufficient_quota'),
          FailureKind.accountLimit);
      expect(c(401, 'invalid api key'), FailureKind.auth);
      expect(c(403, 'Forbidden'), FailureKind.auth);
    });

    test('malformed requests are passed through, including wrong paths', () {
      expect(c(400, 'messages: field required'), FailureKind.badRequest);
      expect(c(422, 'invalid parameter'), FailureKind.badRequest);
      expect(c(404, 'Invalid URL (POST /v1/chat/completion)'),
          FailureKind.badRequest,
          reason: 'a misconfigured custom path must not retire the catalogue');
    });

    test('a model that cannot be served is retried, not passed through', () {
      expect(
          c(
              400,
              '{"error":{"code":"no_available_channel","message":"The model '
              'lfm-2.5-2.6b-free cannot be served at the moment."}}'),
          FailureKind.transient);
      expect(c(400, 'Model temporarily unavailable, try again later'),
          FailureKind.transient);
      expect(
          c(
              400,
              '{"error":{"message":"Upstream model request failed (HTTP 400, '
              'ref: 6b8c04a6). Please try again.","type":"upstream_error",'
              '"code":"upstream_failed"}}'),
          FailureKind.transient,
          reason: 'a generic gateway wrapper is not a malformed request');
    });

    test('an explicit account limit is account-wide, even on 429', () {
      expect(
          c(
              429,
              'Sorry, to prevent abuse of free resources, accounts that have '
              'not been recharged can only try 10 times. You can increase the '
              'free quota after recharging; https://console.aihubmix.com/topup'),
          FailureKind.accountLimit);
      expect(c(429, 'Rate limit exceeded: free-models-per-day'),
          FailureKind.transient);
    });

    test('retryability follows the kind', () {
      expect(FailureKind.badRequest.retryable, isFalse);
      for (final k in FailureKind.values.where((k) => k != FailureKind.badRequest)) {
        expect(k.retryable, isTrue, reason: k.name);
      }
      expect(FailureKind.notFree.retiresModel, isTrue);
      expect(FailureKind.transient.retiresModel, isFalse);
      expect(FailureKind.accountLimit.retiresModel, isFalse);
    });
  });

  group('ModelRegistry — retire / restore / cooldown', () {
    late LogService logs;
    late Directory tmp;
    late ModelRegistry registry;

    setUp(() {
      logs = LogService();
      tmp = Directory.systemTemp.createTempSync('registry_test');
      registry = ModelRegistry(logs, cacheDir: tmp.path);
      registry.replaceProviderModels('p1', [
        _m('old:free', 'p1'),
        _m('new:free', 'p1'),
      ]);
    });

    tearDown(() async {
      // `retire()` persists in the background; let it finish before deleting.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      tmp.deleteSync(recursive: true);
    });

    test('retire removes the model from the pool and records why', () {
      expect(registry.retire('p1', 'old:free', 'HTTP 404 — gone'), isTrue);
      expect(registry.resolveAny('old:free'), isNull);
      expect(registry.count, 1);
      expect(registry.isRetired('p1', 'old:free'), isTrue);
      expect(registry.retired.single.reason, contains('404'));
      expect(_messages(logs), contains('retired old:free'));
      // Idempotent while the window is open.
      expect(registry.retire('p1', 'old:free', 'again'), isFalse);
    });

    test('admit holds retired models back from the next sync for a day', () {
      final at = DateTime(2026, 11, 29, 12);
      registry.retire('p1', 'old:free', 'gone', now: at, persist: false);

      final sameDay = registry.admit('p1', [_m('old:free', 'p1'), _m('new:free', 'p1')], now: at.add(const Duration(hours: 1)));
      expect(sameDay.map((m) => m.id), ['new:free']);

      final nextDay = registry.admit('p1', [_m('old:free', 'p1'), _m('new:free', 'p1')], now: at.add(const Duration(hours: 25)));
      expect(nextDay.map((m) => m.id), containsAll(['old:free', 'new:free']));
      expect(registry.isRetired('p1', 'old:free', now: at.add(const Duration(hours: 25))), isFalse,
          reason: 'the window elapsed — the model is re-admitted and gets probed again');
    });

    test('restore puts a model back', () {
      registry.retire('p1', 'old:free', 'gone', persist: false);
      registry.restore('p1', 'old:free', model: _m('old:free', 'p1'));
      expect(registry.resolveAny('old:free'), isNotNull);
      expect(registry.retiredCount, 0);
    });

    test('retired list survives persist + load', () async {
      registry.retire('p1', 'old:free', 'HTTP 404 — gone', persist: false);
      await registry.persistCache();

      final fresh = ModelRegistry(LogService(), cacheDir: tmp.path);
      await fresh.loadCache();
      expect(fresh.count, 1);
      expect(fresh.retiredCount, 1);
      expect(fresh.isRetired('p1', 'old:free'), isTrue);
    });

    test('transient failures cool a model down but never remove it', () {
      // routable() reads the real clock, so the streak must start now.
      final t0 = DateTime.now();
      registry.recordTransientFailure('p1|old:free', 'HTTP 429', now: t0);
      expect(registry.isCoolingDown('p1|old:free', now: t0), isFalse,
          reason: 'one hiccup is not a pattern');

      registry.recordTransientFailure('p1|old:free', 'HTTP 429', now: t0);
      expect(registry.isCoolingDown('p1|old:free', now: t0), isTrue);
      expect(registry.routable.map((m) => m.id), ['new:free']);
      expect(registry.resolveAny('old:free'), isNotNull);

      expect(registry.isCoolingDown('p1|old:free', now: t0.add(ModelRegistry.cooldown)), isFalse,
          reason: 'the cooldown expires');
      registry.recordTransientFailure('p1|old:free', 'HTTP 429', now: t0);
      registry.recordTransientFailure('p1|old:free', 'HTTP 429', now: t0);
      registry.recordSuccess('p1|old:free');
      registry.recordTransientFailure('p1|old:free', 'HTTP 429', now: t0);
      expect(registry.isCoolingDown('p1|old:free', now: t0), isFalse,
          reason: 'a success resets the streak');
    });

    test('routable falls back to everything when all models cool down', () {
      final t0 = DateTime(2026, 11, 29, 12);
      for (final m in registry.snapshot) {
        registry.recordTransientFailure(m.key, 'x', now: t0);
        registry.recordTransientFailure(m.key, 'x', now: t0);
      }
      expect(registry.routable.length, 2);
    });

    test('firstSeen / created / probe info survive a re-sync', () {
      final first = DateTime(2026, 6, 1);
      registry.replaceProviderModels('p2', [_m('x:free', 'p2', created: 1700000000, firstSeen: first, lastProbeAt: first)]);
      // The provider's listing knows nothing about firstSeen / probe state.
      registry.replaceProviderModels('p2', [_m('x:free', 'p2')]);
      final kept = registry.find('p2', 'x:free')!;
      expect(kept.firstSeen, first);
      expect(kept.created, 1700000000, reason: 'release date is carried over when the listing omits it');
      expect(kept.lastProbeAt, first);
      // A newer release date from the listing wins.
      registry.replaceProviderModels('p2', [_m('x:free', 'p2', created: 1800000000)]);
      expect(registry.find('p2', 'x:free')!.created, 1800000000);
    });

    test('syncAll does not re-add a model that was retired', () async {
      final client = MockClient((req) async => http.Response(
            jsonEncode({
              'data': [
                {'id': 'old:free'},
                {'id': 'new:free'},
              ]
            }),
            200,
            headers: {'content-type': 'application/json'},
          ));
      final openrouter = ProviderConfig(
        id: 'p1',
        name: 'P1',
        preset: ProviderPreset.openRouter,
        baseUrl: 'https://p1.invalid/api/v1',
        modelsPath: '/models',
        chatPath: '/chat/completions',
        enabled: true,
        assumeAllFree: false,
        apiKey: 'k',
      );
      registry.retire('p1', 'old:free', 'HTTP 404', persist: false);

      final report = await registry.syncAll([openrouter], upstream: UpstreamClient(client), persist: false);

      expect(report.entries.single.modelCount, 1);
      expect(registry.resolveAny('old:free'), isNull);
      expect(registry.resolveAny('new:free'), isNotNull);
      expect(_messages(logs), contains('retired model(s) held back'));
    });
  });

  group('ModelHealthService', () {
    late LogService logs;
    late Directory tmp;
    late ModelRegistry registry;

    setUp(() {
      logs = LogService();
      tmp = Directory.systemTemp.createTempSync('health_test');
      registry = ModelRegistry(logs, cacheDir: tmp.path);
    });

    tearDown(() async {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      tmp.deleteSync(recursive: true);
    });

    test('due() selects never-probed and stale models only', () {
      final now = DateTime(2026, 11, 29, 12);
      final models = [
        _m('fresh', 'p1'),
        _m('probed-today', 'p1', lastProbeAt: now.subtract(const Duration(hours: 3))),
        _m('probed-yesterday', 'p1', lastProbeAt: now.subtract(const Duration(hours: 25))),
      ];
      expect(ModelHealthService.due(models, now: now).map((m) => m.id),
          ['fresh', 'probed-yesterday']);
    });

    test('a dead free model is retired; healthy and rate-limited ones stay', () async {
      final p = _p('p1');
      registry.replaceProviderModels('p1', [
        _m('alive:free', 'p1'),
        _m('dead:free', 'p1'),
        _m('paid-now:free', 'p1'),
        _m('busy:free', 'p1'),
      ]);
      final client = MockClient.streaming((req, bodyStream) async {
        final body = jsonDecode(await bodyStream.bytesToString()) as Map<String, dynamic>;
        switch (body['model']) {
          case 'alive:free':
            return _resp(200, jsonEncode({'id': 'ok', 'choices': []}));
          case 'dead:free':
            return _resp(404, '{"error":{"message":"No endpoints found for p1/dead:free"}}');
          case 'paid-now:free':
            return _resp(402, '{"error":{"message":"Payment required"}}');
          case 'busy:free':
            return _resp(429, '{"error":{"message":"Rate limit exceeded"}}');
        }
        return _resp(500);
      });

      final results = await ModelHealthService(registry: registry, upstream: UpstreamClient(client), logs: logs)
          .probeProvider(p);

      final byId = {for (final r in results) r.model.id: r};
      expect(byId['alive:free']!.outcome, ProbeOutcome.ok);
      expect(byId['dead:free']!.outcome, ProbeOutcome.notFree);
      expect(byId['dead:free']!.retired, isTrue);
      expect(byId['paid-now:free']!.outcome, ProbeOutcome.notFree);
      expect(byId['busy:free']!.outcome, ProbeOutcome.transient);
      expect(byId['busy:free']!.retired, isFalse);

      expect(registry.resolveAny('dead:free'), isNull);
      expect(registry.resolveAny('paid-now:free'), isNull);
      expect(registry.resolveAny('alive:free'), isNotNull);
      expect(registry.resolveAny('busy:free'), isNotNull);
      expect(registry.find('p1', 'alive:free')!.lastProbeAt, isNotNull);
      expect(registry.find('p1', 'busy:free')!.lastFailureReason, contains('429'));
      expect(_messages(logs), contains('Health probe · P1: 1 ok · 2 retired · 1 rate-limited / slow'));
    });

    test('every model answering the same status is a provider problem — nothing retired', () async {
      final p = _p('p1', custom: true);
      registry.replaceProviderModels('p1', [_m('a', 'p1'), _m('b', 'p1'), _m('c', 'p1')]);
      final client = MockClient.streaming((req, bodyStream) async {
        await bodyStream.bytesToString();
        return _resp(404, '{"error":"Not found"}');
      });

      final results = await ModelHealthService(registry: registry, upstream: UpstreamClient(client), logs: logs)
          .probeProvider(p);

      expect(results.every((r) => r.outcome == ProbeOutcome.notFree), isTrue);
      expect(results.every((r) => !r.retired), isTrue);
      expect(registry.count, 3);
      expect(_messages(logs), contains('provider-wide'));
      expect(_messages(logs), contains('check the API key / plan / base URL'));
    });

    test('retire=false only reports', () async {
      final p = _p('p1');
      registry.replaceProviderModels('p1', [_m('dead:free', 'p1'), _m('alive:free', 'p1')]);
      final client = MockClient.streaming((req, bodyStream) async {
        final body = jsonDecode(await bodyStream.bytesToString()) as Map<String, dynamic>;
        if (body['model'] == 'dead:free') return _resp(404, 'No endpoints found');
        return _resp(200, '{"id":"ok","choices":[]}');
      });
      final results = await ModelHealthService(registry: registry, upstream: UpstreamClient(client), logs: logs)
          .probeProvider(p, retire: false);
      expect(results.where((r) => r.outcome == ProbeOutcome.notFree).length, 1);
      expect(registry.resolveAny('dead:free'), isNotNull);
    });

    test('timeouts count as transient', () async {
      final p = _p('p1');
      registry.replaceProviderModels('p1', [_m('slow:free', 'p1')]);
      // Never answers: `sendChat` gives up after its timeout.
      final client = MockClient.streaming((req, bodyStream) async {
        await bodyStream.bytesToString();
        return Completer<http.StreamedResponse>().future;
      });
      final results = await ModelHealthService(registry: registry, upstream: UpstreamClient(client), logs: logs)
          .probeProvider(p, timeout: const Duration(milliseconds: 200));
      expect(results.single.outcome, ProbeOutcome.transient);
      expect(results.single.detail, contains('timeout'));
      expect(registry.resolveAny('slow:free'), isNotNull);
    });
  });

  group('ChatProxyCore — request-driven retirement', () {
    late LogService logs;
    late Directory tmp;
    late ModelRegistry registry;
    final providers = [_p('p1')];

    setUp(() {
      logs = LogService();
      tmp = Directory.systemTemp.createTempSync('core_test');
      registry = ModelRegistry(logs, cacheDir: tmp.path);
    });

    tearDown(() async {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      tmp.deleteSync(recursive: true);
    });

    ChatProxyCore core(http.Client client, {bool retire = true}) => ChatProxyCore(
          registry: registry,
          enabledProviders: () => providers,
          defaultModel: () => null,
          upstream: UpstreamClient(client),
          logs: logs,
          autoRetire: () => retire,
        );

    test('a model answering "No endpoints found" is retired, never replaced',
        () async {
      registry.replaceProviderModels('p1', [_m('gone:free', 'p1'), _m('fine:free', 'p1')]);
      final seen = <String>[];
      final client = MockClient.streaming((req, bodyStream) async {
        final body = jsonDecode(await bodyStream.bytesToString()) as Map<String, dynamic>;
        seen.add(body['model'] as String);
        if (body['model'] == 'gone:free') {
          return _resp(404, '{"error":{"message":"No endpoints found for p1/gone:free"}}');
        }
        return _resp(200, jsonEncode({'id': 'ok', 'choices': []}));
      });

      final out = await core(client).chat(
        {'model': 'gone:free', 'stream': false},
        connectTimeout: const Duration(seconds: 5),
        bodyTimeout: const Duration(seconds: 5),
      );

      expect(out.statusCode, 502,
          reason: 'the client asked for gone:free — nothing else may answer');
      expect(seen, ['gone:free']);
      expect(registry.resolveAny('gone:free'), isNull);
      expect(registry.isRetired('p1', 'gone:free'), isTrue);

      // …and auto routing stops offering it.
      final auto = await core(client).chat(
        {'model': 'auto', 'stream': false, 'messages': [{'role': 'user', 'content': 'hi'}]},
        connectTimeout: const Duration(seconds: 5),
        bodyTimeout: const Duration(seconds: 5),
      );
      expect(auto.statusCode, 200);
      expect(auto.modelId, 'fine:free');
      expect(seen, ['gone:free', 'fine:free']);
      expect(registry.find('p1', 'fine:free')!.lastFailureReason, isNull);
    });

    test('with auto-retire off the model only gets a failure note', () async {
      registry.replaceProviderModels('p1', [_m('gone:free', 'p1'), _m('fine:free', 'p1')]);
      final client = MockClient.streaming((req, bodyStream) async {
        final body = jsonDecode(await bodyStream.bytesToString()) as Map<String, dynamic>;
        if (body['model'] == 'gone:free') return _resp(404, 'No endpoints found');
        return _resp(200, '{"id":"ok","choices":[]}');
      });
      final out = await core(client, retire: false).chat(
        {'model': 'gone:free', 'stream': false},
        connectTimeout: const Duration(seconds: 5),
        bodyTimeout: const Duration(seconds: 5),
      );
      expect(out.statusCode, 502);
      expect(registry.resolveAny('gone:free'), isNotNull);
      expect(registry.find('p1', 'gone:free')!.lastFailureReason, contains('404'));
    });

    test('account-level errors never retire models and warn once per provider', () async {
      registry.replaceProviderModels('p1', [_m('a:free', 'p1'), _m('b:free', 'p1')]);
      final client = MockClient.streaming((req, bodyStream) async {
        await bodyStream.bytesToString();
        return _resp(403, '{"error":{"type":"insufficient_quota","message":"You exceeded your current quota"}}');
      });
      final out = await core(client).chat(
        {'model': 'a:free', 'stream': false},
        connectTimeout: const Duration(seconds: 5),
        bodyTimeout: const Duration(seconds: 5),
      );
      expect(out.statusCode, 502, reason: 'every candidate hit the account limit');
      expect(out.attempts, 1,
          reason: 'the sibling is on the same limited account and is skipped');
      expect(registry.count, 2);
      expect(registry.retiredCount, 0);
      final warnings = logs.entries.where((e) => e.message.contains('account limit')).length;
      expect(warnings, 1, reason: 'the provider is warned once for the request');
    });

    test('repeated 5xx cool the model down and auto skips it afterwards', () async {
      registry.replaceProviderModels('p1', [_m('aaa-flaky:free', 'p1'), _m('zzz-fine:free', 'p1')]);
      final client = MockClient.streaming((req, bodyStream) async {
        final body = jsonDecode(await bodyStream.bytesToString()) as Map<String, dynamic>;
        if (body['model'] == 'aaa-flaky:free') return _resp(503, 'overloaded');
        return _resp(200, '{"id":"ok","choices":[]}');
      });
      final c = core(client);
      for (var i = 0; i < 2; i++) {
        await c.chat(
          {'model': 'auto', 'stream': false, 'messages': [{'role': 'user', 'content': 'hi'}]},
          connectTimeout: const Duration(seconds: 5),
          bodyTimeout: const Duration(seconds: 5),
        );
      }
      expect(registry.isCoolingDown('p1|aaa-flaky:free'), isTrue);
      expect(registry.resolveAny('aaa-flaky:free'), isNotNull);

      final seen = <String>[];
      final skipping = MockClient.streaming((req, bodyStream) async {
        final body = jsonDecode(await bodyStream.bytesToString()) as Map<String, dynamic>;
        seen.add(body['model'] as String);
        return _resp(200, '{"id":"ok","choices":[]}');
      });
      await core(skipping).chat(
        {'model': 'auto', 'stream': false, 'messages': [{'role': 'user', 'content': 'hi'}]},
        connectTimeout: const Duration(seconds: 5),
        bodyTimeout: const Duration(seconds: 5),
      );
      expect(seen, ['zzz-fine:free'], reason: 'a cooling-down model is skipped by auto routing');
      expect(_messages(logs), contains('cooling down for 10 min'));
    });
  });

  group('newest & strongest first', () {
    test('among equally strong models the newer generation is offered first', () {
      final now = DateTime(2026, 11, 29);
      // Same model under two providers: identical strength, only the release
      // date differs → it decides.
      final old = _m('kimi-k3', 'old', ctx: 1000000, created: now.subtract(const Duration(days: 400)).millisecondsSinceEpoch ~/ 1000);
      final fresh = _m('kimi-k3', 'new', ctx: 1000000, created: now.subtract(const Duration(days: 10)).millisecondsSinceEpoch ~/ 1000);
      expect(ModelCapability.tier(old), ModelTier.strong);
      expect(ModelCapability.tier(fresh), ModelTier.strong);
      expect(ModelCapability.recency(fresh, now: now), greaterThan(ModelCapability.recency(old, now: now)));
      final ordered = AutoChain.order(
          models: [old, fresh], target: ModelTier.strong, now: now);
      expect(ordered.first.providerId, 'new');

      // Strength still dominates: an older flagship beats a brand-new mid model.
      final veteran = _m('gpt-6-max', 'old', ctx: 1000000, created: 1);
      final newcomer = _m('qwen3-8b', 'new', created: now.millisecondsSinceEpoch ~/ 1000);
      final mixed = AutoChain.order(models: [veteran, newcomer], target: ModelTier.strong);
      expect(mixed.first.id, 'gpt-6-max');
    });

    test('without a release date, a freshly discovered model ranks ahead', () {
      final now = DateTime(2026, 11, 29);
      final veteran = _m('kimi-k3', 'old', ctx: 1000000, firstSeen: now.subtract(const Duration(days: 200)));
      final newcomer = _m('kimi-k3', 'new', ctx: 1000000, firstSeen: now.subtract(const Duration(days: 1)));
      expect(ModelCapability.recency(veteran, now: now), 0);
      expect(ModelCapability.recency(newcomer, now: now), 2);
      final ordered = AutoChain.order(
          models: [veteran, newcomer], target: ModelTier.strong, now: now);
      expect(ordered.first.providerId, 'new');
    });

    test('listing order: strongest tier first, then newer / stronger, then id', () {
      final now = DateTime(2026, 11, 29);
      final lightNew = _m('tiny-1b', 'p1', ctx: 8000, created: now.millisecondsSinceEpoch ~/ 1000);
      final strongOld = _m('gpt-5', 'p1', ctx: 128000, created: 1);
      final strongNew = _m('gpt-6-max', 'p1', ctx: 1000000, created: now.millisecondsSinceEpoch ~/ 1000);
      final list = [lightNew, strongOld, strongNew]..sort((a, b) => ModelCapability.compareForListing(a, b, now: now));
      expect(list.map((m) => m.id), ['gpt-6-max', 'gpt-5', 'tiny-1b']);
    });

    test('auto defaults to strongest-first (smart routing off)', () {
      expect(AppSettings.defaults().smartTaskRouting, isFalse);
      expect(AppSettings.defaults().autoRetireBroken, isTrue);
      expect(AppSettings.defaults().startTunnelOnLaunch, isFalse);
      // Schema 1 persisted the old default (true) without the user choosing it.
      final legacy = AppSettings.fromJson({'smartTaskRouting': true});
      expect(legacy.smartTaskRouting, isFalse);
      // Schema 2: an explicit choice is honoured.
      final modern = AppSettings.fromJson({'schema': 2, 'smartTaskRouting': true});
      expect(modern.smartTaskRouting, isTrue);
      // Round trip keeps the new fields.
      final rt = AppSettings.fromJson(const AppSettings(autoRetireBroken: false, startTunnelOnLaunch: true).toJson());
      expect(rt.autoRetireBroken, isFalse);
      expect(rt.startTunnelOnLaunch, isTrue);
    });

    test('release dates are read from the provider listing', () {
      final p = ProviderConfig.defaultFor(ProviderPreset.openRouter);
      final models = UpstreamClient.parseModels(p, {
        'data': [
          {'id': 'a:free', 'created': 1760000000},
          {'id': 'b:free', 'created': '2025-10-01T00:00:00Z'},
          {'id': 'c:free'},
        ],
      });
      expect(models[0].created, 1760000000);
      expect(models[1].created, DateTime.parse('2025-10-01T00:00:00Z').millisecondsSinceEpoch ~/ 1000);
      expect(models[2].created, isNull);
      final back = ModelInfo.fromJson(models[0].toJson());
      expect(back.created, 1760000000);
      expect(back.firstSeen, models[0].firstSeen);
    });
  });

  group('tunnel URL is always SSL', () {
    test('normalizePublicUrl', () {
      expect(TunnelManager.normalizePublicUrl('llm.example.com'), 'https://llm.example.com');
      expect(TunnelManager.normalizePublicUrl('http://llm.example.com/'), 'https://llm.example.com');
      expect(TunnelManager.normalizePublicUrl('https://x.trycloudflare.com'), 'https://x.trycloudflare.com');
      expect(TunnelManager.normalizePublicUrl('  '), '');
    });
  });
}
