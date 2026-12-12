import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/model_router.dart';
import '../core/utils.dart';
import '../models/model_info.dart';
import '../models/provider_config.dart';
import '../services/upstream_client.dart';
import 'controllers.dart';

/// One bubble in the chat panel.
class ChatMessage {
  final String role; // 'user' | 'assistant' | 'system'
  final String content;
  final DateTime at;
  final int? latencyMs;
  final String? modelId;

  const ChatMessage({
    required this.role,
    required this.content,
    required this.at,
    this.latencyMs,
    this.modelId,
  });
}

/// Outcome of one "Test model" / "Test provider" run, kept in full so it can
/// be read on screen and copied verbatim into a bug report.
class TestReport {
  final bool ok;
  final String kind; // 'model' | 'provider'
  final String providerName;
  final String? modelId;
  final String? endpoint;
  final int? statusCode;
  final int latencyMs;
  final String? detail;
  final String? response;
  final DateTime at;

  const TestReport({
    required this.ok,
    required this.kind,
    required this.providerName,
    required this.at,
    required this.latencyMs,
    this.modelId,
    this.endpoint,
    this.statusCode,
    this.detail,
    this.response,
  });

  /// Plain-text version for the copy button: every field, one per line.
  String get asText {
    final buf = StringBuffer()
      ..writeln('${ok ? '✓ PASS' : '✗ FAIL'} · $kind test · $providerName')
      ..writeln('time: ${at.toIso8601String()}')
      ..writeln('latency: ${latencyMs}ms');
    if (modelId != null) buf.writeln('model: $modelId');
    if (endpoint != null) buf.writeln('endpoint: $endpoint');
    if (statusCode != null) buf.writeln('http: $statusCode');
    if (detail != null && detail!.isNotEmpty) buf.writeln('error: $detail');
    if (response != null && response!.isNotEmpty) {
      buf
        ..writeln('response:')
        ..writeln(response);
    }
    return buf.toString().trimRight();
  }
}

/// Sentinel so nullable fields can be explicitly set to `null` in [copyWith].
const _noValue = '\u0000';

class ChatState {
  final List<ChatMessage> messages;
  final String? providerId;
  final String? modelId;
  final bool busy;
  final String? error;
  final TestReport? lastTest;

  const ChatState({
    this.messages = const [],
    this.providerId,
    this.modelId,
    this.busy = false,
    this.error,
    this.lastTest,
  });

  ChatState copyWith({
    List<ChatMessage>? messages,
    Object? providerId = _noValue,
    Object? modelId = _noValue,
    bool? busy,
    Object? error = _noValue,
    Object? lastTest = _noValue,
  }) {
    return ChatState(
      messages: messages ?? this.messages,
      providerId:
          providerId == _noValue ? this.providerId : providerId as String?,
      modelId: modelId == _noValue ? this.modelId : modelId as String?,
      busy: busy ?? this.busy,
      error: error == _noValue ? this.error : error as String?,
      lastTest:
          lastTest == _noValue ? this.lastTest : lastTest as TestReport?,
    );
  }
}

/// Holds the chat conversation and drives both real chat and quick
/// connectivity tests against the selected provider / model.
class ChatController extends Notifier<ChatState> {
  @override
  ChatState build() => const ChatState();

  void selectProvider(String? id) {
    state = state.copyWith(providerId: id, modelId: null, error: null);
  }

  void selectModel(String? id) {
    state = state.copyWith(modelId: id, error: null);
  }

  void clear() {
    state = state.copyWith(messages: const [], error: null);
  }

  ProviderConfig? _provider() {
    final id = state.providerId;
    if (id == null) return null;
    return ref.read(providersProvider).where((p) => p.id == id).firstOrNull;
  }

  /// Resolves the effective model id — the explicitly selected one, or the
  /// first cached model for the current provider as a fallback.
  String? _resolveModel() {
    if (state.modelId != null) return state.modelId;
    final p = _provider();
    if (p == null) return null;
    final models = ref.read(modelsStreamProvider).value ?? const <ModelInfo>[];
    return models.where((m) => m.providerId == p.id).firstOrNull?.id;
  }

