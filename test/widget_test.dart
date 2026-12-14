import 'dart:async';
import 'dart:convert';

import 'package:co2app/main.dart';
import 'package:co2app/providers/data_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

http.Client _fakeApi() {
  return MockClient((request) async {
    if (request.url.path.contains('search')) {
      return http.Response('[]', 200);
    }
    return http.Response(
      '''{
        "created_at": "2024-01-01T12:00:00.000",
        "temp": 20,
        "co2": 600,
        "location_id": 1
      }''',
      200,
    );
  });
}

void main() {
  testWidgets('shows the setup screen when the API is not configured',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});

    await tester.pumpWidget(const ProviderScope(child: Co2App()));
    await tester.pumpAndSettle();

    expect(find.text('Please enter your API URL and key'), findsOneWidget);
    expect(find.text('API URL'), findsOneWidget);
    expect(find.text('API key'), findsOneWidget);
  });

  testWidgets('shows the dashboard when the API is configured',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({
      'wasInit': true,
      'apiUrl': 'http://api.test',
      'apiKey': 'secret',
    });

    await tester.pumpWidget(
      ProviderScope(
        overrides: [httpClientProvider.overrideWithValue(_fakeApi())],
        child: const Co2App(),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('CO2Monitor'), findsOneWidget);
  });

  testWidgets('refresh disables the button while loading and updates charts',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({
      'wasInit': true,
      'apiUrl': 'http://api.test',
      'apiKey': 'secret',
    });

    final releaseRefresh = Completer<void>();
    var searchCalls = 0;

    List<Map<String, dynamic>> makeSeries(int startHour, int count) {
      final base = DateTime(2024, 1, 1, startHour, 0);
      return [
        for (var i = 0; i < count; i++)
          {
            'created_at':
                base.add(Duration(minutes: i)).toIso8601String(),
            'temp': 20.0 + (i % 3),
            'co2': 600 + i * 5,
            'location_id': 1,
          },
      ];
    }

    final client = MockClient((request) async {
      if (request.url.path.contains('search')) {
        searchCalls++;
        if (searchCalls == 1) {
          return http.Response(jsonEncode(makeSeries(10, 15)), 200);
        }
        await releaseRefresh.future;
        return http.Response(jsonEncode(makeSeries(14, 25)), 200);
      }
      final latestTime = searchCalls <= 1
          ? DateTime(2024, 1, 1, 10, 14)
          : DateTime(2024, 1, 1, 14, 24);
      return http.Response(
        jsonEncode({
          'created_at': latestTime.toIso8601String(),
          'temp': 21.5,
          'co2': searchCalls <= 1 ? 670 : 720,
          'location_id': 1,
        }),
        200,
      );
    });

    await tester.pumpWidget(
      ProviderScope(
        overrides: [httpClientProvider.overrideWithValue(client)],
        child: const Co2App(),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('10:00'), findsWidgets);

    final refreshFinder = find.widgetWithIcon(IconButton, Icons.refresh);
    await tester.tap(refreshFinder);
    await tester.pump();

    expect(tester.widget<IconButton>(refreshFinder).onPressed, isNull);

    releaseRefresh.complete();
    await tester.pumpAndSettle();

    expect(tester.widget<IconButton>(refreshFinder).onPressed, isNotNull);
    expect(find.text('14:00'), findsWidgets);
    expect(find.text('10:00'), findsNothing);
    expect(searchCalls, 2);
  });
}
