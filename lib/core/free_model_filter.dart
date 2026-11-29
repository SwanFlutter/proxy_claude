/// Heuristic + metadata based detection of free-to-use models.
///
/// Detection strategy:
///  1. Explicit positive pricing is always paid, even for providers with a
///     free tier.
///  2. Zero pricing metadata means free.
///  3. A provider-level flag covers catalogs available on a free tier but
///     lacking pricing metadata (e.g. Groq, Gemini, and NVIDIA).
///  4. Free-ID patterns cover OpenRouter's `:free` suffix and similar labels.
class FreeModelFilter {
  const FreeModelFilter._();

  static const List<String> _freeSuffixes = [
    ':free',
    '-free',
    '_free',
    '.free',
    '(free)',
  ];

  static const List<String> _freeSubstrings = [
    'free-tier',
    'freetier',
  ];

  static final RegExp _standaloneFree =
      RegExp(r'(?:^|[^a-z0-9])free(?:[^a-z0-9]|$)');

  static bool isFree({
    required String modelId,
    double? promptPrice,
    double? completionPrice,
    bool assumeProviderFree = false,
  }) {
    if ((promptPrice != null && promptPrice > 0) ||
        (completionPrice != null && completionPrice > 0)) {
      return false;
    }
    if (promptPrice != null &&
        completionPrice != null &&
        promptPrice <= 0 &&
        completionPrice <= 0) {
      return true;
    }
    if (assumeProviderFree) return true;
    final id = modelId.toLowerCase().trim();
    for (final suffix in _freeSuffixes) {
      if (id.endsWith(suffix)) return true;
    }
    for (final s in _freeSubstrings) {
      if (id.contains(s)) return true;
    }
    if (_standaloneFree.hasMatch(id)) return true;
    return false;
  }
}