  /// The models that actually answer the current selection, in order.
  ///
  /// A Claude name follows the Claude tab: the mapped chain when one exists,
  /// nothing when approval is off, otherwise just the selected model. The
  /// chain is what makes "several models behind one name" fail over here in
  /// Chat exactly like it does through the proxy.
  List<({ProviderConfig provider, String model})> _candidates() {
    final p = _provider();
    final model = _resolveModel();
    if (p == null || model == null) return const [];
    final prefs = ref.read(settingsNotifierProvider).claudeModels;
    final target = ClaudeModels.keyOf(model);
    if (target == null) return [(provider: p, model: model)];
    final mapped = prefs.behindOf(target);
    if (mapped.isEmpty) {
      return prefs.isApproved(target)
          ? [(provider: p, model: model)]
          : const [];
    }
    final all = ref.read(modelsStreamProvider).value ?? const <ModelInfo>[];
    final byKey = {for (final m in all) m.key: m};
    final providers = {for (final x in ref.read(providersProvider)) x.id: x};
    return [
      for (final k in mapped)
        if (byKey[k] != null && providers[byKey[k]!.providerId] != null)
          (provider: providers[byKey[k]!.providerId]!, model: byKey[k]!.id),
    ];
  }

  // ── Chat ───────────────────────────────────────────────────────────────────

  /// Sends [text] as a new user turn and appends the assistant reply.
  Future<void> send(String text) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return;
    final candidates = _candidates();
    if (candidates.isEmpty) {
      final target = _resolveModel() == null
          ? null
          : ClaudeModels.keyOf(_resolveModel()!);
      state = state.copyWith(
        error: target != null
            ? '${ClaudeModels.displayName(target)} is not approved on the '
                'Claude tab (or its mapped models left the pool).'
            : 'Pick a provider and a model first.',
      );
      return;
    }
    if (state.busy) return;

    // Build the conversation history (only user / assistant turns).
    final history = <Map<String, dynamic>>[
      for (final m in state.messages)
        if (m.role == 'user' || m.role == 'assistant')
          {'role': m.role, 'content': m.content},
      {'role': 'user', 'content': trimmed},
    ];

    state = state.copyWith(
      messages: [
        ...state.messages,
        ChatMessage(role: 'user', content: trimmed, at: DateTime.now()),
      ],
      busy: true,
      error: null,
    );

