import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:qr_race_gui/api/api_client.dart';
import 'package:qr_race_gui/state/app_state.dart';
import 'package:qr_race_gui/state/relay_slot.dart';
import 'package:qr_race_gui/ui/room_screen.dart';
import 'package:qr_race_gui/ui/theme.dart';

http.Response _json(Map<String, dynamic> body, {int status = 200}) =>
    http.Response(
      jsonEncode(body),
      status,
      headers: {'content-type': 'application/json'},
    );

class _TrackingClient extends http.BaseClient {
  _TrackingClient(this._inner);

  final http.Client _inner;
  bool closed = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      _inner.send(request);

  @override
  void close() {
    closed = true;
    _inner.close();
  }
}

void main() {
  test('relayContent tolerates whitespace around a prefix', () {
    expect(
      relayContent('A:https://example.test/one'),
      'https://example.test/one',
    );
    expect(
      relayContent('A : https://example.test/one'),
      'https://example.test/one',
    );
    expect(relayContent('cam1|  payload  '), 'payload');
    // Plain text, with or without surrounding whitespace, stays intact.
    expect(relayContent('hello'), 'hello');
    expect(relayContent('  hello  '), 'hello');
  });

  test('a failed reconnect leaves the existing session usable', () async {
    final state = AppState();
    final previous = ApiClient(
      baseUrl: 'http://example.test',
      httpClient: MockClient(
        (request) async => _json({
          'session_id': 's-1',
          'user_id': 'u-1',
          'expires_at_ms': 9999999999999,
        }),
      ),
    );
    state.api = previous;
    state.session = const AuthSession(
      sessionId: 's-1',
      userId: 'u-1',
      expiresAtMs: 9999999999999,
    );

    // Port 1 is closed locally: authenticate fails without a real server.
    expect(
      await state.connect(server: 'http://127.0.0.1:1', token: 'bad'),
      isFalse,
    );
    expect(state.api, same(previous));
    expect(state.session?.sessionId, 's-1');
  });

  test('a successful reconnect closes the previous client', () async {
    final state = AppState();
    final oldTransport = _TrackingClient(http.Client());
    final previous = ApiClient(
      baseUrl: 'http://example.test',
      httpClient: oldTransport,
    );
    state.api = previous;
    state.session = const AuthSession(
      sessionId: 's-old',
      userId: 'u-old',
      expiresAtMs: 0,
    );

    final connected = await state.connect(
      server: 'http://example.test',
      token: 't',
      httpClient: MockClient(
        (request) async => _json({
          'session_id': 's-new',
          'user_id': 'u-new',
          'expires_at_ms': 9999999999999,
        }),
      ),
    );
    expect(connected, isTrue);
    expect(
      oldTransport.closed,
      isTrue,
      reason: 'previous client must be closed',
    );
    expect(state.api, isNot(same(previous)));
    expect(state.session?.sessionId, 's-new');
  });

  testWidgets('invite explains a missing fingerprint instead of crashing', (
    tester,
  ) async {
    final state = AppState.demo();
    state.api = ApiClient(
      baseUrl: 'https://127.0.0.1:8443',
      httpClient: MockClient(
        (request) async => _json({'user_id': 'guest', 'token': 'guest-token'}),
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: RoomScreen(state: state, address: '东京A区1B级103房'),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('邀请成员'));
    await tester.pumpAndSettle();

    expect(find.text('当前连接未填写证书指纹，无法生成邀请链接。请返回连接页填写后重试。'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
