import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:wisata/api.dart';
import 'package:wisata/main.dart';

void main() {
  testWidgets('Login renders the FigCraft-inspired sign-in at 320 px', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final client = Api(
      baseUrl: 'http://localhost:8787',
      client: MockClient((_) async => http.Response('{"ok":true}', 200)),
    );
    addTearDown(client.close);
    await tester.pumpWidget(WisataApp(client: client));
    await tester.pumpAndSettle();
    expect(find.text('Masuk ke Wisata'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, 'Masuk'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
