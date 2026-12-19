/// Why an upstream refused a chat request — decides whether the **model** is
/// still usable for free or should leave the routing pool.
///
/// Everything here is pure string/status logic and unit-tested
/// (`test/health_retire_test.dart`).
enum FailureKind {
  /// Rate limit, timeout, 5xx, network hiccup, context overflow for *this*
  /// request. The model is fine — try the next candidate now and this model
  /// again later (a short cooldown after repeated trouble).
  transient,

  /// The model itself is no longer free / no longer exists: HTTP 402, "no
  /// longer free", "model deprecated", "No endpoints found for …". Retire it.
  notFree,

  /// Account-level money problem (credits / balance / quota / billing). Not
  /// the model's fault — never retire, report once per provider.
  accountLimit,

  /// Bad API key / permissions. Provider-level — never retire.
  auth,

  /// The request is malformed for this upstream (other 400s, unknown 4xx).
  /// Passed through to the client; no health signal.
  badRequest;

  /// Whether the proxy should try the next failover candidate.
  bool get retryable => this != FailureKind.badRequest;

  /// Whether the model should be removed from the pool because of this.
  bool get retiresModel => this == FailureKind.notFree;
}

class FailureClassifier {
  const FailureClassifier._();

  /// "This model is gone" wording. OpenRouter answers 404 with
  /// `No endpoints found for vendor/model:free` once a free variant is
  /// discontinued — the single most common way a free model dies.
  static final RegExp _goneWording = RegExp(
    r'no endpoints? found|model.*(not found|does not exist|deprecat|removed|'
    r'retired|discontinued|no longer|unavailable)|not found.*model|'
    r'(deprecat|discontinued|removed|retired).*model|unknown model|'
    r'invalid model',
    caseSensitive: false,
  );

  /// Wording that points at the **request path**, not the model (a custom
  /// provider with a wrong `chatPath`). Must not retire the whole catalogue.
  static final RegExp _routeWording = RegExp(
    r'invalid url|no route|route not found|cannot\s+(post|get)|'
    r'method not allowed|endpoint not found|unknown url|page not found|'
    r'404 not found|not a valid path|unsupported path',
    caseSensitive: false,
  );

  /// Account-level: the whole key is out of budget / banned, every model
  /// would answer the same.
  static final RegExp _accountWording = RegExp(
    r'insufficient[_ ]quota|quota exceeded|exceeded your .*quota|credit'
    r'(s| balance)?\b.*(exhaust|ran out|insufficient|low|depleted)|'
    r'out of credits|insufficient (credit|balance|funds)|'
    r'billing|balance is (too )?low|top ?up|spending limit|'
    r'payment method|account.*(suspend|disabled|banned|locked)|'
    r'unauthorized key|invalid api key|api key.*(invalid|expired|revoked)',
    caseSensitive: false,
  );

  /// Bad credentials worded around *tokens* — the way most gateways and
  /// custom providers put it ("your token has been deactivated", "API token
  /// expired", "invalid key"). The key is dead, not the request: never
  /// blame the model, block the provider and fail over.
  static final RegExp _authWording = RegExp(
    r'\b(api[ _-]?key|token|secret|access key)\b.{0,40}\b(invalid|expired|'
    r'revoked|deactivated|disabled|suspend|blocked|not found|wrong|'
    r'no longer (valid|active)|has been (revoked|disabled|deactivated|blocked))|'
    r'\binvalid (api[ _-]?key|token|secret)|\bunauthori[sz]ed\b|'
    r'authentication_error|permission_error|invalid_api_key|'
    r'(token|key)_not_found|missing (api[ _-]?key|token)',
    caseSensitive: false,
  );

  /// Model-level: still listed, but no longer usable without paying.
  static final RegExp _notFreeWording = RegExp(
    r'payment required|no longer free|not free|free (tier|plan|variant).*(end|'
    r'expir|remov|discontinu|exhaust)|requires? (a )?(paid|purchase)|'
    r'paid (plan|subscription|model|tier)|upgrade.*(paid|plan)|'
    r'purchase|paywall|premium (only|model)|subscription required',
    caseSensitive: false,
  );

  /// This particular model cannot be served right now (gateway channel down,
  /// model overloaded). Unlike a malformed request it is worth failing over —
  /// e.g. aihubmix answers HTTP 400 `no_available_channel` for a dead model.
  static final RegExp _modelUnavailableWording = RegExp(
    r'no_?available[ _-]?channel|cannot be served|unable to serve|'
    r'(model|channel|upstream).{0,40}(unavailable|not available|'
    r'not currently available)|temporarily unavailable',
    caseSensitive: false,
  );

