import 'dart:async';
import 'dart:convert';

import '../models/provider_config.dart';

Map<String, dynamic> encodeUpstreamRequest(
  ProviderApi api,
  String model,
  Map<String, dynamic> body,
) {
  return switch (api) {
    ProviderApi.openAiCompatible => {...body, 'model': model},
    ProviderApi.openAiResponses => _toResponsesRequest(model, body),
    ProviderApi.anthropicMessages => _toAnthropicRequest(model, body),
  };
}

Map<String, dynamic> decodeUpstreamResponse(
  ProviderApi api,
  String model,
  Map<String, dynamic> body,
) {
  return switch (api) {
    ProviderApi.openAiCompatible => body,
    ProviderApi.openAiResponses => _responsesToChat(model, body),
    ProviderApi.anthropicMessages => _anthropicToChat(model, body),
  };
}

Stream<List<int>> adaptUpstreamStream(
  ProviderApi api,
  String model,
  Stream<List<int>> source,
) {
  return switch (api) {
    ProviderApi.openAiCompatible => source,
    ProviderApi.openAiResponses => _responsesSseToChat(model, source),
    ProviderApi.anthropicMessages => _anthropicSseToChat(model, source),
  };
}

Map<String, dynamic> _toResponsesRequest(
  String model,
  Map<String, dynamic> body,
) {
  final input = <Map<String, dynamic>>[];
  for (final raw in body['messages'] as List? ?? const []) {
    if (raw is! Map) continue;
    final message = raw.cast<String, dynamic>();
    final role = message['role']?.toString() ?? 'user';
    if (role == 'tool') {
      input.add({
        'type': 'function_call_output',
        'call_id': message['tool_call_id'] ?? '',
        'output': _contentText(message['content']),
      });
      continue;
    }

    final content = _responsesContent(message['content']);
    if (content.isNotEmpty) {
      input.add({'role': role, 'content': content});
    }

    if (role == 'assistant') {
      for (final rawCall in message['tool_calls'] as List? ?? const []) {
        if (rawCall is! Map) continue;
        final call = rawCall.cast<String, dynamic>();
        final fn =
            (call['function'] as Map?)?.cast<String, dynamic>() ??
            const <String, dynamic>{};
        input.add({
          'type': 'function_call',
          'call_id': call['id'] ?? '',
          'name': fn['name'] ?? '',
          'arguments': fn['arguments'] ?? '{}',
        });
      }
    }
  }

  final out = <String, dynamic>{'model': model, 'input': input};
  _copyIfPresent(body, out, 'stream');
  _copyIfPresent(body, out, 'temperature');
  _copyIfPresent(body, out, 'top_p');
  final maxTokens = body['max_completion_tokens'] ?? body['max_tokens'];
  if (maxTokens != null) out['max_output_tokens'] = maxTokens;

  final tools = body['tools'];
  if (tools is List) {
    out['tools'] = [
      for (final raw in tools)
        if (raw is Map) _responseTool(raw.cast<String, dynamic>()),
    ];
  }
  if (body['tool_choice'] != null) {
    out['tool_choice'] = _responseToolChoice(body['tool_choice']);
  }
  if (body['metadata'] != null) out['metadata'] = body['metadata'];
  return out;
}

List<Map<String, dynamic>> _responsesContent(Object? raw) {
  if (raw is String) {
    return [
      {'type': 'input_text', 'text': raw},
    ];
  }
  if (raw is! List) return [];
  final out = <Map<String, dynamic>>[];
  for (final item in raw) {
    if (item is! Map) continue;
    if (item['type'] == 'text' || item['type'] == 'input_text') {
      out.add({'type': 'input_text', 'text': item['text'] ?? ''});
    } else if (item['type'] == 'image_url') {
      final image = item['image_url'];
      final url = image is Map ? image['url'] : image;
      if (url != null) out.add({'type': 'input_image', 'image_url': url});
    } else if (item['type'] == 'input_image' && item['image_url'] != null) {
      out.add({'type': 'input_image', 'image_url': item['image_url']});
    }
  }
  return out;
}

Map<String, dynamic> _responseTool(Map<String, dynamic> raw) {
  final fn = (raw['function'] as Map?)?.cast<String, dynamic>() ?? raw;
  return {
    'type': 'function',
    'name': fn['name'] ?? '',
    if (fn['description'] != null) 'description': fn['description'],
    'parameters': fn['parameters'] ?? {'type': 'object', 'properties': {}},
    if (fn['strict'] != null) 'strict': fn['strict'],
  };
}

