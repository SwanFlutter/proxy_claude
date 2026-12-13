import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:proxy_claude/core/model_router.dart';
import 'package:proxy_claude/models/claude_prefs.dart';
import 'package:proxy_claude/models/model_info.dart';
import 'package:proxy_claude/models/provider_config.dart';
import 'package:proxy_claude/models/settings.dart';
import 'package:proxy_claude/services/chat_proxy_core.dart';

ModelInfo _m(String id, String pid, {String? name, bool free = true}) => ModelInfo(
      id: id,
      providerId: pid,
      providerName: name ?? pid.toUpperCase(),
      isFree: free,
      lastSeen: DateTime(2026, 1, 1),
    );

ProviderConfig _p(String id) => ProviderConfig(
      id: id,
      name: id.toUpperCase(),
      preset: ProviderPreset.custom,
      baseUrl: 'http://$id/v1',
      modelsPath: '/models',
      chatPath: '/chat/completions',
      enabled: true,
      assumeAllFree: false,
      apiKey: 'k',
    );

void main() {
  group('Claude detection and grouping', () {
    test('only Claude-named models are collected, one row per name', () {
      final models = [
        _m('claude.opus.5.5', 'p1'),
        _m('claude-opus-5-5', 'p2'), // same model, different spelling
        _m('free/claude-sonnet-4.6', 'p3'),
        _m('gpt-4o', 'p1'),
        _m('gemini-2.0-flash', 'p2'),
        _m('deepseek-r1:free', 'p3'),
      ];
      final grouped = ClaudeModels.group(models);

      expect(grouped.keys.toList(), ['claude.opus.5.5', 'claude.sonnet.4.6']);
      expect(grouped['claude.opus.5.5']!.length, 2,
          reason: 'both provider copies live in the SAME row');
      expect(grouped['claude.sonnet.4.6']!.single.providerId, 'p3');
      // The non-Claude models never appear.
      final all = grouped.values.expand((l) => l).map((m) => m.id);
      expect(all, isNot(contains('gpt-4o')));
      expect(all, isNot(contains('deepseek-r1:free')));
    });

    test('date suffixes and vendor prefixes normalise to one key', () {
      expect(
        ClaudeModels.groupKey(_m('anthropic/claude-3-5-sonnet-20241022', 'p1')),
        'claude.3.5.sonnet (2024-10-22)',
      );
      expect(
        ClaudeModels.groupKey(_m('us.anthropic.claude-opus-4-1-v1:0', 'p1')),
        'claude.opus.4.1.v1',
      );
      expect(ClaudeModels.groupKey(_m('gpt-4o', 'p1')), isNull);
    });

    test('display name is human readable', () {
      expect(ClaudeModels.displayName('claude.opus.5.5'), 'Claude Opus 5.5');
      expect(ClaudeModels.displayName('claude.sonnet.4.6'),
          'Claude Sonnet 4.6');
    });
  });

  group('approval defaults', () {
    test('unset means approved', () {
      const prefs = ClaudeModelSettings();
      expect(prefs.isApproved('claude.opus.5.5'), isTrue);
      expect(
          prefs.withApproval('claude.opus.5.5', false)
              .isApproved('claude.opus.5.5'),
          isFalse);
    });

    test('approval and mapping survive a JSON round-trip', () {
      final prefs = const ClaudeModelSettings()
          .withApproval('claude.opus.5.5', false)
          .withBehind('claude-sonnet-4.6', ['p1|m1', 'p2|m2']);
      final decoded =
          ClaudeModelSettings.fromJson(jsonDecode(jsonEncode(prefs.toJson())));
      expect(decoded.isApproved('claude.opus.5.5'), isFalse);
      expect(decoded.isApproved('claude-sonnet-4.6'), isTrue);
      expect(decoded.behindOf('claude-sonnet-4.6'), ['p1|m1', 'p2|m2']);
    });

    test('AppSettings persists the Claude tab state', () {
      final s = AppSettings.defaults().copyWith(
        claudeModels: const ClaudeModelSettings()
            .withBehind('claude.opus.5.5', ['p1|m']),
      );
      final decoded = AppSettings.fromJson(
          jsonDecode(jsonEncode(s.toJson())) as Map<String, dynamic>);
      expect(decoded.claudeModels.behindOf('claude.opus.5.5'), ['p1|m']);
    });
  });

  group('routing through the Claude tab', () {
    late List<ProviderConfig> providers;
    late List<ModelInfo> pool;

    setUp(() {
      providers = [_p('p1'), _p('p2'), _p('p3')];
      pool = [
        _m('claude.opus.5.5', 'p1'),
        _m('claude.opus.5.5', 'p2'),
        _m('some-strong-model', 'p3'),
        _m('another-model', 'p1'),
      ];
    });

    List<FailoverCandidate> chainWith(ClaudeModelSettings prefs,
            {String requested = 'claude.opus.5.5'}) =>
        buildChain(
          models: pool,
          providers: providers,
          requestedModel: requested,
          claudeTargets: ClaudeTargetResolver(prefs),
        ).chain;

    test('no customisation: the real copies answer (default approved)', () {
      final chain = chainWith(const ClaudeModelSettings());
      expect(chain.map((c) => '${c.provider.id}|${c.model.id}'),
          ['p1|claude.opus.5.5', 'p2|claude.opus.5.5']);
    });

    test('a mapped chain answers in order, enabling failover', () {
      final prefs = const ClaudeModelSettings()
          .withBehind('claude.opus.5.5', ['p3|some-strong-model', 'p1|another-model']);
      final chain = chainWith(prefs);
      // The mapped models answer first, in order...
      expect(chain.map((c) => '${c.provider.id}|${c.model.id}').take(2),
          ['p3|some-strong-model', 'p1|another-model']);
      // ...and the row's own copies stay behind them as a safety net, so a
      // transient outage on every mapped model can never leave the client
      // with "all attempts failed" while the real model would have answered.
      expect(chain.skip(2).map((c) => '${c.provider.id}|${c.model.id}'),
          ['p1|claude.opus.5.5', 'p2|claude.opus.5.5']);
    });

    test('mapping to a model that left the pool falls back to real copies', () {
      final prefs = const ClaudeModelSettings()
          .withBehind('claude.opus.5.5', ['gone|model']);
      final chain = chainWith(prefs);
      expect(chain.map((c) => c.model.id),
          ['claude.opus.5.5', 'claude.opus.5.5']);
    });

    test('not approved without a mapping: the name answers nothing', () {
      final prefs =
          const ClaudeModelSettings().withApproval('claude.opus.5.5', false);
      expect(chainWith(prefs), isEmpty);
    });

    test('a mapping whose model left the pool still answers via real copies',
        () async {
      // The mapped provider/model id no longer exists in the pool (renamed
      // upstream, provider disabled…). The name must still be answered by the
      // row's own copies instead of 404-ing in the client.
      final prefs = const ClaudeModelSettings()
          .withBehind('claude.opus.5.5', ['gone-provider|gone-model', 'p3|some-strong-model']);
      final chain = chainWith(prefs);
      expect(chain.map((c) => '${c.provider.id}|${c.model.id}'),
          [
            'p3|some-strong-model',
            'p1|claude.opus.5.5',
            'p2|claude.opus.5.5',
          ]);
    });

    test('not approved WITH a mapping still routes the mapped chain', () {
      final prefs = const ClaudeModelSettings()
          .withApproval('claude.opus.5.5', false)
          .withBehind('claude.opus.5.5', ['p3|some-strong-model']);
      final chain = chainWith(prefs);
      // The mapping still answers first even though the row is switched off;
      // the real copies trail behind it only as the outage safety net.
      expect(chain.map((c) => '${c.provider.id}|${c.model.id}'),
          [
            'p3|some-strong-model',
            'p1|claude.opus.5.5',
            'p2|claude.opus.5.5',
          ]);
    });

    test('non-Claude models are untouched by the Claude tab', () {
      final prefs = const ClaudeModelSettings()
          .withApproval('claude.opus.5.5', false);
      final chain = chainWith(prefs, requested: 'some-strong-model');
      expect(chain.single.model.id, 'some-strong-model');
    });
  });
}
