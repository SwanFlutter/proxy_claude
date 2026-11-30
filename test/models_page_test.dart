import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:proxy_claude/models/model_info.dart';
import 'package:proxy_claude/models/provider_config.dart';
import 'package:proxy_claude/models/settings.dart';
import 'package:proxy_claude/services/log_service.dart';
import 'package:proxy_claude/services/model_registry.dart';
import 'package:proxy_claude/services/settings_service.dart';
import 'package:proxy_claude/state/controllers.dart';
import 'package:proxy_claude/ui/pages/models_page.dart';

class _StubSettingsNotifier extends SettingsNotifier {
  @override
  AppSettings build() => const AppSettings();
}

class _StubSyncNotifier extends SyncController {
  @override
  SyncState build() => const SyncState.initial();
}

class _StubProvidersNotifier extends ProvidersNotifier {
  @override
  List<ProviderConfig> build() => const [];
}

Widget _makePage({required ModelRegistry registry, List<ModelInfo> models = const []}) =>
    ProviderScope(
  overrides: [
    settingsServiceProvider.overrideWithValue(SettingsService()),
    settingsNotifierProvider.overrideWith(_StubSettingsNotifier.new),
    syncControllerProvider.overrideWith(_StubSyncNotifier.new),
    providersProvider.overrideWith(_StubProvidersNotifier.new),
    registryProvider.overrideWithValue(registry),
    modelsStreamProvider.overrideWith((ref) => Stream.value(models)),
  ],
  child: const MaterialApp(home: Scaffold(body: ModelsPage())),
);

void main() {
  testWidgets('model filter toolbar wraps on narrow screens without overflow', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 760);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final registry = ModelRegistry(LogService(), cacheDir: Directory.systemTemp.path);
    await tester.pumpWidget(_makePage(registry: registry));
    await tester.pumpAndSettle();

    final providerDropdown = find.byType(DropdownButtonFormField<String?>);
    expect(providerDropdown, findsOneWidget);
    expect(tester.getRect(providerDropdown).right, lessThanOrEqualTo(320));
    expect(find.text('Show Free Only'), findsOneWidget);
    expect(find.byTooltip('Sync now'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('retired models are listed and can be restored', (tester) async {
    final tmp = Directory.systemTemp.createTempSync('models_page_test');
    addTearDown(() async {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      tmp.deleteSync(recursive: true);
    });
    final registry = ModelRegistry(LogService(), cacheDir: tmp.path);
    registry.replaceProviderModels('p1', [
      ModelInfo(
        id: 'dead:free',
        providerId: 'p1',
        providerName: 'P1',
        isFree: true,
        lastSeen: DateTime(2026, 1, 1),
      ),
    ]);
    registry.retire('p1', 'dead:free', 'HTTP 404 — discontinued', persist: false);

    await tester.pumpWidget(_makePage(registry: registry));
    await tester.pumpAndSettle();

    expect(find.textContaining('Retired models (1)'), findsOneWidget);
    expect(find.text('dead:free'), findsNothing, reason: 'collapsed by default');

    await tester.tap(find.textContaining('Retired models (1)'));
    await tester.pumpAndSettle();
    expect(find.text('dead:free'), findsOneWidget);
    expect(find.textContaining('HTTP 404 — discontinued'), findsOneWidget);

    await tester.tap(find.byTooltip('Restore'));
    await tester.pumpAndSettle();
    // The page itself rebuilds through the registry stream in the real app;
    // here that stream is overridden, so only the registry is asserted.
    expect(registry.retiredCount, 0);
    expect(registry.isRetired('p1', 'dead:free'), isFalse);
  });
}
