import 'package:material_ui/material_ui.dart';

import 'claude_prefs.dart';

enum TunnelMode { token, quick }

/// How the app's own outbound traffic (model lists, chat, health probes,
/// cloudflared download) reaches the providers.
///
/// Dart's HttpClient ignores the proxy configured in Windows — it only reads
/// `HTTP_PROXY` / `HTTPS_PROXY` environment variables. A VPN tool running in
/// "system proxy" mode therefore unblocks the browser but **not** this app,
/// which keeps connecting straight to the provider and fails wherever that
/// route is filtered. `system` reads the Windows setting and uses it.
enum UpstreamRoute {
  direct('Direct connection'),
  system('Windows system proxy'),
  custom('Custom proxy');

  final String label;
  const UpstreamRoute(this.label);
}

extension TunnelModeX on TunnelMode {
  String get label => switch (this) {
        TunnelMode.token => 'Tunnel Token (Cloudflare-managed)',
        TunnelMode.quick => 'Quick Tunnel (trycloudflare.com, no account)',
      };
}

/// Sync interval presets offered in the UI (minutes). `daily` is what the
/// "check once a day for new models" requirement maps to; shorter intervals
/// simply find new free models sooner.
class SyncInterval {
  const SyncInterval._();

  static const int daily = 24 * 60;

  static const List<({int minutes, String label})> presets = [
    (minutes: 15, label: 'Every 15 min'),
    (minutes: 30, label: 'Every 30 min'),
    (minutes: 60, label: 'Hourly'),
    (minutes: 360, label: 'Every 6 hours'),
    (minutes: 720, label: 'Every 12 hours'),
    (minutes: daily, label: 'Daily'),
  ];

  static String describe(int minutes) {
    for (final p in presets) {
      if (p.minutes == minutes) return p.label;
    }
    if (minutes % 60 == 0) return 'Every ${minutes ~/ 60} hours';
    return 'Every $minutes min';
  }
}

/// Non-secret application settings, persisted to SharedPreferences as JSON.
/// Secrets (provider API keys, tunnel token, local proxy key) live in
/// flutter_secure_storage — see [SettingsService].
class AppSettings {
  final int port;
  final bool bindLan;
  final bool requireAuth;
  final bool autoSync;
  final int syncIntervalMinutes;
  final int upstreamTimeoutSeconds;
  final String? defaultModel;
  final bool showFreeOnly;

  /// Serve the virtual `auto` model (smart routing over every provider).
  final bool exposeAutoModel;

  /// Hide upstream model ids from `/v1/models`: clients then only ever see
  /// `auto`, so nothing has to be selected in the client at all.
  final bool autoModelOnly;

  /// Let `auto` inspect the request and start small for trivial/simple tasks
  /// instead of always using the strongest model first.
  ///
  /// **Off by default**: `auto` then always offers the newest / strongest
  /// models first and only walks down to weaker ones on failure.
  final bool smartTaskRouting;

  /// Automatically **retire** models that stop working for free:
  ///  * a real request (or the daily health probe) answers "payment
  ///    required", "no longer free", "model deprecated / not found" → the
  ///    model leaves the pool (`/v1/models`, routing, Models page) until it
  ///    is restored or has been gone for a day and gets re-checked;
  ///  * rate limits / timeouts / 5xx only cool a model down for a few minutes.
  final bool autoRetireBroken;

  /// Connect the Cloudflare tunnel right after the proxy starts at launch
  /// (quick tunnels get a fresh `https://*.trycloudflare.com` host each time;
  /// Claude Code's settings.json is kept in sync by `claudeCodeKeepInSync`).
  final bool startTunnelOnLaunch;

  final ThemeMode themeMode;
  final bool startProxyOnLaunch;
  final bool minimizeToTray;
  final TunnelMode tunnelMode;
  final String publicHostname;
  final String cloudflaredPath;

  // ── Upstream connection ───────────────────────────────────────────────────
  /// Where the app's own requests to the providers go through.
  final UpstreamRoute upstreamRoute;

  /// Only for [UpstreamRoute.custom]: `http://host:port`,
  /// `http://user:pass@host:port` or `socks5://host:port`.
  final String upstreamProxyUrl;

  // ── Claude Code integration ────────────────────────────────────────────────
  /// Write the tunnel's public URL into Claude Code's settings.json instead of
  /// `http://127.0.0.1:<port>`.
  final bool claudeCodeUseTunnel;

  /// Rewrite Claude Code's settings.json whenever the URL or key changes
  /// (a quick tunnel gets a new `trycloudflare.com` host on every start).
  final bool claudeCodeKeepInSync;

