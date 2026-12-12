import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../models/model_info.dart';
import '../../models/provider_config.dart';
import '../../state/chat_controller.dart';
import '../../state/controllers.dart';
import '../widgets/common.dart';

class ChatPage extends ConsumerStatefulWidget {
  const ChatPage({super.key});

  @override
  ConsumerState<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends ConsumerState<ChatPage> {
  final _inputCtrl = TextEditingController();
  final _scrollCtrl = ScrollController();
  bool _defaultsApplied = false;

  @override
  void dispose() {
    _inputCtrl.dispose();
    _scrollCtrl.dispose();
    super.dispose();
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scrollCtrl.hasClients) return;
      _scrollCtrl.animateTo(
        _scrollCtrl.position.maxScrollExtent,
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeOut,
      );
    });
  }

  /// Auto-selects the first provider that has cached models so the user can
  /// start chatting immediately.
  void _ensureDefaults(List<ProviderConfig> providers, List<ModelInfo> models) {
    if (_defaultsApplied) return;
    final chat = ref.read(chatControllerProvider);
    if (chat.providerId != null) {
      _defaultsApplied = true;
      return;
    }
    final withModels = providers.where(
        (p) => models.any((m) => m.providerId == p.id));
    final pick = withModels.isNotEmpty
        ? withModels.first
        : (providers.isNotEmpty ? providers.first : null);
    if (pick != null) {
      ref.read(chatControllerProvider.notifier).selectProvider(pick.id);
    }
    _defaultsApplied = true;
  }

  Future<void> _send() async {
    final text = _inputCtrl.text;
    if (text.trim().isEmpty) return;
    _inputCtrl.clear();
    await ref.read(chatControllerProvider.notifier).send(text);
    _scrollToBottom();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final chat = ref.watch(chatControllerProvider);
    final providers = ref.watch(providersProvider);
    final allModels =
        ref.watch(modelsStreamProvider).value ?? const <ModelInfo>[];

    // Defer default selection — modifying a provider inside build() throws.
    if (!_defaultsApplied) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _ensureDefaults(providers, allModels);
      });
    }

    // Guard against stale ids — only use a selection if it still exists in
    // the current provider / model lists (a provider may have been deleted or
    // a model retired since the user last picked one).
    final providerId = providers.any((p) => p.id == chat.providerId)
        ? chat.providerId
        : null;
    final provider = providers.where((p) => p.id == providerId).firstOrNull;
    final models = provider == null
        ? const <ModelInfo>[]
        : allModels.where((m) => m.providerId == provider.id).toList();
    final effectiveModelId = models.any((m) => m.id == chat.modelId)
        ? chat.modelId
        : models.firstOrNull?.id;

    ref.listen(chatControllerProvider, (_, __) => _scrollToBottom());

    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        children: [
          // ── Selection bar ──────────────────────────────────────────────────
          Wrap(
            spacing: 12,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              // Provider dropdown
              SizedBox(
                width: 200,
                child: DropdownButtonFormField<String>(
                  decoration: const InputDecoration(
                    labelText: 'Provider',
                    isDense: true,
                    border: OutlineInputBorder(),
                    contentPadding:
                        EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  ),
                  initialValue: providerId,
                  enabled: providers.isNotEmpty,
                  isExpanded: true,
                  items: [
                    for (final p in providers)
                      DropdownMenuItem(
                        value: p.id,
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              p.enabled
                                  ? Icons.cloud_done_outlined
                                  : Icons.cloud_off_outlined,
                              size: 16,
                              color: p.enabled
                                  ? Colors.green
                                  : Colors.grey,
                            ),
                            const SizedBox(width: 6),
                            Flexible(
                              child: Text(
                                p.name,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ],
                        ),
                      ),
                  ],
                  onChanged: (v) => ref
                      .read(chatControllerProvider.notifier)
                      .selectProvider(v),
                ),
              ),

              // Model dropdown
              SizedBox(
                width: 240,
                child: DropdownButtonFormField<String>(
                  decoration: const InputDecoration(
                    labelText: 'Model',
                    isDense: true,
                    border: OutlineInputBorder(),
                    contentPadding:
                        EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  ),
                  initialValue: effectiveModelId,
                  enabled: models.isNotEmpty,
                  // Constrain the selected item to the field width so long
                  // model names ellipsize instead of overflowing the row.
                  isExpanded: true,
                  items: [
                    for (final m in models)
                      DropdownMenuItem(
                        value: m.id,
                        child: Text(
                          m.displayName ?? m.id,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                  onChanged: (v) => ref
                      .read(chatControllerProvider.notifier)
                      .selectModel(v),
                ),
              ),

              // Test buttons
              FilledButton.tonalIcon(
                onPressed: (chat.busy || effectiveModelId == null)
                    ? null
                    : () async {
                        await ref
                            .read(chatControllerProvider.notifier)
                            .testModel();
                        _scrollToBottom();
                      },
                icon: const Icon(Icons.bolt_outlined, size: 18),
                label: const Text('Test model'),
              ),
              FilledButton.tonalIcon(
                onPressed: (chat.busy || provider == null)
                    ? null
                    : () async {
                        await ref
                            .read(chatControllerProvider.notifier)
                            .testProvider();
                        _scrollToBottom();
                      },
                icon: const Icon(Icons.wifi_tethering, size: 18),
                label: const Text('Test provider'),
              ),

              // Clear
              IconButton.outlined(
                tooltip: 'Clear conversation',
                icon: const Icon(Icons.clear_all_outlined),
                onPressed: chat.messages.isEmpty
                    ? null
                    : () =>
                        ref.read(chatControllerProvider.notifier).clear(),
              ),
            ],
          ),

          if (provider != null && models.isEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                'No models cached for ${provider.name}. '
                'Sync models on the Models tab first, or test the provider above.',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),

          if (chat.error != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                chat.error!,
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: theme.colorScheme.error),
              ),
            ),

          if (chat.lastTest != null) ...[
            const SizedBox(height: 8),
            _TestReportCard(report: chat.lastTest!),
          ],

          const SizedBox(height: 12),

          // ── Messages ────────────────────────────────────────────────────────
          Expanded(
            child: chat.messages.isEmpty
                ? Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.chat_outlined,
                            size: 48,
                            color: theme.colorScheme.outline),
                        const SizedBox(height: 12),
                        Text(
                          'Chat & test your models',
                          style: theme.textTheme.titleSmall,
                        ),
                        const SizedBox(height: 4),
                        Text(
                          'Pick a provider and model, then send a message\n'
                          'or run a quick connectivity test.',
                          textAlign: TextAlign.center,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  )
                : ListView.builder(
                    controller: _scrollCtrl,
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    itemCount: chat.messages.length,
                    itemBuilder: (context, i) {
                      final msg = chat.messages[i];
                      return _MessageBubble(message: msg);
                    },
                  ),
          ),

          // ── Input ───────────────────────────────────────────────────────────
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _inputCtrl,
                  maxLines: 4,
                  minLines: 1,
                  textInputAction: TextInputAction.send,
                  decoration: const InputDecoration(
                    hintText: 'Type a message…',
                    border: OutlineInputBorder(),
                    contentPadding:
                        EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  ),
                  onSubmitted: (_) => _send(),
                  enabled: !chat.busy,
                ),
              ),
              const SizedBox(width: 8),
              IconButton.filled(
                icon: chat.busy
                    ? const SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.send),
                onPressed: chat.busy ? null : _send,
                tooltip: 'Send',
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Renders a single chat message as a bubble.
class _MessageBubble extends StatelessWidget {
  final ChatMessage message;
  const _MessageBubble({required this.message});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isUser = message.role == 'user';
    final isSystem = message.role == 'system';

