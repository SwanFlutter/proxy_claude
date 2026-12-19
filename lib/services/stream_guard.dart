import 'dart:async';
import 'dart:convert';

import 'upstream_api_adapter.dart';

/// Why an upstream SSE stream could not be used — decided **before** a single
/// byte reached the client, so the failover chain can still switch models
/// transparently.
enum StreamProblem {
  /// The upstream opened HTTP 200 and then sent an error object inside the
  /// stream (OpenRouter, custom gateways, Anthropic `error` events, …).
  errorFrame,

  /// The connection broke (socket error, reset, half-close) before any content.
  broke,

  /// No bytes at all for longer than the idle timeout before any content.
  stalled,

  /// The stream ended without a single completion event (empty / dead upstream).
  empty,
}

/// Outcome of [SseStreamGuard.probe].
class StreamProbe {
  final StreamProblem? problem;

  /// Raw error payload for [StreamProblem.errorFrame].
  final String? errorText;

  /// Status inferred from the in-stream error (code, type or wording).
  final int? errorStatus;

  const StreamProbe({this.problem, this.errorText, this.errorStatus});

  bool get ok => problem == null;
}

/// The upstream broke *after* content had already been delivered — the one
/// failure the failover chain cannot repair transparently. The guard turns it
/// into an in-stream error frame (OpenAI shape) so every protocol adapter can
/// surface a real error instead of pretending the message completed.
class UpstreamStreamBreak implements Exception {
  final String reason;

  const UpstreamStreamBreak(this.reason);

  @override
  String toString() => 'Upstream stream broke: $reason';
}

/// Reads an upstream **chat-completion SSE** stream up to its first content
/// event and only then hands it to the client.
///
/// HTTP 200 is not a success: providers accept a request and then report a
/// cut token / exhausted quota / dead key / overload as an error object
/// *inside* the stream, or simply close it. Until the first content delta
/// arrives nothing has been forwarded to the client, so [probe] can reject
/// such a stream and the failover chain retries the next model — invisible to
/// the client. After the first content event [follow] replays the buffered
/// bytes and pipes the rest; a break from then on is reported through
/// [onBreak] and as an in-stream error frame (`data: {"error": …}` + `[DONE]`),
/// so no adapter ever mistakes a cut response for a completed one.
class SseStreamGuard {
  SseStreamGuard(
    Stream<List<int>> source, {
    required this.idleTimeout,
    this.probeBudget,
    this.onBreak,
    this.onErrorFrame,
  }) : _it = StreamIterator(source);

  /// Maximum silence between two chunks (keep-alive comments count).
  final Duration idleTimeout;

  /// Optional shorter budget for [probe] alone: how long the stream may take
  /// to produce its first content event before the candidate is given up on.
  /// `null` keeps the default (`idleTimeout * 2`). Once content arrived the
  /// regular [idleTimeout] governs the live stream.
  final Duration? probeBudget;

  /// Called when the stream died after content had started.
  final void Function(String reason)? onBreak;

  /// Called for an error object that arrives after content had started.
  final void Function(String text, int status)? onErrorFrame;

  final StreamIterator<List<int>> _it;
  final _replay = <List<int>>[];
  final _pending = <int>[];

  var _committed = false;
  var _sawDone = false;
  var _sawFinish = false;
  String? _errorText;
  int? _errorStatus;

  /// A body without a single newline for this many bytes is not SSE — stop
  /// inspecting and let it flow instead of buffering it forever.
  static const int _maxUnterminated = 256 * 1024;

  /// Bytes read before the stream was committed, in arrival order.
  List<List<int>> get replay => List.unmodifiable(_replay);

