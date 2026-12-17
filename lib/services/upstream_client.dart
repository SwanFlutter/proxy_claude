import 'dart:async';
import 'dart:convert';
import 'dart:io';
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

  /// Tasks Bytez serves through its OpenAI-compatible `/chat/completions`.
  static const Set<String> _bytezChatTasks = {
    'chat',
    'text-generation',
    'audio-text-to-text',
    'image-text-to-text',
    'video-text-to-text',
  };

  /// Bytez's free plan runs open models up to 7B parameters; larger ones need
  /// purchased credits, so they are not registered as free.
  static const double bytezFreePlanMaxParams = 7;

  Map<String, String> _headers(ProviderConfig p,
      {bool json = false, bool rawKey = false}) {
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
      h['authorization'] = rawKey ? p.apiKey : 'Bearer ${p.apiKey}';
    }
    return h;
  }

  bool _hasHeader(Map<String, String> headers, String name) =>
      headers.keys.any((key) => key.toLowerCase() == name);

  /// True when a refused `Authorization: Bearer …` request may be retried with
  /// the bare key — i.e. when *we* are the ones who added the Bearer header.
  bool _canRetryRawKey(ProviderConfig p) =>
      p.apiKey.isNotEmpty &&
      p.apiType != ProviderApi.anthropicMessages &&
      !_hasHeader(p.extraHeaders, 'authorization');

  /// Some gateways document the bare key in `Authorization` on their own
  /// endpoints (Bytez: `Authorization: BYTEZ_KEY`) while their OpenAI-compatible
  /// path takes `Bearer`. A 401/403 therefore gets one retry without the
  /// prefix instead of failing the provider outright.
  bool _refused(int status) => status == 401 || status == 403;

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
      var resp = await (client ?? _client)
          .send(http.Request('GET', Uri.parse(url))..headers.addAll(_headers(p)))
          .timeout(timeout);
      var text = await resp.stream.bytesToString().timeout(timeout);
      if (_refused(resp.statusCode) && _canRetryRawKey(p)) {
        resp = await (client ?? _client)
            .send(http.Request('GET', Uri.parse(url))
              ..headers.addAll(_headers(p, rawKey: true)))
            .timeout(timeout);
        text = await resp.stream.bytesToString().timeout(timeout);
      }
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

  /// Parses OpenAI-style (`data: [...]`), Gemini-native (`models: [...]`) or
  /// Bytez (`output: [...]`) listing payloads and applies the free-model
  /// filter. Pure & unit-tested.
  static List<ModelInfo> parseModels(
      ProviderConfig p, Map<String, dynamic> json) {
    var rawList = (json['data'] as List?) ??
        (json['models'] as List?) ??
        (json['output'] as List?);
    rawList ??= const [];
    final now = DateTime.now();
    final out = <ModelInfo>[];
    for (final item in rawList) {
      if (item is! Map<String, dynamic>) continue;
      // Bytez lists models as `{ modelId, params (billions), task, … }`.
      final isBytez = item['modelId'] != null;
      if (isBytez) {
        final task = item['task']?.toString();
        // Only the tasks Bytez serves through `/chat/completions` are routable.
        if (task != null && !_bytezChatTasks.contains(task)) continue;
      }
      var id = (item['modelId'] ?? item['id'] ?? item['name'] ?? '')
          .toString()
          .trim();
      if (id.isEmpty) continue;
      // Gemini native listings use `models/gemini-...`.
      if (!isBytez) {
        id = id.replaceFirst(RegExp(r'^models/', caseSensitive: false), '');
      }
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

      // Bytez is credit based, not "free models": its free plan runs open
      // models up to 7B parameters (`params` is in billions) and the catalogue
      // marks the free-tier GPU class in `meter` (e.g. `sm-free`). Anything
      // else needs purchased credits, so it is not registered as free.
      final params = (item['params'] as num?)?.toDouble();
      final meter = item['meter']?.toString().toLowerCase() ?? '';
      final isFree = isBytez
          ? ((params != null && params <= bytezFreePlanMaxParams) ||
              meter.contains('free'))
          : FreeModelFilter.isFree(
              modelId: id,
              promptPrice: promptPrice,
              completionPrice: completionPrice,
              assumeProviderFree: p.assumeAllFree,
            );

      out.add(ModelInfo(
        id: id,
        providerId: p.id,
        providerName: p.name,
        displayName: displayName,
        promptPrice: promptPrice,
        completionPrice: completionPrice,
        contextLength: contextRaw is num ? contextRaw.toInt() : null,
        isFree: isFree,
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

  /// A gateway that drops an idle keep-alive socket just as we reuse it makes
  /// Dart report "Connection closed before full header was received". The
  /// request never reached the gateway, so retrying it on a fresh socket is
  /// safe and invisible to the client — unlike failing over to another model.
  static const int staleConnectionRetries = 2;

  /// A dead keep-alive socket fails the moment it is reused. A gateway that
  /// answers slowly and *then* drops the connection is busy, not stale —
  /// retrying it two more times only burns the client's timeout, so fail over
  /// straight away instead.
  static const int staleRetryMaxLatencyMs = 3000;

  static bool isStaleConnection(Object e) {
    if (e is! http.ClientException && e is! SocketException) return false;
    final text = e.toString().toLowerCase();
    return text.contains('connection closed before full header') ||
        text.contains('connection closed while') ||
        text.contains('connection terminated while') ||
        text.contains('connection closed before sending');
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
    final uri = Uri.parse(chatUrl(p));
    // A stream-only provider (Jarvis-style gateways: "set stream to true")
    // gets `stream: true` on BOTH the completions and the responses payload
    // even when the client asked for a buffered JSON reply — the SSE answer
    // is aggregated back below, so the caller still sees plain JSON.
    final clientStream = body['stream'] == true;
    final upstreamStream = clientStream || p.forceStream;
    final effectiveBody = upstreamStream && !clientStream
        ? {...body, 'stream': true}
        : body;
    final encoded =
        jsonEncode(encodeUpstreamRequest(p.apiType, model, effectiveBody));
    final streaming = upstreamStream;
    final active = client ?? _client;

    http.StreamedResponse? resp;
    for (var attempt = 0; ; attempt++) {
      final sw = Stopwatch()..start();
      final requestHeaders = _headers(p, json: true);
      if (streaming) {
        requestHeaders.removeWhere((name, _) => name.toLowerCase() == 'accept');
        requestHeaders['accept'] = 'text/event-stream';
      }
      final req = http.Request('POST', uri)
        ..headers.addAll(requestHeaders)
        ..body = encoded;
      // A retry must never land on the socket that just died under us.
      if (attempt > 0) req.persistentConnection = false;
      try {
        resp = await active.send(req).timeout(
              timeout,
              onTimeout: () => throw TimeoutException(
                  'Upstream did not respond within ${timeout.inSeconds}s'),
            );
        break;
      } catch (e) {
        if (!isStaleConnection(e) ||
            attempt >= staleConnectionRetries ||
            sw.elapsedMilliseconds > staleRetryMaxLatencyMs) {
          rethrow;
        }
        await Future<void>.delayed(Duration(milliseconds: 100 + attempt * 200));
      }
    }

    final response = resp;
    final ok = response.statusCode >= 200 && response.statusCode < 300;
    if (!ok) return response;

    final isEventStream = (response.headers['content-type'] ?? '')
        .toLowerCase()
        .contains('event-stream');

    // An upstream that ignores `stream: true` answers 200 with plain JSON.
    // Re-frame it as SSE so neither the client nor the stream guard sees a
    // "stream" without a single event (which used to look like a broken one).
    // When the stream was only *forced* for a non-streaming client, decode
    // the JSON answer back to a completion instead of re-framing it.
    if (upstreamStream && !isEventStream) {
      final raw = await response.stream.bytesToString().timeout(timeout);
      if (!clientStream) {
        Object? decoded;
        try {
          decoded = jsonDecode(raw);
        } on FormatException {
          return _rawJsonResponse(response, raw);
        }
        if (decoded is! Map<String, dynamic>) {
          return _rawJsonResponse(response, raw);
        }
        if (isErrorObject(decoded)) return _rawJsonResponse(response, raw);
        return _jsonResponse(
            response, decodeUpstreamResponse(p.apiType, model, decoded));
      }
      return http.StreamedResponse(
        jsonBodyToSse(p.apiType, model, raw),
        response.statusCode,
        request: response.request,
        headers: _sseHeaders(response.headers),
        isRedirect: response.isRedirect,
        persistentConnection: response.persistentConnection,
        reasonPhrase: response.reasonPhrase,
      );
    }

    if (upstreamStream) {
      if (!clientStream) {
        // Forced stream for a buffered client: drain the SSE (adapted to
        // chat chunks first, so Responses/Anthropic upstreams work too) and
        // hand back one aggregated JSON completion.
        final Map<String, dynamic> aggregated;
        try {
          final sse = await adaptUpstreamStream(p.apiType, model, response.stream)
              .transform(utf8.decoder)
              .join()
              .timeout(timeout);
          aggregated = aggregateChatSse(sse);
        } on UpstreamSseException catch (e) {
          return _jsonResponse(response, {
            'error': {'message': e.message, 'type': e.type},
          });
        }
        return _jsonResponse(response, aggregated);
      }
      if (p.apiType == ProviderApi.openAiCompatible) {
        return response;
      }
      return http.StreamedResponse(
        adaptUpstreamStream(p.apiType, model, response.stream),
        response.statusCode,
        request: response.request,
        headers: _sseHeaders(response.headers),
        isRedirect: response.isRedirect,
        persistentConnection: response.persistentConnection,
        reasonPhrase: response.reasonPhrase,
      );
    }

    final raw = await response.stream.bytesToString().timeout(timeout);
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Unexpected upstream response payload');
    }
    // A 200 that carries an error object (gateways do this) is passed through
    // untouched so the failover core can classify and fail over on it.
    if (isErrorObject(decoded)) {
      return http.StreamedResponse(
        Stream.value(utf8.encode(raw)),
        response.statusCode,
        request: response.request,
        headers: Map<String, String>.from(response.headers)
          ..remove('content-length')
          ..remove('content-encoding'),
        isRedirect: response.isRedirect,
        persistentConnection: response.persistentConnection,
        reasonPhrase: response.reasonPhrase,
      );
    }
    final converted = decodeUpstreamResponse(p.apiType, model, decoded);
    final headers = Map<String, String>.from(response.headers)
      ..remove('content-length')
      ..remove('content-encoding')
      ..['content-type'] = 'application/json; charset=utf-8';
    return http.StreamedResponse(
      Stream.value(utf8.encode(jsonEncode(converted))),
      response.statusCode,
      request: response.request,
      headers: headers,
      isRedirect: response.isRedirect,
      persistentConnection: response.persistentConnection,
      reasonPhrase: response.reasonPhrase,
    );
  }

  /// Wraps an already-decoded JSON payload as a buffered response (used
  /// after aggregating a forced-stream SSE reply for a non-streaming client).
  static http.StreamedResponse _jsonResponse(
          http.StreamedResponse original, Map<String, dynamic> payload) =>
      _rawJsonResponse(original, jsonEncode(payload));

  static http.StreamedResponse _rawJsonResponse(
      http.StreamedResponse original, String raw) {
    final headers = Map<String, String>.from(original.headers)
      ..remove('content-length')
      ..remove('content-encoding')
      ..['content-type'] = 'application/json; charset=utf-8';
    return http.StreamedResponse(
      Stream.value(utf8.encode(raw)),
      original.statusCode,
      request: original.request,
      headers: headers,
      isRedirect: original.isRedirect,
      persistentConnection: original.persistentConnection,
      reasonPhrase: original.reasonPhrase,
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