Object _responseToolChoice(Object choice) {
  if (choice is String) return choice;
  if (choice is! Map) return choice;
  if (choice['type'] == 'function') {
    final fn = (choice['function'] as Map?)?.cast<String, dynamic>() ?? choice;
    return {'type': 'function', 'name': fn['name'] ?? ''};
  }
  return choice;
}

Map<String, dynamic> _toAnthropicRequest(
  String model,
  Map<String, dynamic> body,
) {
  final messages = <Map<String, dynamic>>[];
  final system = <String>[];

  void addMessage(String role, Object content) {
    if (messages.isNotEmpty && messages.last['role'] == role) {
      final previous = messages.last['content'];
      if (previous is List && content is List) {
        previous.addAll(content);
        return;
      }
    }
    messages.add({'role': role, 'content': content});
  }

  for (final raw in body['messages'] as List? ?? const []) {
    if (raw is! Map) continue;
    final message = raw.cast<String, dynamic>();
    final role = message['role']?.toString() ?? 'user';
    if (role == 'system' || role == 'developer') {
      final text = _contentText(message['content']);
      if (text.isNotEmpty) system.add(text);
      continue;
    }
    if (role == 'tool') {
      addMessage('user', [
        {
          'type': 'tool_result',
          'tool_use_id': message['tool_call_id'] ?? '',
          'content': _contentText(message['content']),
        },
      ]);
      continue;
    }

    final isAssistant = role == 'assistant';
    final content = _anthropicContent(message['content']);
    if (isAssistant) {
      for (final rawCall in message['tool_calls'] as List? ?? const []) {
        if (rawCall is! Map) continue;
        final call = rawCall.cast<String, dynamic>();
        final fn =
            (call['function'] as Map?)?.cast<String, dynamic>() ??
            const <String, dynamic>{};
        content.add({
          'type': 'tool_use',
          'id': call['id'] ?? '',
          'name': fn['name'] ?? '',
          'input': _decodeArguments(fn['arguments']),
        });
      }
    }
    addMessage(
      isAssistant ? 'assistant' : 'user',
      content.isEmpty ? '' : content,
    );
  }

  final maxTokens = body['max_completion_tokens'] ?? body['max_tokens'];
  final out = <String, dynamic>{
    'model': model,
    'max_tokens': maxTokens ?? 4096,
    'messages': messages,
  };
  if (system.isNotEmpty) out['system'] = system.join('\n\n');
  _copyIfPresent(body, out, 'stream');
  _copyIfPresent(body, out, 'temperature');
  _copyIfPresent(body, out, 'top_p');
  if (body['stop'] is List) out['stop_sequences'] = body['stop'];

  final tools = body['tools'];
  if (tools is List) {
    out['tools'] = [
      for (final raw in tools)
        if (raw is Map) _anthropicTool(raw.cast<String, dynamic>()),
    ];
  }
  if (body['tool_choice'] != null) {
    out['tool_choice'] = _anthropicToolChoice(body['tool_choice']);
  }
  return out;
}

List<Map<String, dynamic>> _anthropicContent(Object? raw) {
  if (raw is String) {
    return [
      {'type': 'text', 'text': raw},
    ];
  }
  if (raw is! List) return [];
  final out = <Map<String, dynamic>>[];
  for (final item in raw) {
    if (item is! Map) continue;
    if (item['type'] == 'text') {
      out.add({'type': 'text', 'text': item['text'] ?? ''});
    } else if (item['type'] == 'image_url') {
      final image = item['image_url'];
      final url = image is Map ? image['url'] : image;
      if (url is String) {
        final data = RegExp(r'^data:(image/[^;]+);base64,(.+)$')
            .firstMatch(url);
        out.add({
          'type': 'image',
          'source': data == null
              ? {'type': 'url', 'url': url}
              : {
                  'type': 'base64',
                  'media_type': data.group(1),
                  'data': data.group(2),
                },
        });
      }
    }
  }
  return out;
}

Map<String, dynamic> _anthropicTool(Map<String, dynamic> raw) {
  final fn = (raw['function'] as Map?)?.cast<String, dynamic>() ?? raw;
  return {
    'name': fn['name'] ?? '',
    if (fn['description'] != null) 'description': fn['description'],
    'input_schema': fn['parameters'] ?? {'type': 'object', 'properties': {}},
  };
}