    if (isSystem) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Center(
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            decoration: BoxDecoration(
              color: theme.colorScheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Text(
              message.content,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
                fontStyle: FontStyle.italic,
              ),
            ),
          ),
        ),
      );
    }

    final isAssistant = message.role == 'assistant';
    final bg = isUser
        ? theme.colorScheme.primaryContainer
        : theme.colorScheme.surfaceContainerHigh;
    final fg = isUser
        ? theme.colorScheme.onPrimaryContainer
        : theme.colorScheme.onSurface;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        mainAxisAlignment:
            isUser ? MainAxisAlignment.end : MainAxisAlignment.start,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (!isUser) ...[
            CircleAvatar(
              radius: 14,
              backgroundColor: theme.colorScheme.secondaryContainer,
              child: Icon(Icons.smart_toy_outlined,
                  size: 16, color: theme.colorScheme.onSecondaryContainer),
            ),
            const SizedBox(width: 8),
          ],
          Flexible(
            child: Container(
              constraints: BoxConstraints(
                maxWidth: MediaQuery.of(context).size.width * 0.7,
              ),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: bg,
                borderRadius: BorderRadius.only(
                  topLeft: const Radius.circular(12),
                  topRight: const Radius.circular(12),
                  bottomLeft: isUser
                      ? const Radius.circular(12)
                      : const Radius.circular(2),
                  bottomRight: isUser
                      ? const Radius.circular(2)
                      : const Radius.circular(12),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (isAssistant && message.modelId != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: Text(
                        message.modelId!,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: fg.withValues(alpha: 0.6),
                        ),
                      ),
                    ),
                  SelectableText(
                    message.content,
                    style: theme.textTheme.bodyMedium?.copyWith(color: fg),
                  ),
                  if (message.latencyMs != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(
                        '${message.latencyMs}ms',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: fg.withValues(alpha: 0.5),
                        ),
                      ),
                    ),
                  Align(
                    alignment: Alignment.centerRight,
                    child: IconButton(
                      tooltip: 'Copy message',
                      visualDensity: VisualDensity.compact,
                      iconSize: 14,
                      icon: Icon(Icons.copy_all_outlined,
                          color: fg.withValues(alpha: 0.55)),
                      onPressed: () => copyToClipboard(
                          context, message.content, 'Message'),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Full result of the last model / provider test: every detail on screen and
/// one button that copies the whole report as plain text.
class _TestReportCard extends StatelessWidget {
  final TestReport report;
  const _TestReportCard({required this.report});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final ok = report.ok;
    final color = ok ? Colors.green : theme.colorScheme.error;

    Widget row(String label, String value) => Padding(
          padding: const EdgeInsets.only(top: 2),
          child: Text.rich(
            TextSpan(children: [
              TextSpan(
                text: '$label: ',
                style: theme.textTheme.bodySmall?.copyWith(
                  fontWeight: FontWeight.w700,
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              TextSpan(
                text: value,
                style: theme.textTheme.bodySmall
                    ?.copyWith(fontFamily: 'monospace'),
              ),
            ]),
          ),
        );

    return Card(
      margin: EdgeInsets.zero,
      color: ok
          ? Colors.green.withValues(alpha: 0.06)
          : theme.colorScheme.errorContainer.withValues(alpha: 0.25),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 8, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(ok ? Icons.check_circle_outline : Icons.error_outline,
                    size: 16, color: color),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '${report.kind == 'model' ? 'Model' : 'Provider'} test '
                    '${ok ? 'passed' : 'failed'} · ${report.providerName}',
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      color: color,
                    ),
                  ),
                ),
                IconButton(
                  tooltip: 'Copy full test result',
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.copy_all_outlined, size: 16),
                  onPressed: () =>
                      copyToClipboard(context, report.asText, 'Test result'),
                ),
                IconButton(
                  tooltip: 'Copy just the error',
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.content_copy_outlined, size: 16),
                  onPressed: report.detail == null
                      ? null
                      : () => copyToClipboard(
                          context, report.detail!, 'Error detail'),
                ),
              ],
            ),
            if (report.modelId != null) row('model', report.modelId!),
            if (report.endpoint != null) row('endpoint', report.endpoint!),
            if (report.statusCode != null)
              row('http', '${report.statusCode}'),
            row('latency', '${report.latencyMs}ms'),
            if (report.detail != null && report.detail!.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: SelectableText(
                  report.detail!,
                  style: theme.textTheme.bodySmall?.copyWith(color: color),
                ),
              ),
            if (report.response != null && report.response!.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: SelectableText(
                  report.response!,
                  maxLines: 6,
                  style: theme.textTheme.bodySmall?.copyWith(
                    fontFamily: 'monospace',
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