  /// Use the virtual `auto` models (`auto`, `auto:strong`, `auto:fast`) instead
  /// of concrete upstream model ids.
  final bool claudeCodeAutoModels;

  /// Empty = `%USERPROFILE%\.claude\settings.json`.
  final String claudeCodePath;

  // ── Claude models tab ──────────────────────────────────────────────────────
  /// Approval + "what answers behind this name" per Claude model.
  final ClaudeModelSettings claudeModels;

  const AppSettings({
    this.port = 8080,
    this.bindLan = false,
    this.requireAuth = true,
    this.autoSync = true,
    this.syncIntervalMinutes = 30,
    this.upstreamTimeoutSeconds = 90,
    this.defaultModel,
    this.showFreeOnly = true,
    this.exposeAutoModel = true,
    this.autoModelOnly = false,
    this.smartTaskRouting = false,
    this.autoRetireBroken = true,
    this.startTunnelOnLaunch = false,
    this.themeMode = ThemeMode.system,
    this.startProxyOnLaunch = true,
    this.minimizeToTray = true,
    this.tunnelMode = TunnelMode.quick,
    this.publicHostname = '',
    this.cloudflaredPath = '',
    this.claudeCodeUseTunnel = false,
    this.claudeCodeKeepInSync = true,
    this.claudeCodeAutoModels = true,
    this.claudeCodePath = '',
    this.claudeModels = const ClaudeModelSettings(),
    this.upstreamRoute = UpstreamRoute.direct,
    this.upstreamProxyUrl = '',
  });

  /// Bumped whenever a default changes meaning so that settings saved by an
  /// older build can be migrated instead of silently keeping the old default.
  static const int schema = 2;

  factory AppSettings.defaults() => const AppSettings();

  AppSettings copyWith({
    int? port,
    bool? bindLan,
    bool? requireAuth,
    bool? autoSync,
    int? syncIntervalMinutes,
    int? upstreamTimeoutSeconds,
    Object? defaultModel = _sentinel,
    bool? showFreeOnly,
    bool? exposeAutoModel,
    bool? autoModelOnly,
    bool? smartTaskRouting,
    bool? autoRetireBroken,
    bool? startTunnelOnLaunch,
    ThemeMode? themeMode,
    bool? startProxyOnLaunch,
    bool? minimizeToTray,
    TunnelMode? tunnelMode,
    String? publicHostname,
    String? cloudflaredPath,
    bool? claudeCodeUseTunnel,
    bool? claudeCodeKeepInSync,
    bool? claudeCodeAutoModels,
    String? claudeCodePath,
    ClaudeModelSettings? claudeModels,
    UpstreamRoute? upstreamRoute,
    String? upstreamProxyUrl,
  }) =>
      AppSettings(
        port: port ?? this.port,
        bindLan: bindLan ?? this.bindLan,
        requireAuth: requireAuth ?? this.requireAuth,
        autoSync: autoSync ?? this.autoSync,
        syncIntervalMinutes: syncIntervalMinutes ?? this.syncIntervalMinutes,
        upstreamTimeoutSeconds:
            upstreamTimeoutSeconds ?? this.upstreamTimeoutSeconds,
        defaultModel: defaultModel == _sentinel
            ? this.defaultModel
            : defaultModel as String?,
        showFreeOnly: showFreeOnly ?? this.showFreeOnly,
        exposeAutoModel: exposeAutoModel ?? this.exposeAutoModel,
        autoModelOnly: autoModelOnly ?? this.autoModelOnly,
        smartTaskRouting: smartTaskRouting ?? this.smartTaskRouting,
        autoRetireBroken: autoRetireBroken ?? this.autoRetireBroken,
        startTunnelOnLaunch: startTunnelOnLaunch ?? this.startTunnelOnLaunch,
        themeMode: themeMode ?? this.themeMode,
        startProxyOnLaunch: startProxyOnLaunch ?? this.startProxyOnLaunch,
        minimizeToTray: minimizeToTray ?? this.minimizeToTray,
        tunnelMode: tunnelMode ?? this.tunnelMode,
        publicHostname: publicHostname ?? this.publicHostname,
        cloudflaredPath: cloudflaredPath ?? this.cloudflaredPath,
        claudeCodeUseTunnel: claudeCodeUseTunnel ?? this.claudeCodeUseTunnel,
        claudeCodeKeepInSync: claudeCodeKeepInSync ?? this.claudeCodeKeepInSync,
        claudeCodeAutoModels:
            claudeCodeAutoModels ?? this.claudeCodeAutoModels,
        claudeCodePath: claudeCodePath ?? this.claudeCodePath,
        claudeModels: claudeModels ?? this.claudeModels,
        upstreamRoute: upstreamRoute ?? this.upstreamRoute,
        upstreamProxyUrl: upstreamProxyUrl ?? this.upstreamProxyUrl,
      );

