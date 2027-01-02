import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:wisata/api.dart';
import 'package:wisata/owner.dart';

void main() {
  testWidgets(
    'CCTV memakai empat kartu deteksi yang sama untuk semua platform',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final api = Api(
        baseUrl: 'https://nusabiz.web.id',
        client: MockClient(
          (_) async => http.Response(
            jsonEncode({
              'from': '2027-01-02',
              'to': '2027-01-02',
              'sources': [],
              'cameras': [],
              'alerts': [],
              'streams': [],
              'testRuns': [],
              'testScenarios': [],
              'totals': {
                'peopleDetected': 12,
                'vehiclesDetected': 4,
                'uniquePeopleEstimate': 10,
                'peopleInsideEstimate': 7,
              },
              'trend': [],
            }),
            200,
          ),
        ),
      );
      addTearDown(api.close);

      await tester.pumpWidget(MaterialApp(home: CameraOverview(api)));
      await tester.pump();
      await tester.pump();

      expect(find.text('Orang terdeteksi'), findsOneWidget);
      expect(find.text('Kendaraan terdeteksi'), findsOneWidget);
      expect(find.text('Pengunjung unik (perkiraan)'), findsOneWidget);
      expect(find.text('Masih di dalam (perkiraan)'), findsOneWidget);
      expect(find.text('Tiket masuk lunas'), findsNothing);
      expect(find.text('Parkir lunas'), findsNothing);
      expect(find.text('Pendapatan'), findsNothing);
      expect(find.text('12'), findsOneWidget);
      expect(find.text('4'), findsOneWidget);
      expect(find.text('10'), findsOneWidget);
      expect(find.text('7'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
