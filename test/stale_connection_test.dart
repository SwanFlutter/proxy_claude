import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import 'package:proxy_claude/models/provider_config.dart';
import 'package:proxy_claude/services/upstream_client.dart';

ProviderConfig _gateway(int port) => ProviderConfig(
      id: 'bansos',
      name: 'Bansos',
      preset: ProviderPreset.custom,
      baseUrl: 'http://127.0.0.1:$port/v1',
      modelsPath: '/models',
      chatPath: '/chat/completions',
      enabled: true,
      assumeAllFree: false,
      apiKey: 'test-key',
    );

void main() {
  test('isStaleConnection only matches socket-reuse failures', () {
    expect(
      UpstreamClient.isStaleConnection(http.ClientException(
          'Connection closed before full header was received')),
      isTrue,
    );
    expect(
      UpstreamClient.isStaleConnection(
          const SocketException('connection refused')),
      isFalse,
    );
    expect(
      UpstreamClient.isStaleConnection(
          TimeoutException('too slow', const Duration(seconds: 1))),
      isFalse,
    );
  });

  test('a socket dropped before the headers is retried on a fresh connection',
      () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    var hits = 0;
    const reply = '{"id":"ok","choices":[]}';
    server.listen((socket) {
      var answered = false;
      socket.listen((data) async {
        if (answered) return;
        answered = true;
        hits++;
        if (hits == 1) {
          // The gateway closed an idle keep-alive socket: no status line at all.
          socket.destroy();
          return;
        }
        final body = utf8.encode(reply);
        socket.write('HTTP/1.1 200 OK\r\n'
            'Content-Type: application/json\r\n'
            'Content-Length: ${body.length}\r\n'
            'Connection: close\r\n\r\n');
        socket.add(body);
        await socket.flush();
        socket.close();
      });
    });

    final upstream = UpstreamClient(http.Client());
    addTearDown(upstream.dispose);
    final resp = await upstream.sendChat(
      _gateway(server.port),
      'claude-fable-5.2',
      {
        'model': 'claude-fable-5.2',
        'stream': false,
        'messages': [
          {'role': 'user', 'content': 'hi'}
        ],
      },
      timeout: const Duration(seconds: 5),
    );

    expect(resp.statusCode, 200);
    expect(hits, 2, reason: 'the same model is retried, not another one');
    expect(jsonDecode(await resp.stream.bytesToString())['id'], 'ok');
  });

  test('a gateway that stalls and then drops the connection is not retried',
      () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    var hits = 0;
    server.listen((socket) {
      var answered = false;
      socket.listen((data) async {
        if (answered) return;
        answered = true;
        hits++;
        await Future<void>.delayed(
            const Duration(milliseconds: UpstreamClient.staleRetryMaxLatencyMs + 300));
        socket.destroy();
      });
    });

    final upstream = UpstreamClient(http.Client());
    addTearDown(upstream.dispose);
    await expectLater(
      upstream.sendChat(
        _gateway(server.port),
        'claude-fable-5.2',
        {
          'model': 'claude-fable-5.2',
          'stream': true,
          'messages': [
            {'role': 'user', 'content': 'hi'}
          ],
        },
        timeout: const Duration(seconds: 10),
      ),
      throwsA(isA<http.ClientException>()),
    );
    expect(hits, 1,
        reason: 'a busy upstream must fail over at once, not burn three timeouts');
  });
}
