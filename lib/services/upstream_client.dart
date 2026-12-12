import 'dart:async';
import 'dart:convert';
import 'package:http/http.dart' as http;
import '../core/free_model_filter.dart';
import '../core/utils.dart';
import '../models/model_info.dart';
import '../models/provider_config.dart';
import 'upstream_api_adapter.dart';

class ModelsOutcome {
  final List<ModelInfo> models;
  final String? error;
  final int? statusCode;

  const ModelsOutcome({required this.models, this.error, this.statusCode});

  bool get ok => error == null;
}

/// Thin OpenAI-compatible client used for both model listing and chat
/// forwarding. Works for OpenRouter, Groq and Google Gemini's
/// OpenAI-compatibility endpoint, plus any custom provider.
class UpstreamClient {
  UpstreamClient(this._client);

  http.Client _client;

  /// Swaps the underlying client — used when the upstream route setting
  /// (direct / system proxy / custom proxy) changes while the app runs.
  /// Requests already in flight finish on the old client.
  void replaceClient(http.Client next) {
    if (identical(next, _client)) return;
    _client.close();
    _client = next;
  }

  /// Closes the underlying client (provider disposal).
  void dispose() => _client.close();
  static const defaultTimeout = Duration(seconds: 20);

  Map<String, String> _headers(ProviderConfig p, {bool json = false}) {
    final h = <String, String>{...p.extraHeaders};
    if (json) h['content-type'] = 'application/json';
    h['accept'] = 'application/json';
    if (p.apiType == ProviderApi.anthropicMessages) {
      if (p.apiKey.isNotEmpty && !_hasHeader(h, 'x-api-key')) {
        h['x-api-key'] = p.apiKey;
      }
      if (!_hasHeader(h, 'anthropic-version')) {
        h['anthropic-version'] = '2023-06-01';
      }
    } else if (p.apiKey.isNotEmpty && !_hasHeader(h, 'authorization')) {
      h['authorization'] = 'Bearer ${p.apiKey}';
    }
    return h;
  }

  bool _hasHeader(Map<String, String> headers, String name) =>
      headers.keys.any((key) => key.toLowerCase() == name);

  Future<ModelsOutcome> listModels(
    ProviderConfig p, {
    http.Client? client,
    Duration timeout = defaultTimeout,
  }) async {
    if (p.baseUrl.trim().isEmpty) {
      return const ModelsOutcome(models: [], error: 'Base URL not configured');
    }
    final url = joinUrl(p.baseUrl, p.modelsPath);
    try {
      final req = http.Request('GET', Uri.parse(url))
        ..headers.addAll(_headers(p));
      final resp = await (client ?? _client).send(req).timeout(timeout);
      final text = await resp.stream.bytesToString().timeout(timeout);
      if (resp.statusCode != 200) {
        return ModelsOutcome(
          models: const [],
          statusCode: resp.statusCode,
          error: 'HTTP ${resp.statusCode}: ${snippet(text)}',
        );
      }
      final decoded = jsonDecode(text);
      if (decoded is! Map<String, dynamic>) {
        return const ModelsOutcome(models: [], error: 'Unexpected /models payload');
      }
      return ModelsOutcome(models: parseModels(p, decoded));
    } on TimeoutException {
      return ModelsOutcome(
          models: const [], error: 'Timed out after ${timeout.inSeconds}s');
    } catch (e) {
      return ModelsOutcome(models: const [], error: e.toString());
    }
  }

  /// Parses OpenAI-style (`data: [...]`) or Gemini-native (`models: [...]`)
  /// listing payloads and applies the free-model filter. Pure & unit-tested.
  static List<ModelInfo> parseModels(
      ProviderConfig p, Map<String, dynamic> json) {
    var rawList = (json['data'] as List?) ?? (json['models'] as List?);
    rawList ??= const [];
    final now = DateTime.now();
    final out = <ModelInfo>[];
    for (final item in rawList) {
      if (item is! Map<String, dynamic>) continue;
      var id = (item['id'] ?? item['name'] ?? '').toString().trim();
      if (id.isEmpty) continue;
      // Gemini native listings use `models/gemini-...`.
      id = id.replaceFirst(RegExp(r'^models/', caseSensitive: false), '');
      var displayName = (item['name'] ?? item['display_name'])?.toString();
      if (displayName != null &&
          displayName.replaceFirst(RegExp(r'^models/', caseSensitive: false), '') ==
              id) {
        displayName = null;
      }

      double? promptPrice;
      double? completionPrice;
      final pricing = item['pricing'];
      if (pricing is Map<String, dynamic>) {
        promptPrice = parsePrice(pricing['prompt']);
        completionPrice = parsePrice(pricing['completion']);
      }
      final contextRaw = item['context_length'] ??
          item['context_window'] ??
          item['input_token_limit'] ??
          item['contextWindow'];

      // Release date (epoch seconds) — OpenRouter / OpenAI style. Used by the
      // auto router to prefer the newer generation among equally strong models.
      final createdRaw = item['created'] ?? item['created_at'];
      int? created;
      if (createdRaw is num) {
        created = createdRaw.toInt();
      } else if (createdRaw is String) {
        created = int.tryParse(createdRaw.split('.').first);
        final parsedDate = DateTime.tryParse(createdRaw);
        if (created == null && parsedDate != null) {
          created = parsedDate.millisecondsSinceEpoch ~/ 1000;
        }
      }

      out.add(ModelInfo(
        id: id,
        providerId: p.id,
        providerName: p.name,
        displayName: displayName,
        promptPrice: promptPrice,
        completionPrice: completionPrice,
        contextLength: contextRaw is num ? contextRaw.toInt() : null,
        isFree: FreeModelFilter.isFree(
          modelId: id,
          promptPrice: promptPrice,
          completionPrice: completionPrice,
          assumeProviderFree: p.assumeAllFree,
        ),
        ownedBy: item['owned_by']?.toString(),
        created: created,
        lastSeen: now,
      ));
    }
    out.sort((a, b) => a.id.compareTo(b.id));
    return out;
  }