  Map<String, dynamic> toJson() => {
        'schema': schema,
        'port': port,
        'bindLan': bindLan,
        'requireAuth': requireAuth,
        'autoSync': autoSync,
        'syncIntervalMinutes': syncIntervalMinutes,
        'upstreamTimeoutSeconds': upstreamTimeoutSeconds,
        'defaultModel': defaultModel,
        'showFreeOnly': showFreeOnly,
        'exposeAutoModel': exposeAutoModel,
        'autoModelOnly': autoModelOnly,
        'smartTaskRouting': smartTaskRouting,
        'autoRetireBroken': autoRetireBroken,
        'startTunnelOnLaunch': startTunnelOnLaunch,
        'themeMode': themeMode.index,
        'startProxyOnLaunch': startProxyOnLaunch,
        'minimizeToTray': minimizeToTray,
        'tunnelMode': tunnelMode.index,
        'publicHostname': publicHostname,
        'cloudflaredPath': cloudflaredPath,
        'claudeCodeUseTunnel': claudeCodeUseTunnel,
        'claudeCodeKeepInSync': claudeCodeKeepInSync,
        'claudeCodeAutoModels': claudeCodeAutoModels,
        'claudeCodePath': claudeCodePath,
        'claudeModels': claudeModels.toJson(),
        'upstreamRoute': upstreamRoute.index,
        'upstreamProxyUrl': upstreamProxyUrl,
      };

  factory AppSettings.fromJson(Map<String, dynamic> j) {
    // Schema 1 saved `smartTaskRouting: true` because that *was* the default,
    // not because the user chose it. Schema 2 makes "strongest first" the
    // default, so a schema-1 record is migrated to the new default; anyone
    // who really wants task-based routing flips the switch back on.
    final savedSchema = (j['schema'] as num?)?.toInt() ?? 1;
    final smartRouting = savedSchema >= 2
        ? (j['smartTaskRouting'] ?? false) as bool
        : false;
    return AppSettings(
      port: (j['port'] as num?)?.toInt() ?? 8080,
      bindLan: (j['bindLan'] ?? false) as bool,
      requireAuth: (j['requireAuth'] ?? true) as bool,
      autoSync: (j['autoSync'] ?? true) as bool,
      syncIntervalMinutes: (j['syncIntervalMinutes'] as num?)?.toInt() ?? 30,
      upstreamTimeoutSeconds:
          (j['upstreamTimeoutSeconds'] as num?)?.toInt() ?? 90,
      defaultModel: j['defaultModel'] as String?,
      showFreeOnly: (j['showFreeOnly'] ?? true) as bool,
      exposeAutoModel: (j['exposeAutoModel'] ?? true) as bool,
      autoModelOnly: (j['autoModelOnly'] ?? false) as bool,
      smartTaskRouting: smartRouting,
      autoRetireBroken: (j['autoRetireBroken'] ?? true) as bool,
      startTunnelOnLaunch: (j['startTunnelOnLaunch'] ?? false) as bool,
      themeMode:
          ThemeMode.values[((j['themeMode'] as num?)?.toInt() ?? 0).clamp(0, 2)],
      startProxyOnLaunch: (j['startProxyOnLaunch'] ?? true) as bool,
      minimizeToTray: (j['minimizeToTray'] ?? true) as bool,
      tunnelMode: TunnelMode
          .values[((j['tunnelMode'] as num?)?.toInt() ?? 1).clamp(0, 1)],
      publicHostname: (j['publicHostname'] ?? '') as String,
      cloudflaredPath: (j['cloudflaredPath'] ?? '') as String,
      claudeCodeUseTunnel: (j['claudeCodeUseTunnel'] ?? false) as bool,
      claudeCodeKeepInSync: (j['claudeCodeKeepInSync'] ?? true) as bool,
      claudeCodeAutoModels: (j['claudeCodeAutoModels'] ?? true) as bool,
      claudeCodePath: (j['claudeCodePath'] ?? '') as String,
      claudeModels: j['claudeModels'] is Map
          ? ClaudeModelSettings.fromJson(
              (j['claudeModels'] as Map).cast<String, dynamic>())
          : const ClaudeModelSettings(),
      upstreamRoute: UpstreamRoute
          .values[((j['upstreamRoute'] as num?)?.toInt() ?? 0).clamp(0, 2)],
      upstreamProxyUrl: (j['upstreamProxyUrl'] ?? '') as String,
    );
  }
}

const _sentinel = Object();
