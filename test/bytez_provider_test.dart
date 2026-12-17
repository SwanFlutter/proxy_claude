import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:proxy_claude/models/provider_config.dart';
import 'package:proxy_claude/services/log_service.dart';
import 'package:proxy_claude/services/model_registry.dart';
import 'package:proxy_claude/services/upstream_client.dart';

/// One entry of Bytez's `GET /models/v2/list/models` payload.
Map<String, dynamic> _item(
  String id, {
  double? params,
  String task = 'chat',
  String meter = 'sm',
}) =>
    {
      'modelId': id,
      'params': params,
      'task': task,
      'meter': meter,
      'meterPrice': '0.0006478333 / sec',
      'ramRequired': 29,
    };

void main() {
  final bytez = ProviderConfig.defaultFor(ProviderPreset.bytez);

  group('Bytez preset', () {
    test('talks to the OpenAI-compatible chat endpoint', () {
      expect(bytez.id, 'bytez');
      expect(bytez.name, 'Bytez');
      expect(bytez.baseUrl, 'https://api.bytez.com/models/v2/openai/v1');
      expect(bytez.chatPath, '/chat/completions');
      expect(UpstreamClient.chatUrl(bytez),
          'https://api.bytez.com/models/v2/openai/v1/chat/completions');
    });

    test('lists models from Bytez\'s own catalogue, filtered to chat', () {
      // Bytez has no OpenAI-style `/models`; the absolute URL wins in joinUrl.
      expect(bytez.modelsPath,
          'https://api.bytez.com/models/v2/list/models?task=chat');
      expect(bytez.assumeAllFree, isFalse,
          reason: 'credit based — free-ness is decided per model');
      expect(bytez.registersFreeOnly, isTrue);
    });

    test('survives a json round-trip (preset index must not shift)', () {
      final back = ProviderConfig.fromJson(bytez.toJson());
      expect(back.preset, ProviderPreset.bytez);
      expect(back.modelsPath, bytez.modelsPath);
      expect(back.baseUrl, bytez.baseUrl);
    });
  });

  group('Bytez model listing', () {
    test('reads `output` / `modelId` and marks the free plan models', () {
      final models = UpstreamClient.parseModels(bytez, {
        'error': null,
        'output': [
          _item('Qwen/Qwen3-4B', params: 4.0),
          // The docs' own example: 7.24B on the free GPU class.
          _item('0-hero/Matter-0.1-Slim-7B-C', params: 7.24, meter: 'sm-free'),
          _item('meta-llama/Llama-3-70b', params: 70.0, meter: 'lg'),
        ],
      });

      expect(models.map((m) => m.id),
          ['0-hero/Matter-0.1-Slim-7B-C', 'Qwen/Qwen3-4B', 'meta-llama/Llama-3-70b']);
      expect(models.every((m) => m.providerId == 'bytez'), isTrue);
      expect(models.firstWhere((m) => m.id == 'Qwen/Qwen3-4B').isFree, isTrue);
      expect(
          models
              .firstWhere((m) => m.id == '0-hero/Matter-0.1-Slim-7B-C')
              .isFree,
          isTrue,
          reason: 'the catalogue marks it as a free-tier meter');
      expect(models.firstWhere((m) => m.id == 'meta-llama/Llama-3-70b').isFree,
          isFalse,
          reason: 'needs purchased credits');
      // No token pricing is published — it must not look like a paid model.
      expect(models.every((m) => !m.isKnownPaid), isTrue);
    });

    test('keeps only the tasks /chat/completions can serve', () {
      final models = UpstreamClient.parseModels(bytez, {
        'output': [
          _item('Qwen/Qwen3-4B', params: 4.0),
          _item('some/text-to-image', params: 1.0, task: 'text-to-image'),
          _item('some/asr', params: 1.0, task: 'automatic-speech-recognition'),
          _item('some/vlm', params: 2.0, task: 'image-text-to-text'),
        ],
      });

      expect(models.map((m) => m.id), ['Qwen/Qwen3-4B', 'some/vlm']);
    });

    test('an OpenAI-style payload still parses (no Bytez regression)', () {
      final openrouter = ProviderConfig.defaultFor(ProviderPreset.openRouter);
      final models = UpstreamClient.parseModels(openrouter, {
        'data': [
          {'id': 'google/gemma-4-31b-it:free'},
          {
            'id': 'openai/gpt-6',
            'pricing': {'prompt': '3', 'completion': '15'}
          },
        ],
      });
      expect(models.map((m) => m.id),
          ['google/gemma-4-31b-it:free', 'openai/gpt-6']);
      expect(models.first.isFree, isTrue);
      expect(models.last.isFree, isFalse);
    });
  });

  group('Bytez auth', () {
    test('listing retries with the bare key when Bearer is refused', () async {
      final seen = <String>[];
      final client = MockClient((req) async {
        seen.add(req.headers['authorization'] ?? '');
        if ((req.headers['authorization'] ?? '').startsWith('Bearer ')) {
          return http.Response(
            '<html>403 Forbidden - Your client does not have permission to '
            'get URL /models/v2/list/models</html>',
            403,
            headers: {'content-type': 'text/html'},
          );
        }
        return http.Response(
          jsonEncode({
            'error': null,
            'output': [_item('Qwen/Qwen3-4B', params: 4.0)],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      });

      final outcome = await UpstreamClient(client).listModels(
        bytez.copyWith(enabled: true, apiKey: 'bytez-key'),
      );

      expect(outcome.ok, isTrue, reason: outcome.error);
      expect(outcome.models.map((m) => m.id), ['Qwen/Qwen3-4B']);
      expect(seen, ['Bearer bytez-key', 'bytez-key']);
    });

    test('a refusal on both schemes surfaces the error', () async {
      final client = MockClient((req) async => http.Response('nope', 403));
      final outcome = await UpstreamClient(client).listModels(
        bytez.copyWith(enabled: true, apiKey: 'bytez-key'),
      );

      expect(outcome.ok, isFalse);
      expect(outcome.statusCode, 403);
      expect(outcome.error, contains('HTTP 403'));
    });

    test('a hand-written Authorization header is never overridden', () async {
      final seen = <String>[];
      final client = MockClient((req) async {
        seen.add(req.headers['authorization'] ?? '');
        return http.Response('nope', 403);
      });

      final outcome = await UpstreamClient(client).listModels(
        bytez.copyWith(
          enabled: true,
          apiKey: 'bytez-key',
          extraHeaders: const {'Authorization': 'raw-key'},
        ),
      );

      expect(outcome.ok, isFalse);
      expect(seen, ['raw-key'], reason: 'one attempt only — no Bearer retry');
    });

    test('chat is not retried: the OpenAI-compatible path takes Bearer',
        () async {
      final seen = <String>[];
      final client = MockClient.streaming((req, bodyStream) async {
        await bodyStream.bytesToString();
        seen.add(req.headers['authorization'] ?? '');
        return http.StreamedResponse(
            Stream.value(utf8.encode('forbidden')), 403);
      });

      final resp = await UpstreamClient(client).sendChat(
        bytez.copyWith(enabled: true, apiKey: 'bytez-key'),
        'Qwen/Qwen3-4B',
        {
          'messages': [
            {'role': 'user', 'content': 'hi'}
          ],
          'stream': false,
        },
      );

      expect(resp.statusCode, 403);
      expect(seen, ['Bearer bytez-key'],
          reason: 'a chat 403 is a real refusal — failover decides what next');
    });
  });

  group('Bytez sync', () {
    test('only the free-plan models enter the routing pool', () async {
      final logs = LogService();
      final registry = ModelRegistry(logs, cacheDir: Directory.systemTemp.path);
      final client = MockClient((req) async {
        expect(req.url.path, '/models/v2/list/models');
        expect(req.url.queryParameters['task'], 'chat');
        expect(req.headers['authorization'], 'Bearer bytez-key');
        return http.Response(
          jsonEncode({
            'error': null,
            'output': [
              _item('Qwen/Qwen3-4B', params: 4.0),
              _item('meta-llama/Llama-3-70b', params: 70.0, meter: 'lg'),
            ],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      });

      final report = await registry.syncAll(
        [bytez.copyWith(enabled: true, apiKey: 'bytez-key')],
        upstream: UpstreamClient(client),
        persist: false,
      );

      expect(report.entries.single.ok, isTrue);
      expect(registry.forProvider('bytez').map((m) => m.id), ['Qwen/Qwen3-4B']);
      expect(registry.resolveAny('meta-llama/Llama-3-70b'), isNull);
      expect(logs.entries.map((e) => e.message).join('\n'),
          contains('skipped 1 paid model(s)'));
    });
  });
}
