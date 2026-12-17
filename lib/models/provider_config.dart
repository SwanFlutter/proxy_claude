import 'dart:math';

enum ProviderPreset {
  openRouter,
  groq,
  googleGemini,
  custom,
  openAI,
  anthropic,
  deepSeek,
  mistral,
  together,
  cerebras,
  xai,
  huggingface,
  nvidia,
  bytez,
}

enum ProviderApi {
  openAiCompatible,
  openAiResponses,
  anthropicMessages,
}

extension ProviderApiX on ProviderApi {
  String get label => switch (this) {
    ProviderApi.openAiCompatible => 'OpenAI Compatible',
    ProviderApi.openAiResponses => 'OpenAI Responses',
    ProviderApi.anthropicMessages => 'Anthropic Messages',
  };

  String get defaultChatPath => switch (this) {
    ProviderApi.openAiCompatible => '/chat/completions',
    ProviderApi.openAiResponses => '/responses',
    ProviderApi.anthropicMessages => '/messages',
  };
}

extension ProviderPresetX on ProviderPreset {
  String get label => switch (this) {
        ProviderPreset.openRouter => 'OpenRouter',
        ProviderPreset.groq => 'Groq',
        ProviderPreset.googleGemini => 'Google Gemini',
        ProviderPreset.custom => 'Custom Provider',
        ProviderPreset.openAI => 'OpenAI',
        ProviderPreset.anthropic => 'Anthropic',
        ProviderPreset.deepSeek => 'DeepSeek',
        ProviderPreset.mistral => 'Mistral',
        ProviderPreset.together => 'Together AI',
        ProviderPreset.cerebras => 'Cerebras',
        ProviderPreset.xai => 'xAI',
        ProviderPreset.huggingface => 'Hugging Face',
        ProviderPreset.nvidia => 'NVIDIA',
        ProviderPreset.bytez => 'Bytez',
      };
}

/// A manually-declared model for providers that lack a `/models` endpoint
/// (or whose listing should be curated). Stored per provider config.
class ManualModel {
  final String id;
  final String name;

  const ManualModel({required this.id, this.name = ''});

  ManualModel copyWith({String? id, String? name}) =>
      ManualModel(id: id ?? this.id, name: name ?? this.name);

  Map<String, dynamic> toJson() => {'id': id, 'name': name};

  factory ManualModel.fromJson(Map<String, dynamic> json) => ManualModel(
        id: (json['id'] ?? '') as String,
        name: (json['name'] ?? '') as String,
      );
}

/// Configuration of one upstream LLM provider.
///
/// `apiKey` lives only in memory + secure storage — it is never serialized
/// into [toJson] (which is what gets persisted to SharedPreferences).
class ProviderConfig {
  final String id;
  final String name;
  final ProviderPreset preset;
  final ProviderApi apiType;
  final String baseUrl;
  final String modelsPath;
  final String chatPath;
  final Map<String, String> extraHeaders;
  final bool enabled;
  final bool assumeAllFree;
  final List<ManualModel> manualModels;

  /// **Curated list**: never call the provider's `/models` endpoint — only the
  /// manually-declared [manualModels] are registered and routed.
  ///
  /// Default for records written before this flag existed: `true` as soon as a
  /// provider has a manual list, because listing models by hand means "these
  /// and only these".
  final bool manualModelsOnly;

  /// **Free models only** (custom providers): register just the models the
  /// provider currently prices at zero, exactly like the built-in presets do.
  /// New free models still arrive with every sync; paid ones are skipped.
  final bool freeOnly;

  /// **Stream-only upstream**: this gateway rejects non-streaming requests
  /// (e.g. Jarvis-style providers answering `"stream"` must be `true` on both
  /// `/responses` and `/chat/completions`). When on, every upstream request
  /// is sent with `stream: true` even if the client asked for a plain JSON
  /// response; the SSE reply is aggregated back into a chat completion so
  /// non-streaming clients never notice. Streaming clients are unaffected.
  final bool forceStream;
  final String apiKey;

  const ProviderConfig({
    required this.id,
    required this.name,
    required this.preset,
    this.apiType = ProviderApi.openAiCompatible,
    required this.baseUrl,
    required this.modelsPath,
    required this.chatPath,
    this.extraHeaders = const {},
    required this.enabled,
    required this.assumeAllFree,
    this.manualModels = const [],
    this.manualModelsOnly = false,
    this.freeOnly = false,
    this.forceStream = false,
    this.apiKey = '',
  });

