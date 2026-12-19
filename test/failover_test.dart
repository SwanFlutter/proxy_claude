import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:proxy_claude/models/model_info.dart';
import 'package:proxy_claude/models/provider_config.dart';
import 'package:proxy_claude/services/chat_proxy_core.dart';
import 'package:proxy_claude/services/log_service.dart';
import 'package:proxy_claude/services/model_registry.dart';
import 'package:proxy_claude/services/upstream_client.dart';

ModelInfo _m(String id, String pid, String pname, {bool free = true}) =>
    ModelInfo(id: id, providerId: pid, providerName: pname, isFree: free,
        lastSeen: DateTime.now());

http.StreamedResponse _resp(int status, {String body = '', String ct = 'application/json'}) =>
    http.StreamedResponse(
      Stream.value(utf8.encode(body)),
      status,
      headers: {'content-type': ct},
    );

void main() {
  late ProviderConfig p1;
  late ProviderConfig p2;

  setUp(() {
    p1 = ProviderConfig(
      id: 'p1', name: 'P1', preset: ProviderPreset.custom,
      baseUrl: 'http://upstream1/v1', modelsPath: '/models',
      chatPath: '/chat/completions', enabled: true, assumeAllFree: false,
      apiKey: 'k1',
    );
    p2 = ProviderConfig(
      id: 'p2', name: 'P2', preset: ProviderPreset.custom,
      baseUrl: 'http://upstream2/v1', modelsPath: '/models',
      chatPath: '/chat/completions', enabled: true, assumeAllFree: false,
      apiKey: 'k2',
    );
  });

  group('explicit model selection is pinned', () {
    test('only the requested model answers — no sibling, default or other provider',
        () {
      final models = [
        _m('m1', 'p1', 'P1'),
        _m('m2', 'p1', 'P1'),
        _m('m3', 'p2', 'P2'),
        _m('default-x', 'p2', 'P2', free: false),
      ];
      final chain = buildFailoverChain(
        models: models,
        providers: [p1, p2],
        requestedModel: 'm1',
        defaultModel: 'default-x',
      );

      expect(chain.map((c) => c.model.id).toList(), ['m1'],
          reason: 'picking another model in the client must change what answers');
      expect(chain.single.provider.id, 'p1');
    });

    test('provider-prefixed routing (p2/m3) forces provider p2', () {
      final models = [
        _m('m1', 'p1', 'P1'),
        _m('m3', 'p2', 'P2'),
      ];
      final chain = buildFailoverChain(
          models: models, providers: [p1, p2], requestedModel: 'p2/m3');
      expect(chain.first.provider.id, 'p2');
      expect(chain.first.model.id, 'm3');
    });

    test('a vendor-prefixed upstream id is never read as a provider prefix',
        () {
      final openai = ProviderConfig(
        id: 'openai',
        name: 'OpenAI',
        preset: ProviderPreset.openAI,
        baseUrl: 'http://openai/v1',
        modelsPath: '/models',
        chatPath: '/chat/completions',
        enabled: true,
        assumeAllFree: false,
        apiKey: 'k-openai',
      );
      final openrouter = ProviderConfig(
        id: 'openrouter',
        name: 'OpenRouter',
        preset: ProviderPreset.openRouter,
        baseUrl: 'http://openrouter/api/v1',
        modelsPath: '/models',
        chatPath: '/chat/completions',
        enabled: true,
        assumeAllFree: false,
        apiKey: 'k-or',
      );
      final models = [
        _m('gpt-4o', 'openai', 'OpenAI'),
        _m('openai/gpt-4o', 'openrouter', 'OpenRouter'),
      ];

      final chain = buildFailoverChain(
        models: models,
        providers: [openai, openrouter],
        requestedModel: 'openai/gpt-4o',
      );
      expect(chain.single.provider.id, 'openrouter',
          reason: 'openai/gpt-4o is an upstream id, not "gpt-4o of openai"');
      expect(chain.single.model.id, 'openai/gpt-4o');

      final bare = buildFailoverChain(
        models: models,
        providers: [openai, openrouter],
        requestedModel: 'gpt-4o',
      );
      expect(bare.single.provider.id, 'openai');
      expect(bare.single.model.id, 'gpt-4o');
    });

    test('an id shared by several providers stays selectable per provider', () {
      final models = [
        _m('gpt-4o', 'p1', 'P1'),
        _m('gpt-4o', 'p2', 'P2'),
      ];

      final bare = buildFailoverChain(
          models: models, providers: [p1, p2], requestedModel: 'gpt-4o');
      expect(bare.map((c) => c.provider.id).toList(), ['p1', 'p2'],
          reason: 'the same model on another provider is still the model asked for');

      final pinned = buildFailoverChain(
          models: models, providers: [p1, p2], requestedModel: 'p2/gpt-4o');
      expect(pinned.single.provider.id, 'p2');
      expect(pinned.single.model.id, 'gpt-4o');
    });

    test('a cooling-down copy is tried last, never dropped', () {
      final models = [
        _m('gpt-4o', 'p1', 'P1'),
        _m('gpt-4o', 'p2', 'P2'),
      ];
      final chain = buildChain(
        models: models,
        providers: [p1, p2],
        requestedModel: 'gpt-4o',
        skipKeys: const {'p1|gpt-4o'},
      ).chain;
      expect(chain.map((c) => c.provider.id).toList(), ['p2', 'p1']);
    });

    test('every provider exposing the requested id is a candidate', () {
      final providers = [
        for (var i = 1; i <= 8; i++)
          ProviderConfig(
            id: 'p$i',
            name: 'P$i',
            preset: ProviderPreset.custom,
            baseUrl: 'http://upstream$i/v1',
            modelsPath: '/models',
            chatPath: '/chat/completions',
            enabled: true,
            assumeAllFree: false,
            apiKey: 'k$i',
          ),
      ];
      final models = [for (var i = 1; i <= 8; i++) _m('shared', 'p$i', 'P$i')];
      final chain = buildChain(
        models: models,
        providers: providers,
        requestedModel: 'shared',
        maxCandidates: 4,
      ).chain;
      expect(chain.length, 8,
          reason: 'the cap must not hide a provider that has the same model');
      expect(chain.map((c) => c.provider.id).toSet(),
          {for (var i = 1; i <= 8; i++) 'p$i'});
    });

    test('the candidate cap no longer truncates an explicit selection', () {
      final models = [
        for (var i = 0; i < 10; i++) _m('m$i', 'p1', 'P1'),
        _m('x', 'p2', 'P2'),
      ];
      final chain = buildFailoverChain(
          models: models, providers: [p1, p2], requestedModel: 'm0');
      expect(chain.map((c) => c.model.id).toList(), ['m0']);
    });

    test('unknown model falls back to free models of each provider', () {
      final models = [
        _m('paid', 'p1', 'P1', free: false),
        _m('free1', 'p1', 'P1'),
        _m('free2', 'p2', 'P2'),
      ];
      final chain = buildFailoverChain(
          models: models, providers: [p1, p2], requestedModel: 'does-not-exist');
      expect(chain.map((c) => c.model.id), containsAll(['free1', 'free2']));
      expect(chain.first.model.isFree, isTrue);
    });

    test('Claude Code\'s [1m] suffix is stripped before matching', () {
      final models = [_m('gpt-4o', 'p1', 'P1'), _m('gpt-4o', 'p2', 'P2')];
      final chain = buildFailoverChain(
          models: models, providers: [p1, p2], requestedModel: 'p2/gpt-4o[1m]');
      expect(chain.single.provider.id, 'p2');
      expect(chain.single.model.id, 'gpt-4o');
    });
  });

  group('ModelRegistry.addressOf', () {
    late ModelRegistry registry;
    late LogService logs;

    setUp(() {
      logs = LogService();
      registry = ModelRegistry(logs, cacheDir: Directory.systemTemp.path);
    });

    test('a unique id is served as-is', () {
      registry.replaceProviderModels('p1', [_m('solo', 'p1', 'P1')]);
      expect(registry.addressOf(registry.resolveAny('solo')!), 'solo');
    });

    test('an id several providers expose is qualified per provider', () {
      registry.replaceProviderModels('p1', [_m('gpt-4o', 'p1', 'P1')]);
      registry.replaceProviderModels('p2', [_m('gpt-4o', 'p2', 'P2')]);
      expect(registry.idUsage()['gpt-4o'], 2);
      expect(registry.addressOf(registry.find('p1', 'gpt-4o')!), 'p1/gpt-4o');
      expect(registry.addressOf(registry.find('p2', 'gpt-4o')!), 'p2/gpt-4o');
    });

    test('a disabled provider does not force qualification', () {
      registry.replaceProviderModels('p1', [_m('gpt-4o', 'p1', 'P1')]);
      registry.replaceProviderModels('p2', [_m('gpt-4o', 'p2', 'P2')]);
      expect(
        registry.addressOf(registry.find('p1', 'gpt-4o')!,
            providerIds: const {'p1'}),
        'gpt-4o',
      );
    });
  });

  group('ChatProxyCore', () {
    late ModelRegistry registry;
    late LogService logs;
    late List<String> seenModels;
    late List<String> seenAuth;
    var m1Status = 500;
    var m1Body = '{"error":"upstream1 down"}';
    var m2Status = 429;
    var m3Status = 200;

    ChatProxyCore makeCore({String? defaultModel, required http.Client client}) {
      return ChatProxyCore(
        registry: registry,
        enabledProviders: () => [p1, p2],
        defaultModel: () => defaultModel,
        upstream: UpstreamClient(client),
        logs: logs,
      );
    }

    Future<ChatOutcome> ask(ChatProxyCore core, String model,
            {bool stream = false}) =>
        core.chat(
          {'model': model, 'stream': stream},
          connectTimeout: const Duration(seconds: 5),
          bodyTimeout: const Duration(seconds: 5),
        );

    setUp(() {
      logs = LogService();
      registry = ModelRegistry(logs, cacheDir: Directory.systemTemp.path);
      registry.replaceProviderModels(
          'p1', [_m('m1', 'p1', 'P1'), _m('m2', 'p1', 'P1')]);
      registry.replaceProviderModels('p2', [_m('m3', 'p2', 'P2')]);
      seenModels = [];
      seenAuth = [];
      m1Status = 500;
      m1Body = '{"error":"upstream1 down"}';
      m2Status = 429;
      m3Status = 200;
    });

    http.Client mockClient() {
      return MockClient.streaming((req, bodyStream) async {
        final body =
            jsonDecode(await bodyStream.bytesToString()) as Map<String, dynamic>;
        seenModels.add(body['model'] as String);
        seenAuth.add(req.headers['authorization'] ?? '');
        return switch (body['model']) {
          'm1' => _resp(m1Status, body: m1Body),
          'm2' => _resp(m2Status, body: '{"error":"rate limited"}'),
          'm3' => _resp(m3Status,
              body: jsonEncode({'id': 'ok', 'model': 'm3', 'choices': []})),
          _ => _resp(404, body: '{"error":"unknown model"}'),
        };
      });
    }

    group('explicit selection', () {
      test('the requested model answers with its own provider key', () async {
        m1Status = 200;
        m1Body = jsonEncode({'id': 'ok', 'model': 'm1', 'choices': []});
        final out = await ask(makeCore(client: mockClient()), 'm1');

        expect(out.statusCode, 200);
        expect(out.modelId, 'm1');
        expect(out.providerId, 'p1');
        expect(seenModels, ['m1']);
        // The proxy must inject the *upstream provider* key.
        expect(seenAuth.single, 'Bearer k1');
        expect(out.headers['x-proxy-model'], 'm1');
      });

      test('a failing model is never replaced by another model or provider',
          () async {
        // m2 (429) and m3 (200) would answer — they must not: the client
        // selected m1.
        final out = await ask(makeCore(client: mockClient()), 'm1');

        expect(out.statusCode, 502);
        expect(out.attempts, 1);
        expect(seenModels, ['m1']);
        expect(out.error, contains('failover'));
      });

      test('the same model on another provider is still a candidate', () async {
        registry.replaceProviderModels(
            'p2', [_m('m1', 'p2', 'P2'), _m('m3', 'p2', 'P2')]);
        final client = MockClient.streaming((req, bodyStream) async {
          final body = jsonDecode(await bodyStream.bytesToString())
              as Map<String, dynamic>;
          seenModels.add(body['model'] as String);
          final auth = req.headers['authorization'] ?? '';
          seenAuth.add(auth);
          if (auth == 'Bearer k1') {
            return _resp(500, body: '{"error":"upstream1 down"}');
          }
          return _resp(200,
              body: jsonEncode({'id': 'ok', 'model': 'm1', 'choices': []}));
        });

        final out = await ask(makeCore(client: client), 'm1');

        expect(out.statusCode, 200);
        expect(out.providerId, 'p2');
        expect(out.modelId, 'm1');
        expect(seenAuth, ['Bearer k1', 'Bearer k2']);
      });

      test('a provider-pinned id never leaves that provider', () async {
        registry.replaceProviderModels('p2', [_m('m1', 'p2', 'P2')]);
        final client = MockClient.streaming((req, bodyStream) async {
          await bodyStream.bytesToString();
          final auth = req.headers['authorization'] ?? '';
          seenAuth.add(auth);
          return auth == 'Bearer k1'
              ? _resp(500, body: '{"error":"upstream1 down"}')
              : _resp(200,
                  body: jsonEncode({'id': 'ok', 'model': 'm1', 'choices': []}));
        });

        final out = await ask(makeCore(client: client), 'p2/m1');

        expect(out.statusCode, 200);
        expect(out.providerId, 'p2');
        expect(seenAuth, ['Bearer k2']);
      });

      test('400 is passed through without failover', () async {
        m1Status = 400;
        final out = await ask(makeCore(client: mockClient()), 'm1');

        expect(out.statusCode, 400);
        expect(out.attempts, 1);
        expect(seenModels, ['m1'],
            reason: 'a malformed request must not be retried elsewhere');
      });
    });

    group('auto still fails over', () {
      test('5xx → next model → cross-provider success; keys are injected',
          () async {
        final out = await ask(makeCore(client: mockClient()), 'auto');

        expect(out.statusCode, 200);
        expect(out.modelId, 'm3');
        expect(out.providerId, 'p2');
        expect(out.attempts, 3);
        expect(seenModels, ['m1', 'm2', 'm3']);
        // The proxy must inject the *upstream provider* key on each attempt.
        expect(seenAuth[0], 'Bearer k1');
        expect(seenAuth[2], 'Bearer k2');
        expect(out.headers['x-proxy-provider'], 'p2');
      });

      test('a model-level 400 (no available channel) fails over', () async {
        m1Status = 400;
        m1Body = '{"error":{"code":"no_available_channel","message":'
            '"The model m1 cannot be served at the moment."}}';
        final out = await ask(makeCore(client: mockClient()), 'auto');

        expect(out.statusCode, 200);
        expect(seenModels, ['m1', 'm2', 'm3']);
      });

      test('a generic gateway 400 wrapper fails over like any refusal',
          () async {
        m1Status = 400;
        m1Body = '{"error":{"message":"Upstream model request failed '
            '(HTTP 400, ref: 6b8c04a6). Please try again.",'
            '"type":"upstream_error","code":"upstream_failed"}}';
        final out = await ask(makeCore(client: mockClient()), 'auto');

        expect(out.statusCode, 200);
        expect(out.modelId, 'm3');
        expect(seenModels, ['m1', 'm2', 'm3']);
      });

      test('a plain 400 from one model never aborts an auto request',
          () async {
        // The same body an explicit single-model request passes through, but
        // under `auto` it only means *this* candidate cannot serve it.
        m1Status = 400;
        m1Body = '{"error":{"message":"messages: field required"}}';
        final out = await ask(makeCore(client: mockClient()), 'auto');

        expect(out.statusCode, 200);
        expect(out.modelId, 'm3');
        expect(seenModels, ['m1', 'm2', 'm3']);
      });

      test('an in-stream 400 error frame fails over before any content',
          () async {
        m1Status = 200;
        final client = MockClient.streaming((req, bodyStream) async {
          final body = jsonDecode(await bodyStream.bytesToString())
              as Map<String, dynamic>;
          seenModels.add(body['model'] as String);
          if (body['model'] == 'm1') {
            return http.StreamedResponse(
              Stream.value(utf8.encode(
                  'data: {"error":{"message":"messages: field required","code":400}}\n\n')),
              200,
              headers: {'content-type': 'text/event-stream'},
            );
          }
          if (body['model'] == 'm2') {
            return _resp(429, body: '{"error":"rate limited"}');
          }
          return http.StreamedResponse(
            Stream.value(utf8.encode(
                'data: {"choices":[{"delta":{"content":"ok"}}]}\n\n'
                'data: [DONE]\n\n')),
            200,
            headers: {'content-type': 'text/event-stream'},
          );
        });
        final out = await makeCore(client: client).chat(
          {'model': 'auto', 'stream': true},
          connectTimeout: const Duration(seconds: 5),
          bodyTimeout: const Duration(seconds: 5),
        );

        expect(out.statusCode, 200);
        expect(out.modelId, 'm3');
        expect(seenModels, ['m1', 'm2', 'm3']);
        final text = utf8.decode(
            (await out.stream!.toList()).expand((b) => b).toList());
        expect(text, contains('"content":"ok"'));
      });

      test('account-level errors skip the rest of that provider', () async {
        m1Status = 403;
        m1Body = '{"error":{"message":"insufficient_quota: this account is out '
            'of credits"}}';
        final out = await ask(makeCore(client: mockClient()), 'auto');

        expect(out.statusCode, 200);
        expect(out.providerId, 'p2');
        expect(seenModels, ['m1', 'm3'],
            reason: 'm2 is on the same limited provider and must be skipped');
        expect(out.attempts, 2);
      });

      test('all attempts failing → 502 with attempt log', () async {
        m1Status = 500;
        m2Status = 500;
        m3Status = 500;
        final out = await ask(makeCore(client: mockClient()), 'auto');

        expect(out.statusCode, 502);
        expect(out.attempts, 3);
        expect(out.error, contains('failover'));
      });
    });

    test('unknown model falls back to first free model', () async {
      final core = makeCore(client: mockClient());
      final out = await core.chat(
        {'model': 'nope', 'stream': false},
        connectTimeout: const Duration(seconds: 5),
        bodyTimeout: const Duration(seconds: 5),
      );
      expect(out.statusCode, 200);
      expect(seenModels.first, 'm1',
          reason: 'fallback should start with the first free model of p1');
    });

    test('default model is used as last resort when requested is unknown', () async {
      final models = [
        _m('m1', 'p1', 'P1'),
        _m('m3', 'p2', 'P2'),
      ];
      registry.replaceProviderModels('p1', [models[0]]);
      registry.replaceProviderModels('p2', [models[1]]);
      final core = makeCore(defaultModel: 'm3', client: mockClient());
      final out = await core.chat(
        {'model': 'does-not-exist', 'stream': false},
        connectTimeout: const Duration(seconds: 5),
        bodyTimeout: const Duration(seconds: 5),
      );
      expect(out.statusCode, 200);
      expect(out.modelId, 'm3');
    });

    test('SSE streaming is piped through without buffering', () async {
      m1Status = 200;
      final client = MockClient.streaming((req, bodyStream) async {
        final body =
            jsonDecode(await bodyStream.bytesToString()) as Map<String, dynamic>;
        seenModels.add(body['model'] as String);
        if (body['model'] == 'm1') {
          return http.StreamedResponse(
            Stream.value(utf8.encode('data: {"choices":[{"delta":{"content":"hi"}}]}\n\n')),
            200,
            headers: {'content-type': 'text/event-stream'},
          );
        }
        return _resp(404);
      });
      final core = makeCore(client: client);
      final out = await core.chat(
        {'model': 'm1', 'stream': true},
        connectTimeout: const Duration(seconds: 5),
        bodyTimeout: const Duration(seconds: 5),
      );

      expect(out.isStream, isTrue);
      expect(out.contentType, contains('text/event-stream'));
      final bytes = await out.stream!.toList();
      final text = utf8.decode(bytes.expand((b) => b).toList());
      expect(text, contains('data:'));
    });

    test('network errors fail over to next candidate', () async {
      final client = MockClient.streaming((req, bodyStream) async {
        final body =
            jsonDecode(await bodyStream.bytesToString()) as Map<String, dynamic>;
        seenModels.add(body['model'] as String);
        if (body['model'] == 'm1') {
          throw const SocketException('connection refused');
        }
        return _resp(200, body: jsonEncode({'id': 'ok', 'choices': []}));
      });
      final out = await ask(makeCore(client: client), 'auto');

      expect(out.statusCode, 200);
      expect(seenModels, ['m1', 'm2']);
    });

    test('no models available → 404 with hint', () async {
      final emptyRegistry = ModelRegistry(logs, cacheDir: Directory.systemTemp.path);
      final core = ChatProxyCore(
        registry: emptyRegistry,
        enabledProviders: () => [p1],
        defaultModel: () => null,
        upstream: UpstreamClient(mockClient()),
        logs: logs,
      );
      final out = await core.chat(
        {'model': 'm1', 'stream': false},
        connectTimeout: const Duration(seconds: 5),
        bodyTimeout: const Duration(seconds: 5),
      );
      expect(out.statusCode, 404);
      expect(out.error, contains('No models'));
    });
  });

  group('ModelRegistry sync diff', () {
    test('diffIds detects additions and deletions', () {
      final diff = ModelRegistry.diffIds({'a', 'b', 'c'}, {'b', 'c', 'd', 'e'});
      expect(diff.added, ['d', 'e']);
      expect(diff.removed, ['a']);
    });

    test('replaceProviderModels removes deleted models and logs them', () {
      final logs = LogService();
      final registry = ModelRegistry(logs, cacheDir: Directory.systemTemp.path);
      registry.replaceProviderModels(
          'p1', [_m('keep', 'p1', 'P1'), _m('gone', 'p1', 'P1')]);
      expect(registry.count, 2);

      registry.replaceProviderModels('p1', [_m('keep', 'p1', 'P1'), _m('new', 'p1', 'P1')]);

      expect(registry.resolveAny('gone'), isNull,
          reason: 'models deleted upstream must leave the cache');
      expect(registry.resolveAny('new'), isNotNull,
          reason: 'new models must enter the cache');
      expect(registry.resolveAny('keep'), isNotNull);

      final messages = logs.entries.map((e) => e.message).join('\n');
      expect(messages, contains('model(s) removed'));
      expect(messages, contains('+1 new model'));
    });
  });
}
