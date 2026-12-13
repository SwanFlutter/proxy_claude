import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:proxy_claude/models/log_entry.dart';
import 'package:proxy_claude/models/model_info.dart';
import 'package:proxy_claude/models/provider_config.dart';
import 'package:proxy_claude/services/chat_proxy_core.dart';
import 'package:proxy_claude/services/log_service.dart';
import 'package:proxy_claude/services/model_registry.dart';
import 'package:proxy_claude/services/proxy_server.dart';
import 'package:proxy_claude/services/settings_service.dart';
import 'package:proxy_claude/services/upstream_client.dart';

void main() {
  test('the proxy serves a chat request through the stale-socket retry',
      () async {
    final provider = ProviderConfig(
      id: 'bansos',
      name: 'Bansos',
      preset: ProviderPreset.custom,
      baseUrl: 'https://bansos.gratis/v1',
      modelsPath: '/models',
      chatPath: '/chat/completions',
      enabled: true,
      assumeAllFree: false,
      apiKey: 'upstream-key',
    );
    final logs = LogService();
    final registry = ModelRegistry(logs, cacheDir: Directory.systemTemp.path);
    registry.replaceProviderModels('bansos', [
      ModelInfo(
        id: 'claude-fable-5.2',
        providerId: 'bansos',
        providerName: 'Bansos',
        isFree: true,
        lastSeen: DateTime.now(),
      ),
    ]);

    var hits = 0;
    final client = MockClient.streaming((req, bodyStream) async {
      await bodyStream.drain<void>();
      hits++;
      if (hits == 1) {
        // Exactly the failure seen in the app's log.
        throw http.ClientException(
          'Connection closed before full header was received',
          Uri.parse('https://bansos.gratis/v1/chat/completions'),
        );
      }
      return http.StreamedResponse(
        Stream.value(utf8.encode(jsonEncode({
          'id': 'ok',
          'object': 'chat.completion',
          'model': 'claude-fable-5.2',
          'choices': [
            {
              'index': 0,
              'message': {'role': 'assistant', 'content': 'salam'},
              'finish_reason': 'stop',
            }
          ],
        }))),
        200,
        headers: {'content-type': 'application/json'},
      );
    });

    final core = ChatProxyCore(
      registry: registry,
      enabledProviders: () => [provider],
      defaultModel: () => null,
      upstream: UpstreamClient(client),
      logs: logs,
    );
    final settings = SettingsService()
      ..localApiKey = 'local-key'
      ..providers = [provider];
    final server = ProxyServer(
        logs: logs, core: core, settings: settings, registry: registry);
    await server.start(host: '127.0.0.1', port: 0);
    addTearDown(server.stop);
    final port = server.boundPort!;

    final response = await http.post(
      Uri.parse('http://127.0.0.1:$port/v1/chat/completions'),
      headers: {
        'authorization': 'Bearer local-key',
        'content-type': 'application/json',
      },
      body: jsonEncode({
        'model': 'claude-fable-5.2',
        'stream': false,
        'messages': [
          {'role': 'user', 'content': 'hi'}
        ],
      }),
    );

    expect(response.statusCode, 200);
    expect(hits, 2, reason: 'the gateway socket failure was retried in place');
    final decoded = jsonDecode(response.body) as Map<String, dynamic>;
    expect(decoded['choices'][0]['message']['content'], 'salam');
    expect(response.headers['x-proxy-model'], 'claude-fable-5.2');
    expect(
      logs.entries.map((e) => e.message).join('\n'),
      isNot(contains('network error')),
      reason: 'the client never sees a failed attempt',
    );
  });
}
