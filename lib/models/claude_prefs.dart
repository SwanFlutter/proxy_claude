/// Choices made on the Claude tab, persisted inside [AppSettings].
///
/// Targets are keyed by the canonical Claude model name (see
/// `ClaudeModels.groupKey`), so `claude-opus-5.5` from one provider and
/// `claude-opus-5-5` from another are the same target.
class ClaudeModelSettings {
  /// Explicit approval per target. A missing entry means **approved**.
  final Map<String, bool> approvals;

  /// Ordered `providerId|modelId` keys that answer for a target instead of
  /// the provider's own Claude copies. Empty = use the real copies.
  final Map<String, List<String>> behind;

  const ClaudeModelSettings({
    this.approvals = const {},
    this.behind = const {},
  });

  bool isApproved(String target) => approvals[target] ?? true;

  List<String> behindOf(String target) => behind[target] ?? const [];

  ClaudeModelSettings withApproval(String target, bool approved) =>
      ClaudeModelSettings(
        approvals: {...approvals, target: approved},
        behind: behind,
      );

  /// [keys] empty removes the mapping (back to the real copies).
  ClaudeModelSettings withBehind(String target, List<String> keys) {
    final next = {...behind};
    if (keys.isEmpty) {
      next.remove(target);
    } else {
      next[target] = List.unmodifiable(keys);
    }
    return ClaudeModelSettings(approvals: approvals, behind: next);
  }

  Map<String, dynamic> toJson() => {
        'approvals': approvals,
        'behind': behind,
      };

  factory ClaudeModelSettings.fromJson(Map<String, dynamic> j) =>
      ClaudeModelSettings(
        approvals: (j['approvals'] as Map?)
                ?.map((k, v) => MapEntry(k.toString(), v == true)) ??
            const {},
        behind: (j['behind'] as Map?)?.map(
              (k, v) => MapEntry(
                k.toString(),
                (v as List?)?.map((e) => e.toString()).toList() ?? const [],
              ),
            ) ??
            const {},
      );
}