Object _anthropicToolChoice(Object choice) {
  if (choice is String) {
    return switch (choice) {
      'required' => {'type': 'any'},
      'none' => {'type': 'none'},
      _ => {'type': choice},
    };
  }
  if (choice is! Map) return choice;
  if (choice['type'] == 'function') {
    final fn = (choice['function'] as Map?)?.cast<String, dynamic>() ?? choice;
    return {'type': 'tool', 'name': fn['name'] ?? ''};
  }
  if (choice['type'] == 'required') return {'type': 'any'};
  return choice;
}

Map<String, dynamic> _responsesToChat(String model, Map<String, dynamic> body) {
  final text = StringBuffer();
  final calls = <Map<String, dynamic>>[];
  for (final raw in body['output'] as List? ?? const []) {
    if (raw is! Map) continue;
    final item = raw.cast<String, dynamic>();
    if (item['type'] == 'function_call') {
      calls.add({
        'id': item['call_id'] ?? item['id'] ?? '',
        'type': 'function',
        'function': {
          'name': item['name'] ?? '',
          'arguments': item['arguments'] ?? '{}',
        },
      });
    } else if (item['type'] == 'message') {
      for (final content in item['content'] as List? ?? const []) {
        if (content is Map && content['type'] == 'output_text') {
          text.write(content['text'] ?? '');
        }
      }
    }
  }
  final usage =
      (body['usage'] as Map?)?.cast<String, dynamic>() ??
      const <String, dynamic>{};
  final status = body['status'];
  return {
    'id': body['id'] ?? 'chatcmpl_${DateTime.now().microsecondsSinceEpoch}',
    'object': 'chat.completion',
    'created': DateTime.now().millisecondsSinceEpoch ~/ 1000,
    'model': model,
    'choices': [
      {
        'index': 0,
        'message': {
          'role': 'assistant',
          'content': text.isEmpty ? null : text.toString(),
          if (calls.isNotEmpty) 'tool_calls': calls,
        },
        'finish_reason': calls.isNotEmpty
            ? 'tool_calls'
            : (status == 'incomplete' ? 'length' : 'stop'),
      },
    ],
    'usage': {
      'prompt_tokens': usage['input_tokens'] ?? 0,
      'completion_tokens': usage['output_tokens'] ?? 0,
      'total_tokens':
          (usage['input_tokens'] as num? ?? 0) +
          (usage['output_tokens'] as num? ?? 0),
    },
  };
}

Map<String, dynamic> _anthropicToChat(String model, Map<String, dynamic> body) {
  final content = StringBuffer();
  final calls = <Map<String, dynamic>>[];
  for (final raw in body['content'] as List? ?? const []) {
    if (raw is! Map) continue;
    if (raw['type'] == 'text') {
      content.write(raw['text'] ?? '');
    } else if (raw['type'] == 'tool_use') {
      calls.add({
        'id': raw['id'] ?? '',
        'type': 'function',
        'function': {
          'name': raw['name'] ?? '',
          'arguments': jsonEncode(raw['input'] ?? const {}),
        },
      });
    }
  }
  final usage =
      (body['usage'] as Map?)?.cast<String, dynamic>() ??
      const <String, dynamic>{};
  return {
    'id': body['id'] ?? 'chatcmpl_${DateTime.now().microsecondsSinceEpoch}',
    'object': 'chat.completion',
    'created': DateTime.now().millisecondsSinceEpoch ~/ 1000,
    'model': model,
    'choices': [
      {
        'index': 0,
        'message': {
          'role': 'assistant',
          'content': content.isEmpty ? null : content.toString(),
          if (calls.isNotEmpty) 'tool_calls': calls,
        },
        'finish_reason': switch (body['stop_reason']) {
          'tool_use' => 'tool_calls',
          'max_tokens' => 'length',
          _ => 'stop',
        },
      },
    ],
    'usage': {
      'prompt_tokens': usage['input_tokens'] ?? 0,
      'completion_tokens': usage['output_tokens'] ?? 0,
      'total_tokens':
          (usage['input_tokens'] as num? ?? 0) +
          (usage['output_tokens'] as num? ?? 0),
    },
  };
}

