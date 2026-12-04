import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:socks5_proxy/socks_client.dart';

import '../models/settings.dart';

/// One parsed proxy address.
class ProxySpec {
  /// `http` (also for `https://` — an HTTP CONNECT proxy) or `socks5`.
  final String scheme;
  final String host;
  final int port;
  final String? username;
  final String? password;

  const ProxySpec({
    required this.scheme,
    required this.host,
    required this.port,
    this.username,
    this.password,
  });

  bool get isSocks => scheme == 'socks5';

  /// Credentials left out — for logs.
  String get redacted => '$scheme://$host:$port';

  /// Accepts `http://`, `https://` and `socks5://` URLs with an optional
  /// `user:pass@`; a bare `host:port` means an HTTP proxy. Null when invalid.
  static ProxySpec? tryParse(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty || RegExp(r'\s').hasMatch(trimmed)) return null;
    final s = trimmed.contains('://') ? trimmed : 'http://$trimmed';
    final uri = Uri.tryParse(s);
    if (uri == null || uri.host.isEmpty) return null;
    final scheme = uri.scheme.toLowerCase();
    if (!const ['http', 'https', 'socks', 'socks5'].contains(scheme)) {
      return null;
    }
    final socks = scheme.startsWith('socks');
    final port = uri.hasPort
        ? uri.port
        : switch (scheme) {
            'https' => 443,
            _ when socks => 1080,
            _ => 80,
          };
    final info = uri.userInfo;
    String? user;
    String? pass;
    if (info.contains(':')) {
      final i = info.indexOf(':');
      user = Uri.decodeComponent(info.substring(0, i));
      pass = Uri.decodeComponent(info.substring(i + 1));
    } else if (info.isNotEmpty) {
      user = Uri.decodeComponent(info);
    }
    return ProxySpec(
      scheme: socks ? 'socks5' : 'http',
      host: uri.host,
      port: port,
      username: user,
      password: pass,
    );
  }

  @override
  String toString() => redacted;
}

/// Builds the HTTP client every outbound request of the app goes through.
///
/// The app connects to OpenRouter, Groq, Gemini, … directly by default. Dart's
/// [HttpClient] ignores the proxy configured in Windows (it only reads
/// `HTTP_PROXY` / `HTTPS_PROXY` environment variables), so a VPN tool working
/// in "system proxy" mode unblocks the browser but **not** this app. With
/// [UpstreamRoute.system] the Windows setting is read from the registry and
/// used; with [UpstreamRoute.custom] any HTTP/HTTPS or SOCKS5 proxy works.
class UpstreamHttp {
  const UpstreamHttp._();

  static final Map<String, InternetAddress> _resolved = {};

  /// Resolves a SOCKS host name ahead of time — [ProxySettings] needs an
  /// [InternetAddress], which only accepts numeric addresses.
  static Future<void> preResolve(String proxyUrl) async {
    final spec = ProxySpec.tryParse(proxyUrl);
    if (spec == null || !spec.isSocks || InternetAddress.tryParse(spec.host) != null) {
      return;
    }
    if (_resolved.containsKey(spec.host)) return;
    try {
      final list = await InternetAddress.lookup(spec.host);
      if (list.isNotEmpty) _resolved[spec.host] = list.first;
    } catch (_) {
      // Left unresolved: [open] then fails with a clear message.
    }
  }

  /// Reads whatever the selected route needs before the first request
  /// (Windows proxy settings, SOCKS host resolution).
  static Future<void> prepare(AppSettings s, {void Function(String)? note}) async {
    if (s.upstreamRoute == UpstreamRoute.system) {
      await SystemProxy.refresh(note: note);
    } else if (s.upstreamRoute == UpstreamRoute.custom) {
      await preResolve(s.upstreamProxyUrl);
    }
  }

  /// Opens the client for [route]. Never falls back to a direct connection
  /// silently when a proxy was asked for but cannot be used: that would send
  /// the traffic around the tunnel the user chose. Instead every request fails
  /// with a clear message (and the failover chain reports it).
  static http.Client open(UpstreamRoute route, String proxyUrl) {
    final ProxySpec? spec;
    switch (route) {
      case UpstreamRoute.direct:
        return http.Client();
      case UpstreamRoute.system:
        // "System" with no proxy configured *is* a direct connection.
        spec = SystemProxy.cached;
        if (spec == null) return http.Client();
      case UpstreamRoute.custom:
        spec = ProxySpec.tryParse(proxyUrl);
        if (spec == null) {
          return _FailingClient('Upstream proxy URL is not valid: "$proxyUrl"');
        }
    }
    if (spec.isSocks) {
      final ip = InternetAddress.tryParse(spec.host) ?? _resolved[spec.host];
      if (ip == null) {
        return _FailingClient(
            'SOCKS proxy host "${spec.host}" could not be resolved');
      }
      final io = HttpClient();
      SocksTCPClient.assignToHttpClient(io, [
        ProxySettings(ip, spec.port,
            username: spec.username, password: spec.password),
      ]);
      return IOClient(io);
    }
    final io = HttpClient();
    io.findProxy = (_) => 'PROXY ${spec!.host}:${spec.port}';
    final user = spec.username;
    if (user != null) {
      final pass = spec.password ?? '';
      io.authenticateProxy = (host, port, scheme, realm) async {
        io.addProxyCredentials(host, port, realm ?? '',
            HttpClientBasicCredentials(user, pass));
        return true;
      };
    }
    return IOClient(io);
  }

