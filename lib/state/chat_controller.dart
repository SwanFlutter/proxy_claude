import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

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

/// Sentinel so nullable fields can be explicitly set to `null` in [copyWith].
const _noValue = '\u0000';

class ChatState {
  final List<ChatMessage> messages;
  final String? providerId;
  final String? modelId;
  final bool busy;
  final String? error;

  const ChatState({
    this.messages = const [],
    this.providerId,
    this.modelId,
    this.busy = false,
    this.error,
  });

  ChatState copyWith({
    List<ChatMessage>? messages,
    Object? providerId = _noValue,
    Object? modelId = _noValue,
    bool? busy,
    Object? error = _noValue,
  }) {
    return ChatState(
      messages: messages ?? this.messages,
      providerId:
          providerId == _noValue ? this.providerId : providerId as String?,
      modelId: modelId == _noValue ? this.modelId : modelId as String?,
      busy: busy ?? this.busy,
      error: error == _noValue ? this.error : error as String?,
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

  // ── Chat ───────────────────────────────────────────────────────────────────

  /// Sends [text] as a new user turn and appends the assistant reply.
  Future<void> send(String text) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return;
    final p = _provider();
    final model = _resolveModel();
    if (p == null || model == null) {
      state = state.copyWith(error: 'Pick a provider and a model first.');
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
    try {
      final upstream = ref.read(upstreamClientProvider);
      final resp = await upstream.sendChat(p, model, {
        'messages': history,
        'stream': false,
      });
      final body = await resp.stream
          .bytesToString()
          .timeout(const Duration(seconds: 90));
      sw.stop();

      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        final detail = _extractError(body);
        throw 'HTTP ${resp.statusCode}'
            '${detail.isNotEmpty ? ': $detail' : ''}';
      }

      final decoded = jsonDecode(body);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Unexpected response payload');
      }
      final content = _extractContent(decoded);

      state = state.copyWith(
        messages: [
          ...state.messages,
          ChatMessage(
            role: 'assistant',
            content: content.isEmpty ? '(empty response)' : content,
            at: DateTime.now(),
            latencyMs: sw.elapsedMilliseconds,
            modelId: model,
          ),
        ],
        busy: false,
      );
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

      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        final detail = _extractError(body);
        _addSystem(
          '✗ Model test failed — ${p.name} / $model — '
          'HTTP ${resp.statusCode}'
          '${detail.isNotEmpty ? ': $detail' : ''}',
        );
      } else {
        _addSystem(
          '✓ Model responded — ${p.name} / $model — '
          'HTTP ${resp.statusCode} · ${sw.elapsedMilliseconds}ms',
        );
      }
    } catch (e) {
      sw.stop();
      _addSystem('✗ Model test failed — ${p.name} / $model — $e');
    } finally {
      state = state.copyWith(busy: false);
    }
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
    try {
      final upstream = ref.read(upstreamClientProvider);
      final outcome = await upstream.listModels(p);
      sw.stop();

      if (outcome.ok) {
        _addSystem(
          '✓ Provider reachable — ${p.name} — '
          '${outcome.models.length} models · ${sw.elapsedMilliseconds}ms',
        );
      } else {
        _addSystem(
          '✗ Provider test failed — ${p.name} — '
          '${outcome.statusCode != null ? 'HTTP ${outcome.statusCode}: ' : ''}'
          '${outcome.error}',
        );
      }
    } catch (e) {
      sw.stop();
      _addSystem('✗ Provider test failed — ${p.name} — $e');
    } finally {
      state = state.copyWith(busy: false);
    }
  }

  // ── Helpers ─────────────────────────────────────────────────────────────────

  void _addSystem(String text) {
    state = state.copyWith(
      messages: [
        ...state.messages,
        ChatMessage(role: 'system', content: text, at: DateTime.now()),
      ],
    );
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
