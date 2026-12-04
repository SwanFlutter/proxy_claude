import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:proxy_claude/models/settings.dart';
import 'package:proxy_claude/services/connectivity_check.dart';
import 'package:proxy_claude/services/upstream_http.dart';

void main() {
  group('ProxySpec.tryParse', () {
    test('http / https / socks5 with and without credentials', () {
      final a = ProxySpec.tryParse('http://127.0.0.1:10809')!;
      expect(a.isSocks, isFalse);
      expect(a.host, '127.0.0.1');
      expect(a.port, 10809);
      expect(a.username, isNull);

      final b = ProxySpec.tryParse('socks5://user:p%40ss@localhost:1080')!;
      expect(b.isSocks, isTrue);
      expect(b.host, 'localhost');
      expect(b.port, 1080);
      expect(b.username, 'user');
      expect(b.password, 'p@ss');
      expect(b.redacted, 'socks5://localhost:1080',
          reason: 'credentials never appear in logs');

      final c = ProxySpec.tryParse('127.0.0.1:7890')!;
      expect(c.scheme, 'http');
      expect(c.port, 7890);

      expect(ProxySpec.tryParse('https://proxy.example.com:443')!.port, 443);
      expect(ProxySpec.tryParse('socks5://127.0.0.1')!.port, 1080);
    });

    test('rejects empty, scheme-less garbage and unknown schemes', () {
      expect(ProxySpec.tryParse(''), isNull);
      expect(ProxySpec.tryParse('ftp://host:21'), isNull);
      expect(ProxySpec.tryParse('http://'), isNull);
    });
  });

  group('SystemProxy.parseWindowsServer', () {
    test('single address, per-protocol lists, socks without port', () {
      expect(SystemProxy.parseWindowsServer('127.0.0.1:7890')!.port, 7890);
      final perProto =
          SystemProxy.parseWindowsServer('http=10.0.0.1:3128;https=10.0.0.2:3129;socks=10.0.0.3');
      expect(perProto!.scheme, 'http',
          reason: 'https entries are used first and are HTTP CONNECT proxies');
      expect(perProto.host, '10.0.0.2');
      expect(SystemProxy.parseWindowsServer('socks=127.0.0.1:1080')!.isSocks,
          isTrue);
      expect(SystemProxy.parseWindowsServer('socks=127.0.0.1')!.port, 1080);
      expect(SystemProxy.parseWindowsServer(''), isNull);
      expect(SystemProxy.parseWindowsServer('bogus'), isNull);
    });
  });

  group('UpstreamHttp', () {
    test('process environment follows the route', () {
      expect(UpstreamHttp.processEnvironment(UpstreamRoute.direct, ''), isEmpty);
      final http = UpstreamHttp.processEnvironment(
          UpstreamRoute.custom, 'http://127.0.0.1:7890');
      expect(http['HTTPS_PROXY'], 'http://127.0.0.1:7890');
      expect(http['NO_PROXY'], contains('127.0.0.1'));
      final socks = UpstreamHttp.processEnvironment(
          UpstreamRoute.custom, 'socks5://127.0.0.1:1080');
      expect(socks['HTTP_PROXY'], 'socks5://127.0.0.1:1080');
    });

    test('an invalid custom proxy fails loudly instead of going direct',
        () async {
      final client = UpstreamHttp.open(UpstreamRoute.custom, 'not a url');
      await expectLater(
        client.send(http.Request('GET', Uri.parse('https://example.com/'))),
        throwsA(isA<SocketException>()),
      );
    });

    test('direct and custom http proxies produce usable clients', () {
      expect(UpstreamHttp.open(UpstreamRoute.direct, ''), isA<http.Client>());
      expect(UpstreamHttp.open(UpstreamRoute.custom, 'http://127.0.0.1:9'),
          isA<http.Client>());
    });
  });

  group('AppSettings upstream route', () {
    test('defaults to direct and survives a JSON round trip', () {
      const s = AppSettings();
      expect(s.upstreamRoute, UpstreamRoute.direct);
      expect(s.upstreamProxyUrl, '');

      final j = s
          .copyWith(
              upstreamRoute: UpstreamRoute.custom,
              upstreamProxyUrl: 'socks5://127.0.0.1:1080')
          .toJson();
      final back = AppSettings.fromJson(j);
      expect(back.upstreamRoute, UpstreamRoute.custom);
      expect(back.upstreamProxyUrl, 'socks5://127.0.0.1:1080');

      // Settings written by an older build have no route fields at all.
      final old = AppSettings.fromJson({'port': 8080});
      expect(old.upstreamRoute, UpstreamRoute.direct);
    });
  });

  group('ConnectivityCheck', () {
    test('any HTTP answer counts as reachable, exceptions as not', () async {
      final client = MockClient.streaming((req, bodyStream) async {
        if (req.url.host == 'api.groq.com') {
          throw const SocketException('blocked');
        }
        return http.StreamedResponse(
          Stream.value(const []),
          401,
          headers: {'content-type': 'application/json'},
        );
      });
      final results = await ConnectivityCheck.run(client);
      final byLabel = {for (final r in results) r.label: r};
      expect(results.length, ConnectivityCheck.targets.length);
      expect(byLabel['OpenRouter']!.ok, isTrue);
      expect(byLabel['OpenRouter']!.status, 401);
      expect(byLabel['Groq']!.ok, isFalse);
      expect(byLabel['Groq']!.summary, contains('connection failed'));
    });
  });
}