  /// Generic gateway wrapper errors that hide the real reason behind a 400:
  /// `{"error":{"message":"Upstream model request failed (HTTP 400, ref: …).
  /// Please try again.","type":"upstream_error","code":"upstream_failed"}}`.
  /// The channel behind the gateway could not serve this model — another
  /// candidate can, so treat it as retryable rather than a malformed request.
  static final RegExp _upstreamFailedWording = RegExp(
    r'upstream (model )?request failed|upstream[_ ]?(error|failed)',
    caseSensitive: false,
  );

  /// Same wording the failover core already treats as a model-specific 400.
  static final RegExp _contextOverflow = RegExp(
    r'context (length|window)|maximum context|too (many|long) (tokens|prompt)|'
    r'exceed[s]? (the )?(maximum|context|model)|input tokens|prompt is too long',
    caseSensitive: false,
  );

  /// Classifies one upstream error.
  static FailureKind classify({
    required int status,
    required String body,
  }) {
    final text = body.trim();
    final lower = text.toLowerCase();

    if (status == 402) {
      // "Insufficient credits" / "quota exceeded" is the *account*, every
      // model of this provider answers the same way — never retire on it.
      // A bare 402 ("Payment required") means the model itself went paid.
      if (_accountWording.hasMatch(lower)) return FailureKind.accountLimit;
      return FailureKind.notFree;
    }
    if (status == 405 && lower.contains('payment')) {
      return FailureKind.notFree;
    }
    if (status == 410) return FailureKind.notFree;

    if (status == 401) return FailureKind.auth;

    if (status == 404) {
      // A wrong path answers "Invalid URL …", a dead model answers
      // "No endpoints found for …" or "model not found". Empty bodies are
      // treated as "gone" — that is what most catalogues return for retired ids.
      if (_routeWording.hasMatch(lower)) return FailureKind.badRequest;
      if (text.isEmpty || _goneWording.hasMatch(lower)) {
        return FailureKind.notFree;
      }
      // Any other 404 on a chat endpoint is a dead model id in practice.
      return FailureKind.notFree;
    }

    if (status == 403) {
      if (_authWording.hasMatch(lower)) return FailureKind.auth;
      if (_accountWording.hasMatch(lower)) return FailureKind.accountLimit;
      if (_notFreeWording.hasMatch(lower)) return FailureKind.notFree;
      return FailureKind.auth;
    }

    if (status == 400 || status == 422 || status == 409) {
      if (_contextOverflow.hasMatch(lower)) return FailureKind.transient;
      if (_authWording.hasMatch(lower)) return FailureKind.auth;
      if (_accountWording.hasMatch(lower)) return FailureKind.accountLimit;
      if (_notFreeWording.hasMatch(lower)) return FailureKind.notFree;
      if (_modelUnavailableWording.hasMatch(lower)) {
        return FailureKind.transient;
      }
      if (_upstreamFailedWording.hasMatch(lower)) return FailureKind.transient;
      return FailureKind.badRequest;
    }

    if (status == 429) {
      // Daily / per-minute free limits reset on their own — cool down, never
      // retire. Only an explicit "free tier ended" counts as not free any more.
      // An explicit account/billing limit applies to every model of that
      // account, so the failover chain can skip the provider's siblings.
      if (_authWording.hasMatch(lower)) return FailureKind.auth;
      if (_accountWording.hasMatch(lower)) return FailureKind.accountLimit;
      if (_notFreeWording.hasMatch(lower)) return FailureKind.notFree;
      return FailureKind.transient;
    }

    // 408, 5xx and anything unclassified: the model is not to blame.
    return FailureKind.transient;
  }

  /// Short human-readable reason kept on the model / in the logs.
  static String describe(FailureKind kind, int status, String body) {
    final snippet = _short(body);
    switch (kind) {
      case FailureKind.notFree:
        return 'HTTP $status — no longer free / discontinued ($snippet)';
      case FailureKind.accountLimit:
        return 'HTTP $status — provider account limit ($snippet)';
      case FailureKind.auth:
        return 'HTTP $status — provider rejected the key';
      case FailureKind.badRequest:
        return 'HTTP $status — rejected request ($snippet)';
      case FailureKind.transient:
        return 'HTTP $status — temporary ($snippet)';
    }
  }

  static String _short(String s) {
    final t = s.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (t.isEmpty) return 'no body';
    return t.length > 120 ? '${t.substring(0, 120)}…' : t;
  }
}