  /// Environment for child processes that must follow the same route
  /// (cloudflared, Go: honours `HTTPS_PROXY`, also with `socks5://`).
  static Map<String, String> processEnvironment(
      UpstreamRoute route, String proxyUrl) {
    final spec = switch (route) {
      UpstreamRoute.direct => null,
      UpstreamRoute.system => SystemProxy.cached,
      UpstreamRoute.custom => ProxySpec.tryParse(proxyUrl),
    };
    if (spec == null) return const {};
    final value = '${spec.isSocks ? 'socks5' : 'http'}://${spec.host}:${spec.port}';
    return {
      'HTTPS_PROXY': value,
      'HTTP_PROXY': value,
      'https_proxy': value,
      'http_proxy': value,
      'NO_PROXY': 'localhost,127.0.0.1',
      'no_proxy': 'localhost,127.0.0.1',
    };
  }
}

/// A client whose every request fails with [message] — see [UpstreamHttp.open].
class _FailingClient extends http.BaseClient {
  _FailingClient(this.message);

  final String message;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    throw SocketException(message);
  }
}

/// The proxy Windows itself is configured with (Settings → Network & internet
/// → Proxy). Read from the registry because Dart cannot see it otherwise.
class SystemProxy {
  const SystemProxy._();

  static ProxySpec? _cached;

  /// Last proxy read from Windows (null = none / switched off / not read).
  static ProxySpec? get cached => _cached;

  /// Re-reads the Windows settings and caches the result for [UpstreamHttp.open].
  static Future<ProxySpec?> refresh({void Function(String)? note}) async {
    if (!Platform.isWindows) {
      note?.call('System proxy detection is Windows-only — the HTTP_PROXY / '
          'HTTPS_PROXY environment variables are honoured instead.');
      _cached = null;
      return null;
    }
    try {
      final r = await Process.run('reg', [
        'query',
        r'HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings',
      ]).timeout(const Duration(seconds: 5));
      final text = '${r.stdout}';
      final enabled = RegExp(r'ProxyEnable\s+REG_DWORD\s+0x1\b').hasMatch(text);
      final server =
          RegExp(r'ProxyServer\s+REG_SZ\s+(\S+)').firstMatch(text)?.group(1);
      final pac =
          RegExp(r'AutoConfigURL\s+REG_SZ\s+(\S+)').firstMatch(text)?.group(1);
      if (pac != null) {
        note?.call('Windows uses an automatic configuration script ($pac), '
            'which cannot be evaluated here — enter the proxy under '
            '"Custom proxy" instead.');
      }
      if (!enabled) {
        if (server != null) {
          note?.call('Windows has a proxy configured but switched off — '
              'connecting directly.');
        }
        _cached = null;
        return null;
      }
      _cached = server == null ? null : parseWindowsServer(server);
      if (_cached == null) {
        note?.call('Windows proxy setting "$server" was not understood.');
      }
      return _cached;
    } catch (e) {
      note?.call('Could not read the Windows proxy settings: $e');
      return _cached;
    }
  }

  /// Windows accepts `host:port` or `http=h:p;https=h:p;socks=h:p`
  /// (`socks` without a port means 1080). HTTPS first, then HTTP, then SOCKS.
  static ProxySpec? parseWindowsServer(String server) {
    final s = server.trim();
    if (s.isEmpty) return null;
    // Windows requires `host:port` for the single-address form.
    if (!s.contains('=')) {
      return s.contains(':') ? ProxySpec.tryParse('http://$s') : null;
    }
    final entries = <String, String>{};
    for (final part in s.split(';')) {
      final i = part.indexOf('=');
      if (i > 0) entries[part.substring(0, i).trim().toLowerCase()] = part.substring(i + 1).trim();
    }
    for (final key in ['https', 'http', 'socks']) {
      final value = entries[key];
      if (value == null || value.isEmpty) continue;
      final spec = ProxySpec.tryParse('${key == 'socks' ? 'socks5' : 'http'}://$value');
      if (spec != null) return spec;
    }
    return null;
  }
}