  /// Waits until the first content event (or `[DONE]`) and reports why the
  /// stream cannot be used, when it cannot.
  Future<StreamProbe> probe() async {
    final sw = Stopwatch()..start();
    // Overall budget for the first content event — a keep-alive comment
    // every few seconds must not keep a dead stream alive forever.
    final budget = probeBudget ?? idleTimeout * 2;
    try {
      while (true) {
        final remaining = budget - sw.elapsed;
        if (remaining <= Duration.zero) {
          await _close();
          return const StreamProbe(problem: StreamProblem.stalled);
        }
        // Never wait longer than what is left of the budget, so a stream that
        // only sends keep-alives is given up on in time.
        final wait = idleTimeout <= Duration.zero || idleTimeout > remaining
            ? remaining
            : idleTimeout;
        final has = await _it.moveNext().timeout(wait);
        if (!has) {
          _inspectPendingTail();
          await _close();
          if (_errorText != null) return _frameProblem();
          if (_committed || _sawDone || _sawFinish) {
            return const StreamProbe();
          }
          return const StreamProbe(problem: StreamProblem.empty);
        }
        final chunk = _it.current;
        _replay.add(chunk);
        _feed(chunk);
        if (_errorText != null) {
          await _close();
          return _frameProblem();
        }
        if (_committed) return const StreamProbe();
        if (sw.elapsed > budget) {
          await _close();
          return const StreamProbe(problem: StreamProblem.stalled);
        }
      }
    } on UpstreamSseException catch (e) {
      await _close();
      return StreamProbe(
        problem: StreamProblem.errorFrame,
        errorText: e.message,
        errorStatus: statusFromErrorType(e.type),
      );
    } on TimeoutException {
      await _close();
      return const StreamProbe(problem: StreamProblem.stalled);
    } catch (_) {
      await _close();
      return const StreamProbe(problem: StreamProblem.broke);
    }
  }

  /// The client-facing stream: buffered bytes first, then the live upstream.
  /// A break after content becomes an in-stream error frame so OpenAI clients
  /// raise a real error and the Anthropic gateway emits `event: error`
  /// instead of a fake `message_stop`.
  Stream<List<int>> follow() async* {
    // `finally` also runs when the *client* cancels the response (shelf drops
    // the subscription at a yield): the upstream connection must not be left
    // open behind a request nobody is reading any more.
    try {
      for (final b in _replay) {
        yield b;
      }
      while (true) {
        final bool has;
        try {
          has = await _next();
        } on UpstreamSseException catch (e) {
          yield* _breakFrames(e.message);
          return;
        } on TimeoutException {
          yield* _breakFrames('no data for ${idleTimeout.inSeconds}s');
          return;
        } catch (e) {
          yield* _breakFrames('$e');
          return;
        }
        if (!has) {
          _inspectPendingTail();
          if (!_sawFinish && !_sawDone) {
            yield* _breakFrames(
              'the connection closed before the completion finished',
            );
          }
          return;
        }
        final chunk = _it.current;
        _feed(chunk);
        yield chunk;
      }
    } finally {
      await _close();
    }
  }

