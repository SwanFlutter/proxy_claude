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
import 'package:proxy_claude/services/anthropic_gateway.dart';
import 'package:proxy_claude/services/chat_proxy_core.dart';
import 'package:proxy_claude/services/log_service.dart';
import 'package:proxy_claude/services/model_registry.dart';
import 'package:proxy_claude/services/stream_guard.dart';
import 'package:proxy_claude/services/upstream_client.dart';

ModelInfo _m(String id, String pid, String pname, {bool free = true}) =>
    ModelInfo(
      id: id,
      providerId: pid,
      providerName: pname,
      isFree: free,
      lastSeen: DateTime.now(),
    );

String _sse(Map<String, dynamic> chunk) => 'data: ${jsonEncode(chunk)}\n\n';

Stream<List<int>> _bytes(Iterable<String> frames, {bool done = true}) =>
    Stream.fromIterable([
      for (final f in frames) utf8.encode(f),
      if (done) utf8.encode('data: [DONE]\n\n'),
    ]);

/// Emits [chunks] and then dies the way a cut connection does.
Stream<List<int>> _cutAfter(List<String> chunks) async* {
  for (final c in chunks) {
    yield utf8.encode(c);
  }
  throw const SocketException('connection reset by peer');
}

Future<String> _collect(Stream<List<int>> s) async =>
    utf8.decode((await s.toList()).expand((b) => b).toList());

http.StreamedResponse _sseResp(Stream<List<int>> body) => http.StreamedResponse(
  body,
  200,
  headers: {'content-type': 'text/event-stream'},
);

http.StreamedResponse _jsonResp(int status, String body) =>
    http.StreamedResponse(
      Stream.value(utf8.encode(body)),
      status,
      headers: {'content-type': 'application/json'},
    );

