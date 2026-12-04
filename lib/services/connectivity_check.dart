import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;

/// One probed endpoint.
class ConnectivityResult {
  final String label;
  final String url;

  /// The host answered — any HTTP status counts (401 = "needs a key", which
  /// still proves the route works). False only when nothing came back.
  final bool ok;
  final int? status;
  final int ms;
  final String? error;

  const ConnectivityResult({
    required this.label,
    required this.url,
    required this.ok,
    required this.ms,
    this.status,
    this.error,
  });

  String get summary => ok
      ? 'HTTP $status · $ms ms'
      : 'unreachable · $ms ms${error == null ? '' : ' · $error'}';
}

/// Answers "which providers can I actually reach on this route?" — the
/// same `/models` endpoints the app itself calls, through the client the
/// selected upstream route builds. What is filtered on the direct route shows
/// up here, and so does whether a proxy fixes it.
class ConnectivityCheck {
  const ConnectivityCheck._();

  static const List<(String label, String url)> targets = [
    ('OpenRouter', 'https://openrouter.ai/api/v1/models'),
    ('Groq', 'https://api.groq.com/openai/v1/models'),
    ('Google Gemini', 'https://generativelanguage.googleapis.com/v1beta/openai/models'),
    ('NVIDIA', 'https://integrate.api.nvidia.com/v1/models'),
    ('OpenAI', 'https://api.openai.com/v1/models'),
    ('Anthropic', 'https://api.anthropic.com/v1/models'),
    ('DeepSeek', 'https://api.deepseek.com/v1/models'),
    ('Mistral', 'https://api.mistral.ai/v1/models'),
    ('Together AI', 'https://api.together.xyz/v1/models'),
    ('Cerebras', 'https://api.cerebras.ai/v1/models'),
    ('xAI', 'https://api.x.ai/v1/models'),
    ('Hugging Face', 'https://router.huggingface.co/v1/models'),
    ('Cloudflare (tunnel)', 'https://api.cloudflare.com/client/v4/'),
    ('GitHub (cloudflared download)', 'https://github.com/'),
  ];

  static Future<List<ConnectivityResult>> run(http.Client client,
      {Duration timeout = const Duration(seconds: 12),
      List<(String label, String url)>? extra}) async {
    final allTargets = [...targets, ...?extra];
    return Future.wait(allTargets.map((t) async {
      final sw = Stopwatch()..start();
      try {
        final resp = await client
            .send(http.Request('GET', Uri.parse(t.$2)))
            .timeout(timeout);
        // The body is irrelevant; drop the connection instead of reading it.
        unawaited(resp.stream.listen(null).cancel());
        return ConnectivityResult(
          label: t.$1,
          url: t.$2,
          ok: true,
          status: resp.statusCode,
          ms: sw.elapsedMilliseconds,
        );
      } catch (e) {
        return ConnectivityResult(
          label: t.$1,
          url: t.$2,
          ok: false,
          ms: sw.elapsedMilliseconds,
          error: e is SocketException ? 'connection failed' : '$e',
        );
      }
    }));
  }
}