Stream<List<int>> _responsesSseToChat(
  String model,
  Stream<List<int>> source,
) async* {
  var id = 'chatcmpl_${DateTime.now().microsecondsSinceEpoch}';
  var started = false;
  var finished = false;
  var finishReason = 'stop';

  Stream<List<int>> chunk(
    Map<String, dynamic> delta, {
    String? reason,
    Map<String, dynamic>? usage,
  }) {
    return Stream.value(
      utf8.encode(
        'data: ${jsonEncode({
          'id': id,
          'object': 'chat.completion.chunk',
          'created': DateTime.now().millisecondsSinceEpoch ~/ 1000,
          'model': model,
          'choices': [
            {'index': 0, 'delta': delta, 'finish_reason': reason},
          ],
          ...?_optionalUsage(usage),
        })}\n\n',
      ),
    );
  }

  await for (final event in _sseEvents(source)) {
    final type = event['type'];
    if (type == 'response.created' || type == 'response.in_progress') {
      final response = (event['response'] as Map?)?.cast<String, dynamic>();
      id = response?['id']?.toString() ?? id;
      if (!started) {
        started = true;
        yield* chunk({'role': 'assistant'});
      }
    } else if (type == 'response.output_item.added') {
      final item = (event['item'] as Map?)?.cast<String, dynamic>();
      if (item?['type'] == 'function_call') {
        finishReason = 'tool_calls';
        final index = (event['output_index'] as num?)?.toInt() ?? 0;
        yield* chunk({
          'tool_calls': [
            {
              'index': index,
              'id': item?['call_id'] ?? item?['id'] ?? '',
              'type': 'function',
              'function': {'name': item?['name'] ?? '', 'arguments': ''},
            },
          ],
        });
      }
    } else if (type == 'response.output_text.delta') {
      if (!started) {
        started = true;
        yield* chunk({'role': 'assistant'});
      }
      final delta = event['delta'];
      if (delta is String && delta.isNotEmpty) {
        yield* chunk({'content': delta});
      }
    } else if (type == 'response.function_call_arguments.delta') {
      final index = (event['output_index'] as num?)?.toInt() ?? 0;
      yield* chunk({
        'tool_calls': [
          {
            'index': index,
            'function': {'arguments': event['delta'] ?? ''},
          },
        ],
      });
    } else if (type == 'response.completed') {
      final response =
          (event['response'] as Map?)?.cast<String, dynamic>() ??
          const <String, dynamic>{};
      id = response['id']?.toString() ?? id;
      final usage = (response['usage'] as Map?)?.cast<String, dynamic>();
      yield* chunk(
        const {},
        reason: finishReason,
        usage: usage == null
            ? null
            : {
                'prompt_tokens': usage['input_tokens'] ?? 0,
                'completion_tokens': usage['output_tokens'] ?? 0,
                'total_tokens':
                    (usage['input_tokens'] as num? ?? 0) +
                    (usage['output_tokens'] as num? ?? 0),
              },
      );
      finished = true;
    } else if (type == 'response.failed' || type == 'error') {
      throw FormatException(
        'Responses API stream failed: ${event['error'] ?? event}',
      );
    }
  }
  if (!started) yield* chunk({'role': 'assistant'});
  if (!finished) yield* chunk(const {}, reason: finishReason);
  yield utf8.encode('data: [DONE]\n\n');
}

