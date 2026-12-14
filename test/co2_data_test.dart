import 'dart:async';
import 'dart:convert';

import 'package:co2app/providers/api_config_provider.dart';
import 'package:co2app/providers/data_provider.dart';
import 'package:co2app/providers/period_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _SwappableClient extends http.BaseClient {
  late http.Client current;
  _SwappableClient(this.current);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      current.send(request);

  @override
  void close() {}
}

Map<String, dynamic> _reading({
  required int co2,
  required double temp,
  required int location,
  required DateTime date,
}) {
  return {
    'created_at': date.toIso8601String(),
    'temp': temp,
    'co2': co2,
    'location_id': location,
  };
}

http.Client _fakeApi({
  List<Map<String, dynamic>> series = const [],
  Map<String, dynamic>? latest,
}) {
  return MockClient((request) async {
    if (request.url.path.contains('search')) {
      return http.Response(jsonEncode(series), 200);
    }
    return http.Response(jsonEncode(latest ?? _reading(
      co2: 600,
      temp: 20,
      location: 1,
      date: DateTime(2024, 1, 1, 12, 0),
    )), 200);
  });
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({
      'wasInit': true,
      'apiUrl': 'http://api.test',
      'apiKey': 'secret',
    });
  });

  test('unconfigured API yields an empty dashboard', () async {
    SharedPreferences.setMockInitialValues({});
    final container = ProviderContainer(
      overrides: [httpClientProvider.overrideWithValue(_fakeApi())],
    );
    addTearDown(container.dispose);

    final dashboard = await container.read(co2DataProvider.future);
    expect(dashboard.series, isEmpty);
  });

  test('fetches the series and latest reading', () async {
    final now = DateTime(2024, 1, 1, 12, 0);
    final container = ProviderContainer(
      overrides: [
        httpClientProvider.overrideWithValue(_fakeApi(
          series: [
            _reading(co2: 600, temp: 20, location: 1, date: now),
            _reading(co2: 700, temp: 21, location: 1,
                date: now.add(const Duration(hours: 1))),
          ],
          latest: _reading(co2: 800, temp: 22, location: 1,
              date: now.add(const Duration(hours: 2))),
        )),
      ],
    );
    addTearDown(container.dispose);

    await container.read(apiConfigNotifierProvider.future);
    final dashboard = await container.read(co2DataProvider.future);
    expect(dashboard.series, hasLength(2));
    expect(dashboard.latest.co2, 800);
  });

  test('refresh refetches the data', () async {
    final now = DateTime(2024, 1, 1, 12, 0);
    final swappable = _SwappableClient(_fakeApi(
        series: [_reading(co2: 600, temp: 20, location: 1, date: now)]));
    final container = ProviderContainer(
      overrides: [
        httpClientProvider.overrideWithValue(swappable),
      ],
    );
    addTearDown(container.dispose);

    await container.read(apiConfigNotifierProvider.future);
    await container.read(co2DataProvider.future);

    swappable.current = _fakeApi(series: [
      _reading(co2: 900, temp: 23, location: 1, date: now),
      _reading(co2: 950, temp: 23, location: 1, date: now),
    ]);
    await container.read(co2DataProvider.notifier).refresh();

    final dashboard = container.read(co2DataProvider).value!;
    expect(dashboard.series, hasLength(2));
    expect(dashboard.series.first.co2, 900);
  });

  test('polling appends the latest reading and keeps the window size',
      () async {
    final now = DateTime(2024, 1, 1, 12, 0);
    final swappable = _SwappableClient(_fakeApi(
      series: [
        _reading(co2: 600, temp: 20, location: 1, date: now),
        _reading(co2: 650, temp: 20, location: 1,
            date: now.add(const Duration(minutes: 30))),
      ],
      latest: _reading(co2: 700, temp: 21, location: 1,
          date: now.add(const Duration(minutes: 60))),
    ));
    final container = ProviderContainer(
      overrides: [
        httpClientProvider.overrideWithValue(swappable),
        pollIntervalProvider.overrideWithValue(
            const Duration(milliseconds: 50)),
      ],
    );
    addTearDown(container.dispose);

    container.listen(co2DataProvider, (_, __) {});
    await container.read(apiConfigNotifierProvider.future);
    await Future<void>.delayed(Duration.zero);
    var dashboard = await container.read(co2DataProvider.future);
    expect(dashboard.series, hasLength(2));

    swappable.current = _fakeApi(
      series: [
        _reading(co2: 600, temp: 20, location: 1, date: now),
        _reading(co2: 650, temp: 20, location: 1,
            date: now.add(const Duration(minutes: 30))),
      ],
      latest: _reading(co2: 750, temp: 21, location: 1,
          date: now.add(const Duration(minutes: 90))),
    );
    await Future<void>.delayed(const Duration(milliseconds: 200));

    dashboard = container.read(co2DataProvider).value!;
    expect(dashboard.series, hasLength(2));
    expect(dashboard.latest.co2, 750);
  });

  test('failed poll keeps the last good data', () async {
    final now = DateTime(2024, 1, 1, 12, 0);
    final swappable = _SwappableClient(_fakeApi(
        series: [_reading(co2: 600, temp: 20, location: 1, date: now)]));
    final container = ProviderContainer(
      overrides: [
        httpClientProvider.overrideWithValue(swappable),
        pollIntervalProvider.overrideWithValue(
            const Duration(milliseconds: 50)),
      ],
    );
    addTearDown(container.dispose);

    container.listen(co2DataProvider, (_, __) {});
    await container.read(apiConfigNotifierProvider.future);
    await Future<void>.delayed(Duration.zero);
    var dashboard = await container.read(co2DataProvider.future);
    expect(dashboard.latest.co2, 600);

    swappable.current = MockClient((_) async => http.Response('boom', 500));
    await Future<void>.delayed(const Duration(milliseconds: 200));

    dashboard = container.read(co2DataProvider).value!;
    expect(dashboard.latest.co2, 600);
  });

  test('period is persisted when changed', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    await container.read(periodNotifierProvider.future);
    expect(container.read(periodNotifierProvider).value!.period, 1);

    await container.read(periodNotifierProvider.notifier).setPeriod(6);
    expect(container.read(periodNotifierProvider).value!.period, 6);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getInt('period'), 6);
  });

  test('polling ignores duplicate or older timestamps', () async {
    final now = DateTime(2024, 1, 1, 12, 0);
    final t1 = now;
    final t2 = now.add(const Duration(minutes: 30));
    final swappable = _SwappableClient(_fakeApi(
      series: [
        _reading(co2: 600, temp: 20, location: 1, date: t1),
        _reading(co2: 650, temp: 20.5, location: 1, date: t2),
      ],
      latest: _reading(co2: 650, temp: 20.5, location: 1, date: t2),
    ));
    final container = ProviderContainer(
      overrides: [
        httpClientProvider.overrideWithValue(swappable),
        pollIntervalProvider
            .overrideWithValue(const Duration(milliseconds: 30)),
      ],
    );
    addTearDown(container.dispose);

    container.listen(co2DataProvider, (_, __) {});
    await container.read(apiConfigNotifierProvider.future);
    await Future<void>.delayed(Duration.zero);
    await container.read(co2DataProvider.future);

    // Let several poll ticks run with the exact same latest timestamp.
    await Future<void>.delayed(const Duration(milliseconds: 120));

    var dashboard = container.read(co2DataProvider).value!;
    expect(dashboard.series.map((r) => r.date), [t1, t2]);

    // An older timestamp from /latest must also be ignored.
    swappable.current = _fakeApi(
      latest: _reading(
        co2: 500,
        temp: 19,
        location: 1,
        date: t1,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));

    dashboard = container.read(co2DataProvider).value!;
    expect(dashboard.series.map((r) => r.date), [t1, t2]);
    expect(dashboard.latest.co2, 650);
  });

  test('stale in-flight poll does not overwrite a completed refresh', () async {
    final now = DateTime(2024, 1, 1, 12, 0);
    final pollStarted = Completer<void>();
    final releasePoll = Completer<void>();
    var latestCalls = 0;

    final swappable = _SwappableClient(_fakeApi(
      series: [
        _reading(co2: 600, temp: 20, location: 1, date: now),
        _reading(
          co2: 650,
          temp: 20,
          location: 1,
          date: now.add(const Duration(minutes: 1)),
        ),
      ],
      latest: _reading(
        co2: 650,
        temp: 20,
        location: 1,
        date: now.add(const Duration(minutes: 1)),
      ),
    ));
    final container = ProviderContainer(
      overrides: [
        httpClientProvider.overrideWithValue(swappable),
        pollIntervalProvider
            .overrideWithValue(const Duration(milliseconds: 40)),
      ],
    );
    addTearDown(container.dispose);

    container.listen(co2DataProvider, (_, __) {});
    await container.read(apiConfigNotifierProvider.future);
    await Future<void>.delayed(Duration.zero);
    await container.read(co2DataProvider.future);

    final refreshedT1 = now.add(const Duration(minutes: 2));
    final refreshedT2 = now.add(const Duration(minutes: 3));
    swappable.current = MockClient((request) async {
      if (request.url.path.contains('search')) {
        return http.Response(
          jsonEncode([
            _reading(co2: 700, temp: 21, location: 1, date: refreshedT1),
            _reading(co2: 720, temp: 21, location: 1, date: refreshedT2),
          ]),
          200,
        );
      }
      latestCalls++;
      if (latestCalls == 1) {
        // First /latest call is from the background poll: hold it open.
        if (!pollStarted.isCompleted) pollStarted.complete();
        await releasePoll.future;
        return http.Response(
          jsonEncode(_reading(
            co2: 660,
            temp: 20,
            location: 1,
            date: now.add(const Duration(minutes: 10)),
          )),
          200,
        );
      }
      // Second /latest call is from refresh().
      return http.Response(
        jsonEncode(_reading(co2: 720, temp: 21, location: 1, date: refreshedT2)),
        200,
      );
    });

    await pollStarted.future;
    await container.read(co2DataProvider.notifier).refresh();
    releasePoll.complete();
    await Future<void>.delayed(const Duration(milliseconds: 20));

    final dashboard = container.read(co2DataProvider).value!;
    expect(dashboard.series.map((r) => r.date), [refreshedT1, refreshedT2]);
    expect(dashboard.latest.co2, 720);
  });

  test('concurrent refresh calls share a single in-flight request', () async {
    final now = DateTime(2024, 1, 1, 12, 0);
    final releaseSearch = Completer<void>();
    var searchCalls = 0;

    final swappable = _SwappableClient(_fakeApi(
      series: [_reading(co2: 600, temp: 20, location: 1, date: now)],
    ));
    final container = ProviderContainer(
      overrides: [
        httpClientProvider.overrideWithValue(swappable),
      ],
    );
    addTearDown(container.dispose);

    container.listen(co2DataProvider, (_, __) {});
    await container.read(apiConfigNotifierProvider.future);
    await Future<void>.delayed(Duration.zero);
    await container.read(co2DataProvider.future);

    swappable.current = MockClient((request) async {
      if (request.url.path.contains('search')) {
        searchCalls++;
        await releaseSearch.future;
        return http.Response(
          jsonEncode([_reading(co2: 800, temp: 22, location: 1, date: now)]),
          200,
        );
      }
      return http.Response(
        jsonEncode(_reading(co2: 800, temp: 22, location: 1, date: now)),
        200,
      );
    });

    final notifier = container.read(co2DataProvider.notifier);
    final first = notifier.refresh();
    final second = notifier.refresh();
    releaseSearch.complete();
    await Future.wait([first, second]);

    expect(searchCalls, 1);
    expect(container.read(co2DataProvider).value!.latest.co2, 800);
  });
}
