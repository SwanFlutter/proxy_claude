import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:proxy_claude/models/provider_config.dart';
import 'package:proxy_claude/services/upstream_client.dart';

void main() {
  group('upstream API modes', () {
    test('provider API mode survives persistence and old config defaults', () {
      final provider = ProviderConfig.defaultFor(ProviderPreset.custom)
          .copyWith(apiType: ProviderApi.anthropicMessages);
      expect(
        ProviderConfig.fromJson(provider.toJson()).apiType,
        ProviderApi.anthropicMessages,
      );
      // Stream-only flag survives persistence; legacy records default off.
      final streamOnly = ProviderConfig.defaultFor(ProviderPreset.custom)
          .copyWith(forceStream: true);
      expect(
        ProviderConfig.fromJson(streamOnly.toJson()).forceStream,
        isTrue,
      );
      expect(
        ProviderConfig.fromJson({
          'id': 'legacy2',
          'name': 'Legacy2',
          'preset': ProviderPreset.custom.index,
          'baseUrl': 'https://example.test/v1',
          'modelsPath': '/models',
          'chatPath': '/chat/completions',
          'enabled': true,
          'assumeAllFree': false,
        }).forceStream,
        isFalse,
      );
      expect(
        ProviderConfig.fromJson({
          'id': 'legacy',
          'name': 'Legacy',
          'preset': ProviderPreset.custom.index,
          'baseUrl': 'https://example.test/v1',
          'modelsPath': '/models',
          'chatPath': '/chat/completions',
          'enabled': true,
          'assumeAllFree': false,
        }).apiType,
        ProviderApi.openAiCompatible,
      );
    });

    test(
      'Responses API request and response adapt to chat completions',
      () async {
        late http.BaseRequest sent;
        late Map<String, dynamic> sentBody;
        final client = MockClient.streaming((request, body) async {
          sent = request;
          sentBody =
              jsonDecode(await body.bytesToString()) as Map<String, dynamic>;
          return http.StreamedResponse(
            Stream.value(
              utf8.encode(
                jsonEncode({
                  'id': 'resp_1',
                  'status': 'completed',
                  'output': [
                    {
                      'type': 'message',
                      'content': [
                        {'type': 'output_text', 'text': 'Hello'},
                      ],
                    },
                  ],
                  'usage': {'input_tokens': 3, 'output_tokens': 1},
                }),
              ),
            ),
            200,
            headers: {'content-type': 'application/json'},
          );
        });
        final provider = ProviderConfig(
          id: 'responses',
          name: 'Responses',
          preset: ProviderPreset.custom,
          apiType: ProviderApi.openAiResponses,
          baseUrl: 'https://example.test/v1/',
          modelsPath: '/models',
          chatPath: '/chat/completions',
          enabled: true,
          assumeAllFree: false,
          apiKey: 'secret',
        );

        final response = await UpstreamClient(client)
            .sendChat(provider, 'model-a', {
              'messages': [
                {'role': 'user', 'content': 'Hi'},
              ],
              'max_tokens': 100,
            });
        final result = jsonDecode(
          await response.stream.bytesToString(),
        ) as Map<String, dynamic>;

        expect(sent.url.path, '/v1/responses');
        expect(sent.headers['authorization'], 'Bearer secret');
        expect(sentBody['model'], 'model-a');
        expect(sentBody['input'], [
          {
            'role': 'user',
            'content': [
              {'type': 'input_text', 'text': 'Hi'},
            ],
          },
        ]);
        expect(sentBody['max_output_tokens'], 100);
        expect(result['object'], 'chat.completion');
        expect(result['choices'][0]['message']['content'], 'Hello');
        expect(result['usage']['total_tokens'], 4);
        client.close();
      },
    );

    test(
      'Anthropic Messages uses native auth and translates chat requests',
      () async {
        late http.BaseRequest sent;
        late Map<String, dynamic> sentBody;
        final client = MockClient.streaming((request, body) async {
          sent = request;
          sentBody =
              jsonDecode(await body.bytesToString()) as Map<String, dynamic>;
          return http.StreamedResponse(
            Stream.value(
              utf8.encode(
                jsonEncode({
                  'id': 'msg_1',
                  'content': [
                    {'type': 'text', 'text': 'Hello'},
                  ],
                  'stop_reason': 'end_turn',
                  'usage': {'input_tokens': 3, 'output_tokens': 1},
                }),
              ),
            ),
            200,
            headers: {'content-type': 'application/json'},
          );
        });
        final provider = ProviderConfig(
          id: 'claude',
          name: 'Claude',
          preset: ProviderPreset.custom,
          apiType: ProviderApi.anthropicMessages,
          baseUrl: 'https://api.anthropic.com/v1',
          modelsPath: '/models',
          chatPath: '/messages',
          enabled: true,
          assumeAllFree: false,
          apiKey: 'secret',
        );

        final response = await UpstreamClient(client)
            .sendChat(provider, 'claude-model', {
              'messages': [
                {'role': 'system', 'content': 'Be helpful.'},
                {'role': 'user', 'content': 'Hi'},
              ],
              'max_tokens': 100,
            });
        final result = jsonDecode(
          await response.stream.bytesToString(),
        ) as Map<String, dynamic>;

        expect(sent.url.path, '/v1/messages');
        expect(sent.headers['x-api-key'], 'secret');
        expect(sent.headers['anthropic-version'], '2023-06-01');
        expect(sent.headers.containsKey('authorization'), isFalse);
        expect(sentBody['system'], 'Be helpful.');
        expect(sentBody['max_tokens'], 100);
        expect(sentBody['messages'], [
          {
            'role': 'user',
            'content': [
              {'type': 'text', 'text': 'Hi'},
            ],
          },
        ]);
        expect(result['choices'][0]['message']['content'], 'Hello');
        expect(result['choices'][0]['finish_reason'], 'stop');
        client.close();
      },
    );

    test(
      'Responses and Anthropic event streams become chat completion chunks',
      () async {
        final scenarios = [
          (
            api: ProviderApi.openAiResponses,
            path: '/responses',
            events: [
              {
                'type': 'response.created',
                'response': {'id': 'resp_stream'},
              },
              {'type': 'response.output_text.delta', 'delta': 'Hello'},
              {
                'type': 'response.completed',
                'response': {
                  'id': 'resp_stream',
                  'usage': {'input_tokens': 2, 'output_tokens': 1},
                },
              },
            ],
          ),
          (
            api: ProviderApi.anthropicMessages,
            path: '/messages',
            events: [
              {
                'type': 'message_start',
                'message': {
                  'id': 'msg_stream',
                  'usage': {'input_tokens': 2},
                },
              },
              {
                'type': 'content_block_delta',
                'index': 0,
                'delta': {'type': 'text_delta', 'text': 'Hello'},
              },
              {
                'type': 'message_delta',
                'delta': {'stop_reason': 'end_turn'},
                'usage': {'output_tokens': 1},
              },
              {'type': 'message_stop'},
            ],
          ),
        ];

        for (final scenario in scenarios) {
          late http.BaseRequest sent;
          final payload = scenario.events
              .map((event) => 'data: ${jsonEncode(event)}\n\n')
              .join();
          final client = MockClient.streaming((request, _) async {
            sent = request;
            return http.StreamedResponse(
              Stream.value(utf8.encode(payload)),
              200,
              headers: {'content-type': 'text/event-stream'},
            );
          });
          final provider = ProviderConfig(
            id: 'streaming',
            name: 'Streaming',
            preset: ProviderPreset.custom,
            apiType: scenario.api,
            baseUrl: 'https://example.test/v1',
            modelsPath: '/models',
            chatPath: '/chat/completions',
            enabled: true,
            assumeAllFree: false,
            apiKey: 'secret',
          );

          final response = await UpstreamClient(client)
              .sendChat(provider, 'model-a', {
                'stream': true,
                'messages': [
                  {'role': 'user', 'content': 'Hi'},
                ],
              });
          final output = await response.stream.bytesToString();

          expect(sent.url.path, '/v1${scenario.path}');
          expect(sent.headers['accept'], 'text/event-stream');
          expect(
            response.headers['content-type'],
            startsWith('text/event-stream'),
          );
          expect(output, contains('"content":"Hello"'));
          expect(output, contains('"finish_reason":"stop"'));
          expect(output, endsWith('data: [DONE]\n\n'));
          client.close();
        }
      },
    );

    test(
      'stream-only provider forces stream:true on completions and '
      'aggregates the SSE reply back to JSON',
      () async {
        late Map<String, dynamic> sentBody;
        Map<String, dynamic> chunk(String content) => {
              'id': 'chatcmpl_jarvis',
              'object': 'chat.completion.chunk',
              'created': 1,
              'model': 'jarvis',
              'choices': [
                {
                  'index': 0,
                  'delta': {'content': content},
                  'finish_reason': null,
                },
              ],
            };
        const done = 'data: [DONE]\n\n';
        final payload = [
              chunk('Hel'),
              chunk('lo'),
              {
                'id': 'chatcmpl_jarvis',
                'object': 'chat.completion.chunk',
                'created': 1,
                'model': 'jarvis',
                'choices': [
                  {'index': 0, 'delta': {}, 'finish_reason': 'stop'},
                ],
                'usage': {
                  'prompt_tokens': 3,
                  'completion_tokens': 1,
                  'total_tokens': 4,
                },
              },
            ].map((c) => 'data: ${jsonEncode(c)}\n\n').join() +
            done;
        final client = MockClient.streaming((request, body) async {
          sentBody =
              jsonDecode(await body.bytesToString()) as Map<String, dynamic>;
          // Jarvis-style gateways reject stream:false outright.
          if (sentBody['stream'] != true) {
            return http.StreamedResponse(
              Stream.value(utf8.encode(jsonEncode({
                'error': {'message': 'set stream to true'},
              }))),
              400,
              headers: {'content-type': 'application/json'},
            );
          }
          return http.StreamedResponse(
            Stream.value(utf8.encode(payload)),
            200,
            headers: {'content-type': 'text/event-stream'},
          );
        });
        final provider = ProviderConfig(
          id: 'jarvis',
          name: 'Jarvis',
          preset: ProviderPreset.custom,
          baseUrl: 'https://example.test/v1',
          modelsPath: '/models',
          chatPath: '/chat/completions',
          enabled: true,
          assumeAllFree: false,
          forceStream: true,
          apiKey: 'secret',
        );

        // Client asked for a buffered (non-streaming) reply…
        final response = await UpstreamClient(client)
            .sendChat(provider, 'jarvis', {
              'stream': false,
              'messages': [
                {'role': 'user', 'content': 'Hi'},
              ],
            });
        final result = jsonDecode(
          await response.stream.bytesToString(),
        ) as Map<String, dynamic>;

        expect(sentBody['stream'], isTrue, reason: 'upstream forced to stream');
        expect(response.headers['content-type'],
            startsWith('application/json'));
        expect(result['object'], 'chat.completion');
        expect(result['choices'][0]['message']['content'], 'Hello');
        expect(result['choices'][0]['finish_reason'], 'stop');
        expect(result['usage']['total_tokens'], 4);
        client.close();
      },
    );

    test(
      'stream-only provider forces stream:true on responses and '
      'aggregates the SSE reply back to JSON',
      () async {
        late Map<String, dynamic> sentBody;
        final payload = [
          {
            'type': 'response.created',
            'response': {'id': 'resp_jarvis'},
          },
          {'type': 'response.output_text.delta', 'delta': 'Hel'},
          {'type': 'response.output_text.delta', 'delta': 'lo'},
          {
            'type': 'response.completed',
            'response': {
              'id': 'resp_jarvis',
              'usage': {'input_tokens': 3, 'output_tokens': 1},
            },
          },
        ].map((e) => 'data: ${jsonEncode(e)}\n\n').join();
        final client = MockClient.streaming((request, body) async {
          sentBody =
              jsonDecode(await body.bytesToString()) as Map<String, dynamic>;
          if (sentBody['stream'] != true) {
            return http.StreamedResponse(
              Stream.value(utf8.encode(jsonEncode({
                'error': {'message': 'set stream to true'},
              }))),
              400,
              headers: {'content-type': 'application/json'},
            );
          }
          return http.StreamedResponse(
            Stream.value(utf8.encode(payload)),
            200,
            headers: {'content-type': 'text/event-stream'},
          );
        });
        final provider = ProviderConfig(
          id: 'jarvis-responses',
          name: 'Jarvis Responses',
          preset: ProviderPreset.custom,
          apiType: ProviderApi.openAiResponses,
          baseUrl: 'https://example.test/v1',
          modelsPath: '/models',
          chatPath: '/responses',
          enabled: true,
          assumeAllFree: false,
          forceStream: true,
          apiKey: 'secret',
        );

        // No stream flag at all from the client…
        final response = await UpstreamClient(client)
            .sendChat(provider, 'jarvis', {
              'messages': [
                {'role': 'user', 'content': 'Hi'},
              ],
            });
        final result = jsonDecode(
          await response.stream.bytesToString(),
        ) as Map<String, dynamic>;

        expect(sentBody['stream'], isTrue,
            reason: 'responses payload forced to stream');
        expect(response.headers['content-type'],
            startsWith('application/json'));
        expect(result['object'], 'chat.completion');
        expect(result['choices'][0]['message']['content'], 'Hello');
        expect(result['usage']['total_tokens'], 4);
        client.close();
      },
    );

    test('Anthropic model listing uses the native key headers', () async {
      late http.BaseRequest sent;
      final client = MockClient.streaming((request, _) async {
        sent = request;
        return http.StreamedResponse(
          Stream.value(
            utf8.encode(
              jsonEncode({
                'data': [
                  {'id': 'claude-sonnet-4', 'display_name': 'Claude Sonnet 4'},
                ],
              }),
            ),
          ),
          200,
          headers: {'content-type': 'application/json'},
        );
      });
      final provider = ProviderConfig(
        id: 'claude',
        name: 'Claude',
        preset: ProviderPreset.custom,
        apiType: ProviderApi.anthropicMessages,
        baseUrl: 'https://api.anthropic.com/v1',
        modelsPath: '/models',
        chatPath: '/messages',
        enabled: true,
        assumeAllFree: false,
        apiKey: 'secret',
      );

      final outcome = await UpstreamClient(client).listModels(provider);

      expect(outcome.ok, isTrue);
      expect(outcome.models.single.id, 'claude-sonnet-4');
      expect(sent.url.path, '/v1/models');
      expect(sent.headers['x-api-key'], 'secret');
      expect(sent.headers['anthropic-version'], '2023-06-01');
      expect(sent.headers.containsKey('authorization'), isFalse);
      client.close();
    });
  });
}