  bool get isCustom => preset == ProviderPreset.custom;

  /// Whether sync keeps only the free part of the catalogue: always for the
  /// built-in presets, for a custom provider only when the user ticked *Free*.
  bool get registersFreeOnly => !isCustom || freeOnly;

  /// True when nothing can authenticate requests: no API key and no custom
  /// header that looks like a credential (some gateways auth via headers).
  bool get needsApiKey {
    if (apiKey.trim().isNotEmpty) return false;
    for (final k in extraHeaders.keys) {
      final h = k.toLowerCase();
      if (h.contains('auth') || h.contains('key') || h.contains('token')) {
        return false;
      }
    }
    return true;
  }

  ProviderConfig copyWith({
    String? name,
    ProviderApi? apiType,
    String? baseUrl,
    String? modelsPath,
    String? chatPath,
    Map<String, String>? extraHeaders,
    bool? enabled,
    bool? assumeAllFree,
    List<ManualModel>? manualModels,
    bool? manualModelsOnly,
    bool? freeOnly,
    bool? forceStream,
    String? apiKey,
  }) =>
      ProviderConfig(
        id: id,
        name: name ?? this.name,
        preset: preset,
        apiType: apiType ?? this.apiType,
        baseUrl: baseUrl ?? this.baseUrl,
        modelsPath: modelsPath ?? this.modelsPath,
        chatPath: chatPath ?? this.chatPath,
        extraHeaders: extraHeaders ?? this.extraHeaders,
        enabled: enabled ?? this.enabled,
        assumeAllFree: assumeAllFree ?? this.assumeAllFree,
        manualModels: manualModels ?? this.manualModels,
        manualModelsOnly: manualModelsOnly ?? this.manualModelsOnly,
        freeOnly: freeOnly ?? this.freeOnly,
        forceStream: forceStream ?? this.forceStream,
        apiKey: apiKey ?? this.apiKey,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'preset': preset.index,
        'apiType': apiType.name,
        'baseUrl': baseUrl,
        'modelsPath': modelsPath,
        'chatPath': chatPath,
        'extraHeaders': extraHeaders,
        'enabled': enabled,
        'assumeAllFree': assumeAllFree,
        'manualModels': manualModels.map((m) => m.toJson()).toList(),
        'manualModelsOnly': manualModelsOnly,
        'freeOnly': freeOnly,
        'forceStream': forceStream,
      };

  factory ProviderConfig.fromJson(Map<String, dynamic> json) {
    final manual = ((json['manualModels'] as List?) ?? const [])
        .whereType<Map>()
        .map((m) => ManualModel.fromJson(m.cast<String, dynamic>()))
        .toList();
    return ProviderConfig(
      id: json['id'] as String,
      name: (json['name'] ?? 'Provider') as String,
      preset: ProviderPreset
          .values[((json['preset'] as num?)?.toInt() ?? 3)
              .clamp(0, ProviderPreset.values.length - 1)],
      apiType: ProviderApi.values.firstWhere(
        (api) => api.name == json['apiType'],
        orElse: () => ProviderApi.openAiCompatible,
      ),
      baseUrl: (json['baseUrl'] ?? '') as String,
      modelsPath: (json['modelsPath'] ?? '/models') as String,
      chatPath: (json['chatPath'] ?? '/chat/completions') as String,
      extraHeaders:
          (json['extraHeaders'] as Map?)?.cast<String, String>() ?? const {},
      enabled: (json['enabled'] ?? false) as bool,
      assumeAllFree: (json['assumeAllFree'] ?? false) as bool,
      manualModels: manual,
      // Records saved before this flag existed keep a curated list curated.
      manualModelsOnly:
          (json['manualModelsOnly'] as bool?) ?? manual.isNotEmpty,
      freeOnly: (json['freeOnly'] ?? false) as bool,
      forceStream: (json['forceStream'] ?? false) as bool,
    );
  }

