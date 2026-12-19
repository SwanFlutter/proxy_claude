import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:window_manager/legacy.dart';

import 'app.dart';
import 'models/log_entry.dart';
import 'services/log_service.dart';
import 'services/model_registry.dart';
import 'services/settings_service.dart';
import 'services/tunnel_manager.dart';
import 'services/upstream_http.dart';
import 'state/controllers.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // The legacy bridge is still what the rest of the app drives the window with.
  // ignore: deprecated_member_use
  await windowManager.ensureInitialized();

  final supportDir = await getApplicationSupportDirectory();

  // Load persisted settings + provider configs (+ secrets from secure storage).
  final settingsService = SettingsService();
  await settingsService.load();

  final logs = LogService();
  logs.system('LLM Proxy Hub starting…');

  // Dart never looks at the Windows proxy on its own: read it (and resolve a
  // custom SOCKS host) before anything connects, so "Windows system proxy"
  // works from the very first model sync.
  await UpstreamHttp.prepare(settingsService.appSettings,
      note: (m) => logs.warn(LogCategory.system, m));

  // Restore the persisted routing cache so /v1/models works immediately.
  final registry = ModelRegistry(
    logs,
    cacheDir: p.join(supportDir.path, 'model_cache'),
  );
  await registry.loadCache();
  registry.notifyListeners();

  final tunnelManager = TunnelManager(
    logs,
    downloadDir: p.join(supportDir.path, 'bin'),
    pathOverride: () => settingsService.appSettings.cloudflaredPath,
    // cloudflared download + process follow the same route as the providers.
    httpClientFactory: () => UpstreamHttp.open(
        settingsService.appSettings.upstreamRoute,
        settingsService.appSettings.upstreamProxyUrl),
    processEnvironment: () => UpstreamHttp.processEnvironment(
        settingsService.appSettings.upstreamRoute,
        settingsService.appSettings.upstreamProxyUrl),
  );

  runApp(
    ProviderScope(
      overrides: [
        logServiceProvider.overrideWithValue(logs),
        settingsServiceProvider.overrideWithValue(settingsService),
        registryProvider.overrideWithValue(registry),
        tunnelManagerProvider.overrideWithValue(tunnelManager),
      ],
      child: const ProxyHubApp(),
    ),
  );
}