Stream<List<int>> _anthropicSseToChat(
  String model,
  Stream<List<int>> source,
) async* {
  var id = 'chatcmpl_${DateTime.now().microsecondsSinceEpoch}';
  var finishReason = 'stop';
  var started = false;
  var finished = false;
  final toolIndices = <int, int>{};
  Map<String, dynamic>? finalUsage;

  Stream<List<int>> chunk(
    Map<String, dynamic> delta, {
    String? reason,
    Map<String, dynamic>? usage,
  }) {
    return Stream.value(
      utf8.encode(
        'data: ${jsonEncode({
          'id': id,
          'object': 'chat.completion.chunk',
          'created': DateTime.now().millisecondsSinceEpoch ~/ 1000,
          'model': model,
          'choices': [
            {'index': 0, 'delta': delta, 'finish_reason': reason},
          ],
          ...?_optionalUsage(usage),
        })}\n\n',
      ),
    );
  }

  await for (final event in _sseEvents(source)) {
    switch (event['type']) {
      case 'message_start':
        final message = (event['message'] as Map?)?.cast<String, dynamic>();
        id = message?['id']?.toString() ?? id;
        finalUsage = (message?['usage'] as Map?)?.cast<String, dynamic>();
        if (!started) {
          started = true;
          yield* chunk({'role': 'assistant'});
        }
      case 'content_block_start':
        final block = (event['content_block'] as Map?)?.cast<String, dynamic>();
        if (block?['type'] == 'tool_use') {
          final index = (event['index'] as num?)?.toInt() ?? 0;
          final toolIndex = toolIndices.length;
          toolIndices[index] = toolIndex;
          finishReason = 'tool_calls';
          yield* chunk({
            'tool_calls': [
              {
                'index': toolIndex,
                'id': block?['id'] ?? '',
                'type': 'function',
                'function': {'name': block?['name'] ?? '', 'arguments': ''},
              },
            ],
          });
        }
      case 'content_block_delta':
        final delta = (event['delta'] as Map?)?.cast<String, dynamic>();
        if (delta?['type'] == 'text_delta') {
          yield* chunk({'content': delta?['text'] ?? ''});
        } else if (delta?['type'] == 'input_json_delta') {
          final blockIndex = (event['index'] as num?)?.toInt() ?? 0;
          final toolIndex = toolIndices[blockIndex];
          if (toolIndex != null) {
            yield* chunk({
              'tool_calls': [
                {
                  'index': toolIndex,
                  'function': {'arguments': delta?['partial_json'] ?? ''},
                },
              ],
            });
          }
        }
      case 'message_delta':
        final delta = (event['delta'] as Map?)?.cast<String, dynamic>();
        finishReason = switch (delta?['stop_reason']) {
          'tool_use' => 'tool_calls',
          'max_tokens' => 'length',
          _ => 'stop',
        };
        finalUsage = {
          ...?finalUsage,
          ...?((event['usage'] as Map?)?.cast<String, dynamic>()),
        };
      case 'message_stop':
        final usage = finalUsage;
        yield* chunk(
          const {},
          reason: finishReason,
          usage: usage == null
              ? null
              : {
                  'prompt_tokens': usage['input_tokens'] ?? 0,
                  'completion_tokens': usage['output_tokens'] ?? 0,
                  'total_tokens':
                      (usage['input_tokens'] as num? ?? 0) +
                      (usage['output_tokens'] as num? ?? 0),
                },
        );
        finished = true;
      case 'error':
        throw FormatException(
          'Anthropic stream failed: ${event['error'] ?? event}',
        );
    }
  }
  if (!started) yield* chunk({'role': 'assistant'});
  if (!finished) yield* chunk(const {}, reason: finishReason);
  yield utf8.encode('data: [DONE]\n\n');
}

Stream<Map<String, dynamic>> _sseEvents(Stream<List<int>> stream) async* {
  var data = <String>[];
  await for (final line
      in stream.transform(utf8.decoder).transform(const LineSplitter())) {
    if (line.isEmpty) {
      if (data.isNotEmpty) {
        final value = _decodeSseData(data);
        if (value != null) yield value;
      }
      data = [];
    } else if (line.startsWith('data:')) {
      data.add(line.substring(5).trimLeft());
    }
  }
  if (data.isNotEmpty) {
    final value = _decodeSseData(data);
    if (value != null) yield value;
  }
}

Map<String, dynamic>? _decodeSseData(List<String> lines) {
  final value = lines.join('\n');
  if (value == '[DONE]') return null;
  final decoded = jsonDecode(value);
  return decoded is Map<String, dynamic> ? decoded : null;
}

String _contentText(Object? content) {
  if (content is String) return content;
  if (content is List) {
    return content
        .whereType<Map>()
        .where((part) => part['type'] == 'text')
        .map((part) => part['text'] ?? '')
        .join();
  }
  return content?.toString() ?? '';
}

Object _decodeArguments(Object? raw) {
  if (raw is Map) return raw;
  if (raw is! String || raw.isEmpty) return const <String, dynamic>{};
  try {
    final decoded = jsonDecode(raw);
    return decoded is Map ? decoded : const <String, dynamic>{};
  } on FormatException {
    return const <String, dynamic>{};
  }
}

void _copyIfPresent(
  Map<String, dynamic> source,
  Map<String, dynamic> target,
  String key,
) {
  if (source.containsKey(key)) target[key] = source[key];
}

Map<String, dynamic>? _optionalUsage(Map<String, dynamic>? usage) =>
    usage == null ? null : {'usage': usage};