void main() {
  group('SseStreamGuard', () {
    test(
      'a 200 that only carries an error object is rejected before content',
      () async {
        final guard = SseStreamGuard(
          _bytes([
            _sse({
              'error': {'message': 'Rate limit exceeded', 'code': 429},
            }),
          ]),
          idleTimeout: const Duration(seconds: 5),
        );
        final probe = await guard.probe();
        expect(probe.ok, isFalse);
        expect(probe.problem, StreamProblem.errorFrame);
        expect(probe.errorStatus, 429);
        expect(probe.errorText, contains('Rate limit'));
      },
    );

    test(
      'role-only chunks are not content: an error after them still fails',
      () async {
        final guard = SseStreamGuard(
          _bytes([
            _sse({
              'choices': [
                {
                  'delta': {'role': 'assistant'},
                  'index': 0,
                },
              ],
            }),
            _sse({
              'error': {'message': 'Insufficient credits', 'code': 402},
            }),
          ]),
          idleTimeout: const Duration(seconds: 5),
        );
        final probe = await guard.probe();
        expect(probe.problem, StreamProblem.errorFrame);
        expect(probe.errorStatus, 402);
      },
    );

    test('a connection cut before any content is reported as broke', () async {
      final guard = SseStreamGuard(
        _cutAfter([
          _sse({
            'choices': [
              {
                'delta': {'role': 'assistant'},
              },
            ],
          }),
        ]),
        idleTimeout: const Duration(seconds: 5),
      );
      final probe = await guard.probe();
      expect(probe.problem, StreamProblem.broke);
    });

    test('an empty stream (EOF without events) is reported as empty', () async {
      final guard = SseStreamGuard(
        Stream<List<int>>.fromIterable(const []),
        idleTimeout: const Duration(seconds: 5),
      );
      final probe = await guard.probe();
      expect(probe.problem, StreamProblem.empty);
    });

    test('silence before the first content is reported as stalled', () async {
      final controller = StreamController<List<int>>();
      final guard = SseStreamGuard(
        controller.stream,
        idleTimeout: const Duration(milliseconds: 50),
      );
      final probe = await guard.probe();
      expect(probe.problem, StreamProblem.stalled);
    });

    test(
      'content commits the stream; follow() replays it and pipes the rest',
      () async {
        final guard = SseStreamGuard(
          _bytes([
            _sse({
              'choices': [
                {
                  'delta': {'role': 'assistant'},
                },
              ],
            }),
            _sse({
              'choices': [
                {
                  'delta': {'content': 'Hel'},
                },
              ],
            }),
            _sse({
              'choices': [
                {
                  'delta': {'content': 'lo!'},
                },
              ],
            }),
            _sse({
              'choices': [
                {'delta': {}, 'finish_reason': 'stop'},
              ],
            }),
          ]),
          idleTimeout: const Duration(seconds: 5),
        );
        final probe = await guard.probe();
        expect(probe.ok, isTrue);
        final text = await _collect(guard.follow());
        expect(text, contains('"content":"Hel"'));
        expect(text, contains('"content":"lo!"'));
        expect(text, contains('[DONE]'));
        expect(text, isNot(contains('proxy_stream_break')));
      },
    );

    test('a JSON frame split across chunks is still recognised', () async {
      final frame = _sse({
        'choices': [
          {
            'delta': {'content': 'split ok'},
          },
        ],
      });
      final bytes = utf8.encode(frame);
      final half = bytes.length ~/ 2;
      final guard = SseStreamGuard(
        Stream.fromIterable([bytes.sublist(0, half), bytes.sublist(half)]),
        idleTimeout: const Duration(seconds: 5),
      );
      final probe = await guard.probe();
      expect(probe.ok, isTrue);
      final text = await _collect(guard.follow());
      expect(text, contains('split ok'));
    });

    test(
      'a cut after content becomes an error frame, never a clean end',
      () async {
        String? broken;
        final guard = SseStreamGuard(
          _cutAfter([
            _sse({
              'choices': [
                {
                  'delta': {'content': 'partial answer'},
                },
              ],
            }),
          ]),
          idleTimeout: const Duration(seconds: 5),
          onBreak: (reason) => broken = reason,
        );
        expect((await guard.probe()).ok, isTrue);
        final text = await _collect(guard.follow());
        expect(text, contains('partial answer'));
        expect(text, contains('proxy_stream_break'));
        expect(text, contains('data: [DONE]'));
        expect(broken, contains('connection reset'));
      },
    );

    test(
      'EOF without finish_reason / [DONE] after content is a break',
      () async {
        final guard = SseStreamGuard(
          _bytes([
            _sse({
              'choices': [
                {
                  'delta': {'content': 'cut'},
                },
              ],
            }),
          ], done: false),
          idleTimeout: const Duration(seconds: 5),
        );
        expect((await guard.probe()).ok, isTrue);
        final text = await _collect(guard.follow());
        expect(text, contains('before the completion finished'));
      },
    );

    test(
      'an error object after content is passed through and reported',
      () async {
        String? reported;
        final guard = SseStreamGuard(
          _bytes([
            _sse({
              'choices': [
                {
                  'delta': {'content': 'begin'},
                },
              ],
            }),
            _sse({
              'error': {'message': 'Provider returned error', 'code': 502},
            }),
          ]),
          idleTimeout: const Duration(seconds: 5),
          onErrorFrame: (text, status) => reported = '$status',
        );
        expect((await guard.probe()).ok, isTrue);
        final text = await _collect(guard.follow());
        expect(text, contains('Provider returned error'));
        expect(reported, '502');
      },
    );
  });

  group('ChatProxyCore streaming failover', () {
    late ProviderConfig p1;
    late ProviderConfig p2;
    late ModelRegistry registry;
    late LogService logs;
    late List<String> seenModels;

    setUp(() {
      p1 = ProviderConfig(
        id: 'p1',
        name: 'P1',
        preset: ProviderPreset.custom,
        baseUrl: 'http://upstream1/v1',
        modelsPath: '/models',
        chatPath: '/chat/completions',
        enabled: true,
        assumeAllFree: false,
        apiKey: 'k1',
      );
      p2 = ProviderConfig(
        id: 'p2',
        name: 'P2',
        preset: ProviderPreset.custom,
        baseUrl: 'http://upstream2/v1',
        modelsPath: '/models',
        chatPath: '/chat/completions',
        enabled: true,
        assumeAllFree: false,
        apiKey: 'k2',
      );
      logs = LogService();
      registry = ModelRegistry(logs, cacheDir: Directory.systemTemp.path);
      registry.replaceProviderModels('p1', [
        _m('m1', 'p1', 'P1'),
        _m('m2', 'p1', 'P1'),
      ]);
      registry.replaceProviderModels('p2', [_m('m3', 'p2', 'P2')]);
      seenModels = [];
    });

    /// m1 answers with [m1Body], every other model streams normally.
    ChatProxyCore coreWith(Stream<List<int>> Function() m1Body) {
      final client = MockClient.streaming((req, bodyStream) async {
        final body = jsonDecode(
          await bodyStream.bytesToString(),
        ) as Map<String, dynamic>;
        seenModels.add(body['model'] as String);
        if (body['model'] == 'm1') return _sseResp(m1Body());
        return _sseResp(
          _bytes([
            _sse({
              'choices': [
                {
                  'delta': {'content': 'from ${body['model']}'},
                },
              ],
            }),
            _sse({
              'choices': [
                {'delta': {}, 'finish_reason': 'stop'},
              ],
            }),
          ]),
        );
      });
      return ChatProxyCore(
        registry: registry,
        enabledProviders: () => [p1, p2],
        defaultModel: () => null,
        upstream: UpstreamClient(client),
        logs: logs,
      );
    }

    Future<ChatOutcome> run(ChatProxyCore core) => core.chat(
      {'model': 'auto', 'stream': true},
      connectTimeout: const Duration(seconds: 5),
      bodyTimeout: const Duration(seconds: 5),
    );

    test('an explicitly selected model is never swapped out', () async {
      final out = await coreWith(
        () => _bytes([
          _sse({
            'error': {'message': 'Rate limit reached', 'code': 429},
          }),
        ]),
      ).chat(
        {'model': 'm1', 'stream': true},
        connectTimeout: const Duration(seconds: 5),
        bodyTimeout: const Duration(seconds: 5),
      );
      expect(out.statusCode, 502,
          reason: 'the client selected m1 — no other model may answer');
      expect(out.stream, isNull);
      expect(seenModels, ['m1']);
    });

    test(
      '200 + in-stream rate limit → next model serves, client sees only it',
      () async {
        final out = await run(
          coreWith(
            () => _bytes([
              _sse({
                'error': {
                  'message': 'Rate limit reached for model m1 (free-tier)',
                  'code': 429,
                },
              }),
            ]),
          ),
        );
        expect(out.statusCode, 200);
        expect(out.modelId, 'm2');
        expect(out.attempts, 2);
        expect(seenModels, ['m1', 'm2']);
        expect(out.headers['x-proxy-model'], 'm2');
        final text = await _collect(out.stream!);
        expect(text, contains('from m2'));
        expect(text, isNot(contains('Rate limit')));
      },
    );

    test('a stream cut before any content → next model serves', () async {
      final out = await run(
        coreWith(
          () => _cutAfter([
            _sse({
              'choices': [
                {
                  'delta': {'role': 'assistant'},
                },
              ],
            }),
          ]),
        ),
      );
      expect(out.modelId, 'm2');
      final text = await _collect(out.stream!);
      expect(text, contains('from m2'));
    });

    test('an empty 200 stream → next model serves', () async {
      final out = await run(
        coreWith(() => Stream<List<int>>.fromIterable(const [])),
      );
      expect(out.modelId, 'm2');
    });

    test(
      'an account-level in-stream error skips the siblings of that provider',
      () async {
        final out = await run(
          coreWith(
            () => _bytes([
              _sse({
                'error': {'message': 'Insufficient credits', 'code': 402},
              }),
            ]),
          ),
        );
        expect(
          out.modelId,
          'm3',
          reason: 'm2 belongs to the same out-of-credit provider',
        );
        expect(seenModels, ['m1', 'm3']);
        expect(
          registry.resolveAny('m1'),
          isNotNull,
          reason: 'an account problem must never retire the model',
        );
      },
    );

    test(
      'a cut after content: client gets an error frame, model cools down',
      () async {
        final out = await run(
          coreWith(
            () => _cutAfter([
              _sse({
                'choices': [
                  {
                    'delta': {'content': 'half'},
                  },
                ],
              }),
            ]),
          ),
        );
        expect(out.modelId, 'm1');
        final text = await _collect(out.stream!);
        expect(text, contains('half'));
        expect(text, contains('proxy_stream_break'));
        expect(registry.isCoolingDown('p1|m1'), isTrue);
      },
    );

    test('non-streaming 200 with an error object fails over', () async {
      final client = MockClient.streaming((req, bodyStream) async {
        final body = jsonDecode(
          await bodyStream.bytesToString(),
        ) as Map<String, dynamic>;
        seenModels.add(body['model'] as String);
        if (body['model'] == 'm1') {
          return _jsonResp(
            200,
            '{"error":{"message":"Rate limit reached","code":429}}',
          );
        }
        return _jsonResp(
          200,
          jsonEncode({'id': 'ok', 'choices': [], 'model': body['model']}),
        );
      });
      final core = ChatProxyCore(
        registry: registry,
        enabledProviders: () => [p1, p2],
        defaultModel: () => null,
        upstream: UpstreamClient(client),
        logs: logs,
      );
      final out = await core.chat(
        {'model': 'auto', 'stream': false},
        connectTimeout: const Duration(seconds: 5),
        bodyTimeout: const Duration(seconds: 5),
      );
      expect(out.statusCode, 200);
      expect(out.modelId, 'm2');
    });
  });

  group('FailureClassifier — cut tokens / keys', () {
    FailureKind c(int status, String body) =>
        FailureClassifier.classify(status: status, body: body);

    test('token / key wording is an auth problem, whatever the status', () {
      expect(
        c(400, '{"error":{"message":"Your token has been deactivated"}}'),
        FailureKind.auth,
      );
      expect(c(422, 'API token expired'), FailureKind.auth);
      expect(c(429, 'Invalid API key provided'), FailureKind.auth);
      expect(
        c(403, '{"error":{"type":"permission_error","message":"key revoked"}}'),
        FailureKind.auth,
      );
    });

    test(
      'auth failures are retryable and block the provider, never the model',
      () {
        expect(FailureKind.auth.retryable, isTrue);
        expect(FailureKind.auth.retiresModel, isFalse);
      },
    );

    test('402 about credits is the account; a bare 402 retires the model', () {
      expect(
        c(402, '{"error":{"message":"Insufficient credits"}}'),
        FailureKind.accountLimit,
      );
      expect(c(402, 'Payment required'), FailureKind.notFree);
      expect(c(402, ''), FailureKind.notFree);
    });
  });

  group('auto chain keeps every provider reachable', () {
    test('a provider ranked below the cap still gets one slot', () {
      final providers = [
        for (final id in ['p1', 'p2'])
          ProviderConfig(
            id: id,
            name: id.toUpperCase(),
            preset: ProviderPreset.custom,
            baseUrl: 'http://$id/v1',
            modelsPath: '/models',
            chatPath: '/chat/completions',
            enabled: true,
            assumeAllFree: false,
            apiKey: 'k',
          ),
      ];
      final models = [
        // Twelve strong-looking models on p1 …
        for (var i = 0; i < 12; i++) _m('gpt-5-max-pro-$i', 'p1', 'P1'),
        // … and one light model on p2 that would never make the top 5.
        _m('tiny-1b-mini', 'p2', 'P2'),
      ];
      final chain = buildAutoChain(
        models: models,
        providers: providers,
        targetTier: ModelTier.strong,
        maxCandidates: 5,
      );
      expect(chain.length, greaterThanOrEqualTo(6));
      expect(chain.map((c) => c.provider.id), containsAll(['p1', 'p2']));
    });
  });

  group('Anthropic gateway never fakes a completed message', () {
    test('error frame after content → event: error, no message_stop', () async {
      final out = await _collect(
        openAiSseToAnthropicSse(
          _bytes([
            _sse({
              'choices': [
                {
                  'delta': {'content': 'start'},
                },
              ],
            }),
            _sse({
              'error': {'message': 'Provider returned error', 'code': 502},
            }),
          ]),
          'auto',
        ),
      );
      expect(out, contains('event: error'));
      expect(out, contains('overloaded_error'));
      expect(out, isNot(contains('event: message_stop')));
    });

    test('guard break → event: error, no message_stop', () async {
      final guard = SseStreamGuard(
        _cutAfter([
          _sse({
            'choices': [
              {
                'delta': {'content': 'start'},
              },
            ],
          }),
        ]),
        idleTimeout: const Duration(seconds: 5),
      );
      await guard.probe();
      final out = await _collect(
        openAiSseToAnthropicSse(guard.follow(), 'auto'),
      );
      expect(out, contains('event: content_block_delta'));
      expect(out, contains('event: error'));
      expect(out, isNot(contains('event: message_stop')));
    });
  });

  group('JSON body on a streaming request', () {
    test('a completion is re-framed as SSE', () async {
      final text = await _collect(
        UpstreamClient.jsonBodyToSse(
          ProviderApi.openAiCompatible,
          'm',
          jsonEncode({
            'id': 'x',
            'model': 'm',
            'choices': [
              {
                'message': {'role': 'assistant', 'content': 'hello'},
                'finish_reason': 'stop',
              },
            ],
          }),
        ),
      );
      expect(text, contains('"content":"hello"'));
      expect(text, contains('"finish_reason":"stop"'));
      expect(text, contains('data: [DONE]'));
    });

    test('an error object becomes an in-stream error frame', () async {
      final text = await _collect(
        UpstreamClient.jsonBodyToSse(
          ProviderApi.openAiCompatible,
          'm',
          '{"error":{"message":"quota exceeded","code":429}}',
        ),
      );
      expect(text, contains('"error"'));
      expect(text, contains('quota exceeded'));
    });
  });
}
