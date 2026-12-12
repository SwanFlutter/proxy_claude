import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/model_router.dart';
import '../../models/model_info.dart';
import '../../state/controllers.dart';
import '../widgets/common.dart';

/// Manage Claude-named models across every provider.
///
/// Only Claude models are listed, **one row per model name** (the same
/// `claude-opus-5.5` from several providers is a single entry). Per row:
///  * an approval switch (default: approved);
///  * what actually answers behind the name — by default the providers' own
///    Claude copies, or any ordered list of pool models (a failover chain).
class ClaudePage extends ConsumerWidget {
  const ClaudePage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final all = ref.watch(modelsStreamProvider).value ?? const <ModelInfo>[];
    final settings = ref.watch(settingsNotifierProvider);
    final prefs = settings.claudeModels;
    final grouped = ClaudeModels.group(all);

    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Icons.psychology_outlined,
                  size: 18, color: theme.colorScheme.primary),
              const SizedBox(width: 6),
              Text(
                'Claude models (${grouped.length})',
                style: theme.textTheme.titleSmall
                    ?.copyWith(fontWeight: FontWeight.w700),
              ),
              const Spacer(),
              Text(
                '${all.where(ClaudeModels.isClaude).length} copies across '
                '${grouped.values.expand((l) => l).map((m) => m.providerId).toSet().length} provider(s)',
                style: theme.textTheme.labelSmall
                    ?.copyWith(color: theme.colorScheme.outline),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            'One row per Claude model. Approval defaults to yes. Map any pool '
            'model behind a name to fail over into it when the first one is '
            'rate-limited. A real Claude model is used when you pick it in Chat.',
            style: theme.textTheme.bodySmall
                ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
          ),
          const SizedBox(height: 12),
          Expanded(
            child: grouped.isEmpty
                ? Center(
                    child: Text(
                      'No Claude-named models cached yet.\n'
                      'Sync models on the Models tab first.',
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodyMedium,
                    ),
                  )
                : ListView.separated(
                    padding: EdgeInsets.zero,
                    itemCount: grouped.length,
                    separatorBuilder: (context, index) =>
                        const SizedBox(height: 6),
                    itemBuilder: (context, i) {
                      final entry = grouped.entries.elementAt(i);
                      return _ClaudeRow(
                        target: entry.key,
                        copies: entry.value,
                        approved: prefs.isApproved(entry.key),
                        mapped: prefs.behindOf(entry.key),
                        allModels: all,
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

/// One Claude model name: approval, what answers behind it, provider copies.
class _ClaudeRow extends ConsumerWidget {
  final String target;
  final List<ModelInfo> copies;
  final bool approved;
  final List<String> mapped;
  final List<ModelInfo> allModels;

  const _ClaudeRow({
    required this.target,
    required this.copies,
    required this.approved,
    required this.mapped,
    required this.allModels,
  });

  ModelInfo? _find(String key) {
    for (final m in allModels) {
      if (m.key == key) return m;
    }
    return null;
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final settings = ref.watch(settingsNotifierProvider);
    final prefs = settings.claudeModels;
    final enabledProviders = {
      for (final p in ref.watch(providersProvider))
        if (p.enabled) p.id,
    };

    final flag = approved
        ? (mapped.isEmpty ? 'real Claude' : 'mapped')
        : 'not approved';

    return Opacity(
      opacity: approved ? 1 : 0.45,
      child: Card(
        margin: EdgeInsets.zero,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 6, 8, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.psychology,
                      size: 16,
                      color: approved
                          ? theme.colorScheme.primary
                          : theme.colorScheme.outline),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      ClaudeModels.displayName(target),
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                        fontSize: 13,
                      ),
                    ),
                  ),
                  Text(
                    flag,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: approved
                          ? theme.colorScheme.primary
                          : theme.colorScheme.outline,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Tooltip(
                    message: approved
                        ? 'Approved (default) — switch off to exclude it'
                        : 'Not approved',
                    child: Switch(
                      value: approved,
                      onChanged: (v) => ref
                          .read(settingsNotifierProvider.notifier)
                          .update(settings.copyWith(
                            claudeModels: prefs.withApproval(target, v),
                          )),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 2),
              // ── What answers ────────────────────────────────────────────
              Wrap(
                spacing: 4,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (mapped.isEmpty)
                    for (final m in copies)
                      _copyChip(
                        context,
                        theme,
                        m,
                        live: enabledProviders.contains(m.providerId),
                      )
                  else
                    for (var i = 0; i < mapped.length; i++)
                      _mappedChip(context, ref, theme, mapped, i),
                  if (mapped.isEmpty && copies.isEmpty)
                    Text('no copy in the pool',
                        style: theme.textTheme.bodySmall
                            ?.copyWith(color: theme.colorScheme.outline)),
                  ActionChip(
                    avatar: const Icon(Icons.add, size: 14),
                    label: const Text('Map model behind…'),
                    visualDensity: VisualDensity.compact,
                    onPressed: () => _openMapper(context, ref),
                  ),
                  if (mapped.isNotEmpty)
                    TextButton.icon(
                      icon: const Icon(Icons.undo, size: 14),
                      label: const Text('Reset to real copies'),
                      onPressed: () => ref
                          .read(settingsNotifierProvider.notifier)
                          .update(settings.copyWith(
                            claudeModels: prefs.withBehind(target, const []),
                          )),
                    ),
                ],
              ),
              // ── Where this name comes from ─────────────────────────────
              if (copies.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    'offered by: ${copies.map((m) => '${m.providerName} (${m.id})').join(' · ')}',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall
                        ?.copyWith(color: theme.colorScheme.outline),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _copyChip(BuildContext context, ThemeData theme, ModelInfo m,
      {required bool live}) {
    return Tooltip(
      message: live
          ? '${m.providerName} · ${m.id}'
          : '${m.providerName} · ${m.id} (provider disabled)',
      child: Chip(
        visualDensity: VisualDensity.compact,
        avatar: Icon(
          live ? Icons.cloud_done_outlined : Icons.cloud_off_outlined,
          size: 14,
          color: live ? Colors.green : theme.colorScheme.outline,
        ),
        label: Text(
          '${m.providerName} · ${m.id}',
          style: theme.textTheme.labelSmall,
        ),
      ),
    );
  }

  Widget _mappedChip(
      BuildContext context, WidgetRef ref, ThemeData theme, List<String> list, int i) {
    final m = _find(list[i]);
    final label = m == null ? list[i] : '${m.providerName} · ${m.id}';
    return InputChip(
      visualDensity: VisualDensity.compact,
      avatar: CircleAvatar(
        radius: 8,
        child: Text('${i + 1}', style: const TextStyle(fontSize: 9)),
      ),
      label: Text(
        m == null ? '$label (missing)' : label,
        style: theme.textTheme.labelSmall,
      ),
      tooltip: i == 0
          ? 'Answers first; the rest are failover'
          : 'Failover #${i + 1}',
      onDeleted: () {
        final next = [...list]..removeAt(i);
        final settings = ref.read(settingsNotifierProvider);
        ref.read(settingsNotifierProvider.notifier).update(settings.copyWith(
          claudeModels: settings.claudeModels.withBehind(target, next),
        ));
      },
    );
  }

  Future<void> _openMapper(BuildContext context, WidgetRef ref) async {
    final result = await showDialog<List<String>>(
      context: context,
      builder: (_) => _ModelMapDialog(
        target: target,
        initial: mapped,
        pool: allModels,
      ),
    );
    if (result == null || !context.mounted) return;
    final settings = ref.read(settingsNotifierProvider);
    ref.read(settingsNotifierProvider.notifier).update(settings.copyWith(
      claudeModels: settings.claudeModels.withBehind(target, result),
    ));
    showSnack(context, 'Behind ${ClaudeModels.displayName(target)}: '
        '${result.isEmpty ? 'real copies' : '${result.length} model(s)'}');
  }
}

/// Picks the ordered chain of pool models that answer behind one Claude name.
class _ModelMapDialog extends StatefulWidget {
  final String target;
  final List<String> initial;
  final List<ModelInfo> pool;

  const _ModelMapDialog({
    required this.target,
    required this.initial,
    required this.pool,
  });

  @override
  State<_ModelMapDialog> createState() => _ModelMapDialogState();
}

class _ModelMapDialogState extends State<_ModelMapDialog> {
  late final List<String> _chain = [...widget.initial];
  final _search = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final byKey = {for (final m in widget.pool) m.key: m};
    final filtered = widget.pool.where((m) {
      if (_query.isEmpty) return true;
      final q = _query.toLowerCase();
      return m.id.toLowerCase().contains(q) ||
          m.providerName.toLowerCase().contains(q);
    }).toList()
      ..sort((a, b) {
        final t = ModelCapability.tier(b).rank
            .compareTo(ModelCapability.tier(a).rank);
        if (t != 0) return t;
        final f = (b.isFree ? 1 : 0).compareTo(a.isFree ? 1 : 0);
        return f != 0 ? f : a.id.compareTo(b.id);
      });

    return AlertDialog(
      title: Text('Behind ${ClaudeModels.displayName(widget.target)}'),
      content: SizedBox(
        width: 560,
        height: 480,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'Order matters: the first model answers, the rest are tried on '
              'failure (rate limit, quota, outage).',
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
            const SizedBox(height: 8),
            if (_chain.isNotEmpty)
              Wrap(
                spacing: 4,
                runSpacing: 4,
                children: [
                  for (var i = 0; i < _chain.length; i++)
                    InputChip(
                      visualDensity: VisualDensity.compact,
                      avatar: CircleAvatar(
                        radius: 8,
                        child: Text('${i + 1}',
                            style: const TextStyle(fontSize: 9)),
                      ),
                      label: Text(
                        byKey[_chain[i]] == null
                            ? '${_chain[i]} (missing)'
                            : '${byKey[_chain[i]]!.providerName} · ${byKey[_chain[i]]!.id}',
                        style: theme.textTheme.labelSmall,
                      ),
                      onDeleted: () => setState(() => _chain.removeAt(i)),
                    ),
                ],
              ),
            const SizedBox(height: 8),
            TextField(
              controller: _search,
              onChanged: (v) => setState(() => _query = v),
              decoration: const InputDecoration(
                isDense: true,
                prefixIcon: Icon(Icons.search, size: 18),
                hintText: 'Search the whole pool…',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 8),
            Expanded(
              child: ListView.builder(
                itemCount: filtered.length,
                itemBuilder: (context, i) {
                  final m = filtered[i];
                  final idx = _chain.indexOf(m.key);
                  final selected = idx >= 0;
                  return ListTile(
                    dense: true,
                    leading: Icon(
                      selected ? Icons.check_circle : Icons.add_circle_outline,
                      size: 18,
                      color: selected
                          ? theme.colorScheme.primary
                          : theme.colorScheme.outline,
                    ),
                    title: Text(
                      m.id,
                      style: theme.textTheme.bodySmall
                          ?.copyWith(fontFamily: 'monospace'),
                    ),
                    subtitle: Text(
                      '${m.providerName}'
                      '${m.isFree ? ' · free' : ''}'
                      ' · ${ModelCapability.tier(m).label}',
                      style: theme.textTheme.labelSmall,
                    ),
                    trailing: selected
                        ? Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              IconButton(
                                tooltip: 'Move up',
                                icon: const Icon(Icons.arrow_upward, size: 16),
                                onPressed: idx > 0
                                    ? () => setState(() {
                                          final e = _chain.removeAt(idx);
                                          _chain.insert(idx - 1, e);
                                        })
                                    : null,
                              ),
                              IconButton(
                                tooltip: 'Move down',
                                icon:
                                    const Icon(Icons.arrow_downward, size: 16),
                                onPressed: idx < _chain.length - 1
                                    ? () => setState(() {
                                          final e = _chain.removeAt(idx);
                                          _chain.insert(idx + 1, e);
                                        })
                                    : null,
                              ),
                            ],
                          )
                        : null,
                    onTap: () => setState(() {
                      if (selected) {
                        _chain.removeAt(idx);
                      } else {
                        _chain.add(m.key);
                      }
                    }),
                  );
                },
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(const <String>[]),
          child: const Text('Use real copies'),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(null),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop([..._chain]),
          child: Text('Save chain (${_chain.length})'),
        ),
      ],
    );
  }
}