  static ProviderConfig defaultFor(ProviderPreset preset, {String? id}) {
    // Stable ids for named presets so re-connecting a preset reuses its
    // stored instance; `custom` generates a fresh id (multiple instances).
    final stableId = switch (preset) {
      ProviderPreset.openRouter => 'openrouter',
      ProviderPreset.groq => 'groq',
      ProviderPreset.googleGemini => 'gemini',
      ProviderPreset.openAI => 'openai',
      ProviderPreset.anthropic => 'anthropic',
      ProviderPreset.deepSeek => 'deepseek',
      ProviderPreset.mistral => 'mistral',
      ProviderPreset.together => 'together',
      ProviderPreset.cerebras => 'cerebras',
      ProviderPreset.xai => 'xai',
      ProviderPreset.huggingface => 'huggingface',
      ProviderPreset.nvidia => 'nvidia',
      ProviderPreset.bytez => 'bytez',
      ProviderPreset.custom => null,
    };
    final endpoints = switch (preset) {
      ProviderPreset.openRouter => (
          baseUrl: 'https://openrouter.ai/api/v1',
          assumeAllFree: false,
          extraHeaders: {'X-Title': 'LLM Proxy Hub'},
        ),
      ProviderPreset.groq => (
          baseUrl: 'https://api.groq.com/openai/v1',
          assumeAllFree: true,
          extraHeaders: const <String, String>{},
        ),
      ProviderPreset.googleGemini => (
          // Gemini's OpenAI-compatible endpoint (Bearer auth, /models, /chat/completions).
          baseUrl: 'https://generativelanguage.googleapis.com/v1beta/openai',
          assumeAllFree: true,
          extraHeaders: const <String, String>{},
        ),
      ProviderPreset.openAI => (
          baseUrl: 'https://api.openai.com/v1',
          assumeAllFree: false,
          extraHeaders: const <String, String>{},
        ),
      ProviderPreset.anthropic => (
          baseUrl: 'https://api.anthropic.com/v1/openai',
          assumeAllFree: false,
          extraHeaders: const <String, String>{},
        ),
      ProviderPreset.deepSeek => (
          baseUrl: 'https://api.deepseek.com/v1',
          assumeAllFree: false,
          extraHeaders: const <String, String>{},
        ),
      ProviderPreset.mistral => (
          baseUrl: 'https://api.mistral.ai/v1',
          assumeAllFree: false,
          extraHeaders: const <String, String>{},
        ),
      ProviderPreset.together => (
          baseUrl: 'https://api.together.xyz/v1',
          assumeAllFree: false,
          extraHeaders: const <String, String>{},
        ),
      ProviderPreset.cerebras => (
          baseUrl: 'https://api.cerebras.ai/v1',
          assumeAllFree: false,
          extraHeaders: const <String, String>{},
        ),
      ProviderPreset.xai => (
          baseUrl: 'https://api.x.ai/v1',
          assumeAllFree: false,
          extraHeaders: const <String, String>{},
        ),
      ProviderPreset.huggingface => (
          baseUrl: 'https://router.huggingface.co/v1',
          assumeAllFree: false,
          extraHeaders: const <String, String>{},
        ),
      ProviderPreset.nvidia => (
          baseUrl: 'https://integrate.api.nvidia.com/v1',
          assumeAllFree: true,
          extraHeaders: const <String, String>{},
        ),
      ProviderPreset.bytez => (
          // OpenAI-compatible chat endpoint (Bearer auth, like the OpenAI SDK
          // examples). The catalogue is fetched from a separate absolute URL —
          // see [modelsPath] below.
          baseUrl: 'https://api.bytez.com/models/v2/openai/v1',
          // Credit based, not "free models": the free plan only runs open
          // models up to 7B, so `parseModels` decides free-ness per model.
          assumeAllFree: false,
          extraHeaders: const <String, String>{},
        ),
      ProviderPreset.custom => (
          baseUrl: '',
          assumeAllFree: false,
          extraHeaders: const <String, String>{},
        ),
    };

    // Bytez has no OpenAI-style `/models`: its catalogue lives on its own
    // endpoint and is filtered to the chat task (the only one the proxy can
    // route). `joinUrl` keeps an absolute URL as-is.
    final modelsPath = preset == ProviderPreset.bytez
        ? 'https://api.bytez.com/models/v2/list/models?task=chat'
        : '/models';

    return ProviderConfig(
      id: id ?? stableId ?? _newCustomId(),
      name: preset.label,
      preset: preset,
      baseUrl: endpoints.baseUrl,
      modelsPath: modelsPath,
      chatPath: '/chat/completions',
      extraHeaders: endpoints.extraHeaders,
      enabled: false,
      assumeAllFree: endpoints.assumeAllFree,
    );
  }

  static String _newCustomId() =>
      'custom-${DateTime.now().millisecondsSinceEpoch.toRadixString(36)}-${Random().nextInt(9999)}';
}