    final sw = Stopwatch()..start();
    final failures = <String>[];
    try {
      final upstream = ref.read(upstreamClientProvider);
      for (final cand in candidates) {
        final p = cand.provider;
        final model = cand.model;
        try {
          final resp = await upstream.sendChat(p, model, {
            'messages': history,
            'stream': false,
          });
          final body = await resp.stream
              .bytesToString()
              .timeout(const Duration(seconds: 90));

          if (resp.statusCode < 200 || resp.statusCode >= 300) {
            final detail = _extractError(body);
            failures.add('${p.name} / $model: HTTP ${resp.statusCode}'
                '${detail.isNotEmpty ? ' $detail' : ''}');
            continue; // next model in the chain
          }

          final decoded = jsonDecode(body);
          if (decoded is! Map<String, dynamic>) {
            failures.add('${p.name} / $model: unexpected response payload');
            continue;
          }
          final content = _extractContent(decoded);
          sw.stop();

          state = state.copyWith(
            messages: [
              ...state.messages,
              ChatMessage(
                role: 'assistant',
                content: content.isEmpty ? '(empty response)' : content,
                at: DateTime.now(),
                latencyMs: sw.elapsedMilliseconds,
                modelId: candidates.length > 1 ? '$model (via ${p.name})' : model,
              ),
            ],
            busy: false,
          );
          return;
        } catch (e) {
          failures.add('${p.name} / $model: $e');
        }
      }
      sw.stop();
      throw failures.join('\n');
    } catch (e) {
      sw.stop();
      state = state.copyWith(
        messages: [
          ...state.messages,
          ChatMessage(
            role: 'system',
            content: 'Request failed: $e',
            at: DateTime.now(),
          ),
        ],
        busy: false,
        error: '$e',
      );
    }
  }

  // ── Tests ──────────────────────────────────────────────────────────────────

  /// Probes the selected model with a tiny one-token request.
  Future<void> testModel() async {
    final p = _provider();
    final model = _resolveModel();
    if (p == null || model == null) {
      state = state.copyWith(error: 'Pick a provider and a model first.');
      return;
    }
    if (state.busy) return;

    state = state.copyWith(busy: true, error: null);
    final sw = Stopwatch()..start();
    TestReport report;
    try {
      final upstream = ref.read(upstreamClientProvider);
      final resp = await upstream.sendChat(p, model, {
        'messages': [
          {'role': 'user', 'content': 'ping'},
        ],
        'max_tokens': 4,
        'stream': false,
      });
      final body = await resp.stream
          .bytesToString()
          .timeout(const Duration(seconds: 30));
      sw.stop();

      final ok = resp.statusCode >= 200 && resp.statusCode < 300;
      final detail = ok ? null : _extractError(body);
      report = TestReport(
        ok: ok,
        kind: 'model',
        providerName: p.name,
        modelId: model,
        endpoint: UpstreamClient.chatUrl(p),
        statusCode: resp.statusCode,
        latencyMs: sw.elapsedMilliseconds,
        detail: detail,
        // Success keeps a small slice of the answer; failures keep the raw
        // error body so nothing needed for debugging is lost.
        response: ok
            ? UpstreamClient.snippet(_extractContentOf(body) ?? body)
            : UpstreamClient.snippet(body),
        at: DateTime.now(),
      );
    } catch (e) {
      sw.stop();
      report = TestReport(
        ok: false,
        kind: 'model',
        providerName: p.name,
        modelId: model,
        endpoint: UpstreamClient.chatUrl(p),
        latencyMs: sw.elapsedMilliseconds,
        detail: '$e',
        at: DateTime.now(),
      );
    }
    _finishTest(report);
  }

  /// Tests provider connectivity by listing models from its endpoint.
  Future<void> testProvider() async {
    final p = _provider();
    if (p == null) {
      state = state.copyWith(error: 'Pick a provider first.');
      return;
    }
    if (state.busy) return;

    state = state.copyWith(busy: true, error: null);
    final sw = Stopwatch()..start();
    TestReport report;
    try {
      final upstream = ref.read(upstreamClientProvider);
      final outcome = await upstream.listModels(p);
      sw.stop();

      report = TestReport(
        ok: outcome.ok,
        kind: 'provider',
        providerName: p.name,
        endpoint: joinUrl(p.baseUrl, p.modelsPath),
        statusCode: outcome.statusCode,
        latencyMs: sw.elapsedMilliseconds,
        detail: outcome.error,
        response: outcome.ok
            ? '${outcome.models.length} model(s) listed'
                '${outcome.models.isEmpty ? '' : ': ${outcome.models.take(5).map((m) => m.id).join(', ')}'
                    '${outcome.models.length > 5 ? ', …' : ''}'}'
            : null,
        at: DateTime.now(),
      );
    } catch (e) {
      sw.stop();
      report = TestReport(
        ok: false,
        kind: 'provider',
        providerName: p.name,
        endpoint: joinUrl(p.baseUrl, p.modelsPath),
        latencyMs: sw.elapsedMilliseconds,
        detail: '$e',
        at: DateTime.now(),
      );
    }
    _finishTest(report);
  }

  // ── Helpers ─────────────────────────────────────────────────────────────────

  /// Stores the full [report] and mirrors a one-line summary into the
  /// conversation so the chat stays a readable timeline.
  void _finishTest(TestReport report) {
    final mark = report.ok ? '✓' : '✗';
    final where = report.modelId != null
        ? '${report.providerName} / ${report.modelId}'
        : report.providerName;
    final http = report.statusCode != null ? ' · HTTP ${report.statusCode}' : '';
    final why =
        report.detail != null && report.detail!.isNotEmpty ? ' · ${report.detail}' : '';
    state = state.copyWith(
      lastTest: report,
      busy: false,
      messages: [
        ...state.messages,
        ChatMessage(
          role: 'system',
          content:
              '$mark ${report.kind == 'model' ? 'Model' : 'Provider'} test '
              '${report.ok ? 'passed' : 'failed'} — $where$http · '
              '${report.latencyMs}ms$why',
          at: DateTime.now(),
        ),
      ],
    );
  }

  /// Assistant text of a chat completion body, when it parses.
  String? _extractContentOf(String body) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic>) return _extractContent(decoded);
    } catch (_) {}
    return null;
  }

  String _extractContent(Map<String, dynamic> json) {
    final choices = json['choices'] as List?;
    if (choices == null || choices.isEmpty) return '';
    final first = choices.first;
    if (first is! Map) return '';
    final message = first['message'];
    if (message is! Map) return '';
    return message['content']?.toString() ?? '';
  }

  String _extractError(String body) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic>) {
        final err = decoded['error'];
        if (err is Map) return err['message']?.toString() ?? '';
        return err?.toString() ?? '';
      }
    } catch (_) {
      // body is not JSON — fall through to snippet
    }
    return UpstreamClient.snippet(body);
  }
}

final chatControllerProvider =
    NotifierProvider<ChatController, ChatState>(ChatController.new);