  /// The exact chat endpoint a request to [p] goes to (shown in test
  /// results so a failure is reproducible with curl).
  static String chatUrl(ProviderConfig p) {
    final path = p.chatPath.trim().isEmpty ||
            (p.apiType != ProviderApi.openAiCompatible &&
                p.chatPath.trim() == ProviderApi.openAiCompatible.defaultChatPath)
        ? p.apiType.defaultChatPath
        : p.chatPath;
    return joinUrl(p.baseUrl, path);
  }

  /// Sends an OpenAI-compatible chat completion. Returns the raw streamed
  /// response so callers can pipe SSE straight through or buffer JSON.
  /// The `model` field of [body] is overwritten with [model].
  Future<http.StreamedResponse> sendChat(
    ProviderConfig p,
    String model,
    Map<String, dynamic> body, {
    http.Client? client,
    Duration timeout = const Duration(seconds: 90),
  }) async {
    final url = chatUrl(p);
    final requestHeaders = _headers(p, json: true);
    if (body['stream'] == true) {
      requestHeaders.removeWhere((name, _) => name.toLowerCase() == 'accept');
      requestHeaders['accept'] = 'text/event-stream';
    }
    final req = http.Request('POST', Uri.parse(url))
      ..headers.addAll(requestHeaders)
      ..body = jsonEncode(encodeUpstreamRequest(p.apiType, model, body));
    final resp = await (client ?? _client).send(req).timeout(
          timeout,
          onTimeout: () => throw TimeoutException(
              'Upstream did not respond within ${timeout.inSeconds}s'),
        );
    final ok = resp.statusCode >= 200 && resp.statusCode < 300;
    if (!ok) return resp;

    final isEventStream =
        (resp.headers['content-type'] ?? '').toLowerCase().contains('event-stream');

    // An upstream that ignores `stream: true` answers 200 with plain JSON.
    // Re-frame it as SSE so neither the client nor the stream guard sees a
    // "stream" without a single event (which used to look like a broken one).
    if (body['stream'] == true && !isEventStream) {
      final raw = await resp.stream.bytesToString().timeout(timeout);
      return http.StreamedResponse(
        jsonBodyToSse(p.apiType, model, raw),
        resp.statusCode,
        request: resp.request,
        headers: _sseHeaders(resp.headers),
        isRedirect: resp.isRedirect,
        persistentConnection: resp.persistentConnection,
        reasonPhrase: resp.reasonPhrase,
      );
    }

    if (p.apiType == ProviderApi.openAiCompatible) {
      return resp;
    }
    if (body['stream'] == true) {
      return http.StreamedResponse(
        adaptUpstreamStream(p.apiType, model, resp.stream),
        resp.statusCode,
        request: resp.request,
        headers: _sseHeaders(resp.headers),
        isRedirect: resp.isRedirect,
        persistentConnection: resp.persistentConnection,
        reasonPhrase: resp.reasonPhrase,
      );
    }

    final raw = await resp.stream.bytesToString().timeout(timeout);
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Unexpected upstream response payload');
    }
    // A 200 that carries an error object (gateways do this) is passed through
    // untouched so the failover core can classify and fail over on it.
    if (isErrorObject(decoded)) {
      return http.StreamedResponse(
        Stream.value(utf8.encode(raw)),
        resp.statusCode,
        request: resp.request,
        headers: Map<String, String>.from(resp.headers)
          ..remove('content-length')
          ..remove('content-encoding'),
        isRedirect: resp.isRedirect,
        persistentConnection: resp.persistentConnection,
        reasonPhrase: resp.reasonPhrase,
      );
    }
    final converted = decodeUpstreamResponse(p.apiType, model, decoded);
    final headers = Map<String, String>.from(resp.headers)
      ..remove('content-length')
      ..remove('content-encoding')
      ..['content-type'] = 'application/json; charset=utf-8';
    return http.StreamedResponse(
      Stream.value(utf8.encode(jsonEncode(converted))),
      resp.statusCode,
      request: resp.request,
      headers: headers,
      isRedirect: resp.isRedirect,
      persistentConnection: resp.persistentConnection,
      reasonPhrase: resp.reasonPhrase,
    );
  }

  static Map<String, String> _sseHeaders(Map<String, String> original) =>
      Map<String, String>.from(original)
        ..remove('content-length')
        ..remove('content-encoding')
        ..['content-type'] = 'text/event-stream; charset=utf-8';

  /// Turns a JSON body that arrived on a *streaming* request into chat-style
  /// SSE: an error object becomes an in-stream error frame (the guard fails
  /// over on it), anything else is a completion re-framed chunk by chunk.
  static Stream<List<int>> jsonBodyToSse(
      ProviderApi api, String model, String raw) {
    Map<String, dynamic> decoded;
    try {
      final d = jsonDecode(raw);
      if (d is! Map<String, dynamic>) {
        throw const FormatException('not a JSON object');
      }
      decoded = d;
    } catch (_) {
      return Stream.value(utf8.encode(
          'data: ${jsonEncode({
                'error': {'message': 'Upstream answered a stream request with a non-JSON body: ${snippet(raw)}'},
              })}\n\n'));
    }
    if (isErrorObject(decoded)) {
      return Stream.value(utf8.encode('data: ${jsonEncode(decoded)}\n\n'));
    }
    return completionToSse(decodeUpstreamResponse(api, model, decoded));
  }

  static String snippet(String s) => s.length > 300 ? '${s.substring(0, 300)}…' : s;
}