  Stream<List<int>> _breakFrames(String reason) async* {
    onBreak?.call(reason);
    yield utf8.encode(
      'data: ${jsonEncode({
        'error': {'message': 'Upstream stream broke mid-response: $reason', 'type': 'proxy_stream_break', 'code': 502},
      })}\n\n',
    );
    yield utf8.encode('data: [DONE]\n\n');
  }

  Future<bool> _next() => idleTimeout <= Duration.zero
      ? _it.moveNext()
      : _it.moveNext().timeout(idleTimeout);

  Future<void> _close() async {
    try {
      await _it.cancel();
    } catch (_) {}
  }

  StreamProbe _frameProblem() => StreamProbe(
    problem: StreamProblem.errorFrame,
    errorText: _errorText,
    errorStatus: _errorStatus,
  );

  /// Inspects complete `data:` lines; the unterminated tail stays pending.
  void _feed(List<int> bytes) {
    _pending.addAll(bytes);
    final cut = _pending.lastIndexOf(10);
    if (cut < 0) {
      if (_pending.length > _maxUnterminated) _committed = true;
      return;
    }
    final text = utf8.decode(
      _pending.sublist(0, cut + 1),
      allowMalformed: true,
    );
    _pending.removeRange(0, cut + 1);
    for (final line in text.split('\n')) {
      _inspect(line);
    }
  }

  /// A last line without a trailing newline (`data: [DONE]` on EOF).
  void _inspectPendingTail() {
    if (_pending.isEmpty) return;
    final tail = utf8.decode(_pending, allowMalformed: true);
    _pending.clear();
    _inspect(tail);
  }

  void _inspect(String rawLine) {
    final line = rawLine.trim();
    if (line.isEmpty || line.startsWith(':') || !line.startsWith('data:')) {
      return;
    }
    final payload = line.substring(5).trim();
    if (payload == '[DONE]') {
      _sawDone = true;
      return;
    }
    Object? decoded;
    try {
      decoded = jsonDecode(payload);
    } catch (_) {
      return;
    }
    if (decoded is! Map) return;
    final json = decoded;
    if (isErrorObject(json)) {
      _errorText ??= payload;
      _errorStatus ??= inferErrorStatus(json);
      if (_committed) onErrorFrame?.call(payload, _errorStatus ?? 500);
      return;
    }
    final choices = json['choices'];
    if (choices is List && choices.isNotEmpty && choices.first is Map) {
      final choice = choices.first as Map;
      final delta = choice['delta'];
      if (delta is Map) {
        final content = delta['content'];
        final toolCalls = delta['tool_calls'];
        // Reasoning / thinking deltas are real streamed output too (reasoning
        // models can think for a long time before the first `content` token);
        // treating them as content keeps the guard from declaring a working
        // reasoning stream "stalled" and switching models mid-thought.
        final reasoning = delta['reasoning'] ??
            delta['reasoning_content'] ??
            delta['thinking'];
        if ((content is String && content.isNotEmpty) ||
            (toolCalls is List && toolCalls.isNotEmpty) ||
            (reasoning is String && reasoning.isNotEmpty)) {
          _committed = true;
        }
      }
      if (choice['finish_reason'] != null) _sawFinish = true;
    }
  }

  /// Maps an in-stream error object to the HTTP status it would have carried
  /// had the upstream answered properly — the failure classifier works with
  /// status + body.
  static int inferErrorStatus(Map json) {
    final err = json['error'];
    if (err is num) return err.toInt();
    if (err is Map) {
      final code = err['code'] ?? err['status'];
      if (code is num) return code.toInt();
      if (code is String && int.tryParse(code) != null) {
        return int.parse(code);
      }
      final type = '${err['type'] ?? ''} ${err['code'] ?? ''}'.toLowerCase();
      final fromType = statusFromErrorType(type);
      if (fromType != 500) return fromType;
    }
    // one-api style envelope: {"code":"INVALID_API_KEY","message":"…"}.
    final code = json['code'];
    if (code is String && json['error'] == null) {
      final fromCode = statusFromErrorType(code);
      if (fromCode != 500) return fromCode;
    }
    final text = jsonEncode(json).toLowerCase();
    if (text.contains('rate limit') ||
        text.contains('too many requests') ||
        text.contains('overloaded')) {
      return 429;
    }
    if (text.contains('quota') ||
        text.contains('credit') ||
        text.contains('billing') ||
        text.contains('balance')) {
      return 402;
    }
    if (text.contains('api key') ||
        text.contains('api_key') ||
        text.contains('unauthorized') ||
        text.contains('authentication')) {
      return 401;
    }
    return 500;
  }

  /// Anthropic / OpenAI error *type* strings → status.
  static int statusFromErrorType(String type) {
    final t = type.toLowerCase();
    if (t.contains('overloaded')) return 529;
    if (t.contains('rate_limit') ||
        t.contains('rate limit') ||
        t.contains('too_many')) {
      return 429;
    }
    if (t.contains('authentication') ||
        t.contains('permission') ||
        t.contains('api_key') ||
        t.contains('api key')) {
      return 401;
    }
    if (t.contains('not_found')) return 404;
    if (t.contains('billing') || t.contains('quota') || t.contains('credit')) {
      return 402;
    }
    final n = int.tryParse(t.trim());
    return n ?? 500;
  }
}
