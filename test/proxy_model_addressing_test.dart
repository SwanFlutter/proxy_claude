import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:proxy_claude/models/claude_prefs.dart';
import 'package:proxy_claude/models/model_info.dart';
import 'package:proxy_claude/models/provider_config.dart';
import 'package:proxy_claude/models/settings.dart';
import 'package:proxy_claude/services/chat_proxy_core.dart';
import 'package:proxy_claude/services/log_service.dart';
import 'package:proxy_claude/services/model_registry.dart';
import 'package:proxy_claude/services/proxy_server.dart';
import 'package:proxy_claude/services/settings_service.dart';
import 'package:proxy_claude/services/upstream_client.dart';

ModelInfo _m(String id, String pid, String pname) => ModelInfo(
      id: id,
      providerId: pid,
      providerName: pname,
      isFree: true,
      lastSeen: DateTime.now(),
    );

ProviderConfig _p(String id, String name) => ProviderConfig(
      id: id,
      name: name,
      preset: ProviderPreset.custom,
      baseUrl: 'http://$id/v1',
      modelsPath: '/models',
      chatPath: '/chat/completions',
      enabled: true,
      assumeAllFree: true,
      apiKey: 'key-$id',
    );

void main() {
  late ProxyServer server;
  late ModelRegistry registry;
  late LogService logs;
  late SettingsService settings;
  late List<Map<String, dynamic>> sent;

  setUp(() async {
    logs = LogService();
    registry = ModelRegistry(logs, cacheDir: Directory.systemTemp.path);
    // Two gateways exposing the *same* model id, plus one unique id.
    registry.replaceProviderModels(
        'p1', [_m('gpt-4o', 'p1', 'Gateway One'), _m('solo', 'p1', 'Gateway One')]);
    registry.replaceProviderModels('p2', [_m('gpt-4o', 'p2', 'Gateway Two')]);

    settings = SettingsService()
      ..providers = [_p('p1', 'Gateway One'), _p('p2', 'Gateway Two')]
      ..appSettings = const AppSettings(requireAuth: false, showFreeOnly: false)
      ..localApiKey = 'local';

    sent = [];
    final upstream = MockClient.streaming((req, bodyStream) async {
      final body =
          jsonDecode(await bodyStream.bytesToString()) as Map<String, dynamic>;
      sent.add({
        'auth': req.headers['authorization'] ?? '',
        'model': body['model'],
        'host': req.url.host,
      });
      return http.StreamedResponse(
        Stream.value(utf8.encode(jsonEncode({
          'id': 'ok',
          'model': body['model'],
          'choices': [
            {
              'message': {'role': 'assistant', 'content': 'hi'},
              'finish_reason': 'stop',
            }
          ],
        }))),
        200,
        headers: {'content-type': 'application/json'},
      );
    });

    server = ProxyServer(
      logs: logs,
      core: ChatProxyCore(
        registry: registry,
        enabledProviders: () => settings.enabledProviders,
        defaultModel: () => settings.appSettings.defaultModel,
        upstream: UpstreamClient(upstream),
        logs: logs,
      ),
      settings: settings,
      registry: registry,
    );
    await server.start(host: '127.0.0.1', port: 0);
  });

  tearDown(() async => server.stop());

  Uri url(String path) => Uri.parse('http://127.0.0.1:${server.boundPort}$path');

  test('/v1/models serves every provider copy of a shared id', () async {
    final res = await http.get(url('/v1/models'));
    expect(res.statusCode, 200);

    final ids = ((jsonDecode(res.body) as Map)['data'] as List)
        .map((e) => (e as Map)['id'] as String)
        .toList();
    expect(ids, containsAll(['p1/gpt-4o', 'p2/gpt-4o', 'solo']));
    expect(ids.toSet().length, ids.length, reason: 'ids must be unique');
    expect(ids, isNot(contains('gpt-4o')),
        reason: 'an ambiguous bare id must not be offered');
  });

  test('each advertised id reaches its own provider, key and upstream id',
      () async {
    for (final entry in {'p1/gpt-4o': 'key-p1', 'p2/gpt-4o': 'key-p2'}.entries) {
      sent.clear();
      final res = await http.post(
        url('/v1/chat/completions'),
        headers: {'content-type': 'application/json'},
        body: jsonEncode({
          'model': entry.key,
          'stream': false,
          'messages': [
            {'role': 'user', 'content': 'hi'}
          ],
        }),
      );

      expect(res.statusCode, 200, reason: entry.key);
      expect(sent.single['auth'], 'Bearer ${entry.value}');
      expect(sent.single['host'], entry.key.split('/').first);
      expect(sent.single['model'], 'gpt-4o',
          reason: 'the upstream must receive the raw id, never the address');
      expect(res.headers['x-proxy-provider'], entry.key.split('/').first);
    }
  });

  test('the Anthropic endpoint honours a provider-pinned id too', () async {
    final res = await http.post(
      url('/v1/messages'),
      headers: {'content-type': 'application/json'},
      body: jsonEncode({
        'model': 'p2/gpt-4o',
        'max_tokens': 16,
        'messages': [
          {'role': 'user', 'content': 'hi'}
        ],
      }),
    );

    expect(res.statusCode, 200);
    expect(sent.single['auth'], 'Bearer key-p2');
    expect(sent.single['model'], 'gpt-4o');
    expect((jsonDecode(res.body) as Map)['model'], 'p2/gpt-4o');
  });

  test('Claude discovery advertises one entry per approved Claude row only',
      () async {
    registry.replaceProviderModels('p1', [
      _m('claude-opus-5-5', 'p1', 'Gateway One'),
      _m('claude-sonnet-4.6', 'p1', 'Gateway One'),
    ]);
    registry.replaceProviderModels('p2', [
      _m('claude.opus.5.5', 'p2', 'Gateway Two'),
      _m('gpt-5.5', 'p2', 'Gateway Two'),
    ]);

    // The Claude tab switches Sonnet off; the raw pool keeps everything.
    settings.appSettings = AppSettings(
      requireAuth: false,
      showFreeOnly: false,
      claudeModels: const ClaudeModelSettings()
          .withApproval('claude.sonnet.4.6', false),
    );

    final res = await http.get(url('/v1/models'), headers: {
      'anthropic-version': '2023-06-01',
      'user-agent': 'claude-code/2.0',
    });
    expect(res.statusCode, 200);

    final data = ((jsonDecode(res.body) as Map)['data'] as List)
        .cast<Map<String, dynamic>>();
    final ids = data.map((e) => e['id'] as String).toList();
    // One entry for the Opus row (not one per provider copy, and no gpt-5.5,
    // no non-approved Sonnet) — the virtual auto models stay.
    expect(ids, containsAll(['auto', 'auto:strong', 'auto:fast']));
    expect(
      ids.where((id) => id.toLowerCase().contains('opus')).length,
      1,
      reason: 'the Claude picker must show one row per Claude model: $ids',
    );
    expect(ids.join(' '), isNot(contains('gpt-5.5')));
    expect(ids.join(' ').toLowerCase(), isNot(contains('sonnet')));

    final opus = data.firstWhere(
        (e) => (e['id'] as String).toLowerCase().contains('opus'));
    expect(opus['anthropic_family_tier'], 'opus');
    expect(opus['display_name'], 'Claude Opus 5.5');
    expect((opus['llm_proxy'] as Map)['claude_target'], 'claude.opus.5.5');

    // A plain OpenAI client still gets the full catalogue.
    final openAi = await http.get(url('/v1/models'));
    final openAiIds = ((jsonDecode(openAi.body) as Map)['data'] as List)
        .map((e) => (e as Map)['id'] as String)
        .toList();
    expect(openAiIds, contains('gpt-5.5'));
  });

  test('a mapped row is advertised even when all its copies are disabled',
      () async {
    // Sonnet's only copy sits on a DISABLED provider, but the user mapped a
    // live p1 model behind the name. The row answers, so Claude Code must
    // still list it — the switch being on in the Claude tab is what counts.
    registry.replaceProviderModels('p3', [_m('claude-sonnet-4.6', 'p3', 'Gateway Three')]);
    settings.providers = [
      ...settings.providers,
      ProviderConfig(
        id: 'p3',
        name: 'Gateway Three',
        preset: ProviderPreset.custom,
        baseUrl: 'http://p3/v1',
        modelsPath: '/models',
        chatPath: '/chat/completions',
        enabled: false,
        assumeAllFree: true,
        apiKey: 'key-p3',
      ),
    ];
    settings.appSettings = AppSettings(
      requireAuth: false,
      showFreeOnly: false,
      claudeModels: const ClaudeModelSettings()
          .withBehind('claude.sonnet.4.6', ['p1|solo']),
    );

    final res = await http.get(url('/v1/models'), headers: {
      'anthropic-version': '2023-06-01',
    });
    expect(res.statusCode, 200);
    final data = ((jsonDecode(res.body) as Map)['data'] as List)
        .cast<Map<String, dynamic>>();
    final ids = data.map((e) => e['id'] as String).toList();
    expect(ids, contains('claude-sonnet-4.6'),
        reason: 'a switch that is ON must show up in the picker: $ids');

    // And picking it answers through the mapped chain, on p1.
    sent.clear();
    final chat = await http.post(
      url('/v1/chat/completions'),
      headers: {'content-type': 'application/json'},
      body: jsonEncode({
        'model': 'claude-sonnet-4.6',
        'stream': false,
        'messages': [
          {'role': 'user', 'content': 'hi'}
        ],
      }),
    );
    expect(chat.statusCode, 200);
    // The mapped chain answers first; the row's own copies are only the
    // safety net behind it (see ClaudeTargetResolver).
    expect(sent.first['model'], 'solo',
        reason: 'the request must be answered by the model mapped behind it');
    expect(chat.headers['x-proxy-provider'], 'p1');
  });

  test('selecting an advertised Claude id fails over across its row copies',
      () async {
    registry.replaceProviderModels('p1', [_m('claude-opus-5-5', 'p1', 'Gateway One')]);
    registry.replaceProviderModels('p2', [_m('claude.opus.5.5', 'p2', 'Gateway Two')]);

    // `claude-opus-5-5` is only p1's spelling; the row also has p2's copy, so
    // the advertised id must reach both providers (p1 first by provider order).
    sent.clear();
    final res = await http.post(
      url('/v1/chat/completions'),
      headers: {'content-type': 'application/json'},
      body: jsonEncode({
        'model': 'claude-opus-5-5',
        'stream': false,
        'messages': [
          {'role': 'user', 'content': 'hi'}
        ],
      }),
    );

    expect(res.statusCode, 200);
    expect(sent.single['host'], 'p1');
    expect(sent.single['auth'], 'Bearer key-p1');
    expect(sent.single['model'], 'claude-opus-5-5');
  });

  test('a vendor-prefixed upstream id is not mistaken for a provider prefix',
      () async {
    registry.replaceProviderModels(
        'p2', [_m('gpt-4o', 'p2', 'Gateway Two'), _m('openai/gpt-4o', 'p2', 'Gateway Two')]);

    sent.clear();
    final res = await http.post(
      url('/v1/chat/completions'),
      headers: {'content-type': 'application/json'},
      body: jsonEncode({'model': 'openai/gpt-4o', 'stream': false}),
    );

    expect(res.statusCode, 200);
    expect(sent.single['model'], 'openai/gpt-4o');
    expect(res.headers['x-proxy-provider'], 'p2');
  });
}
