import 'dart:async';

import 'package:co2app/models/co2_data.dart';
import 'package:co2app/providers/api_config_provider.dart';
import 'package:co2app/providers/period_provider.dart';
import 'package:co2app/services/co2_api_client.dart';
import 'package:http/http.dart' as http;
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'data_provider.g.dart';

/// Shared HTTP client for the CO2 API. Overridden with a fake in tests.
final httpClientProvider = Provider<http.Client>((ref) => http.Client());

/// How often the latest reading is polled while the dashboard is active.
/// Overridden in tests.
final pollIntervalProvider =
    Provider<Duration>((ref) => const Duration(minutes: 1));

/// The dashboard data: the readings for the selected period plus the most
/// recent reading, kept up to date by a background poll every minute.
@riverpod
class Co2Data extends _$Co2Data {
  Timer? _timer;
  int _generation = 0;
  Future<void>? _refreshing;

  @override
  Future<Co2Dashboard> build() async {
    final generation = ++_generation;
    _cancelTimer();
    _refreshing = null;
    ref.onDispose(() {
      _generation++;
      _cancelTimer();
      _refreshing = null;
    });

    final config = ref.watch(apiConfigNotifierProvider).valueOrNull;
    final period = ref.watch(
      periodNotifierProvider.select(
        (state) => state.value?.period ?? 1,
      ),
    );
    final api = _client(config);
    if (api == null) {
      return Co2Dashboard(series: const [], latest: Co2Reading.placeholder());
    }
    final dashboard = await _fetch(api, period);
    if (generation != _generation) {
      return state.valueOrNull ?? dashboard;
    }
    _startPolling();
    return dashboard;
  }

  /// Re-fetches the series and the latest reading (pull-to-refresh).
  /// Concurrent refresh calls share the same in-flight request.
  /// On failure the last good data is kept and the error is rethrown so
  /// the caller can surface it to the user.
  Future<void> refresh() {
    final existing = _refreshing;
    if (existing != null) {
      return existing;
    }
    final generation = ++_generation;
    late final Future<void> future;
    future = _runRefresh(generation).whenComplete(() {
      if (identical(_refreshing, future)) {
        _refreshing = null;
      }
    });
    _refreshing = future;
    return future;
  }

  Future<void> _runRefresh(int generation) async {
    _cancelTimer();

    final config = ref.read(apiConfigNotifierProvider).valueOrNull;
    final period = ref.read(
      periodNotifierProvider.select((state) => state.value?.period ?? 1),
    );
    final api = _client(config);
    if (api == null) {
      if (generation == _generation) {
        state = AsyncData(
          Co2Dashboard(series: const [], latest: Co2Reading.placeholder()),
        );
      }
      return;
    }
    try {
      final dashboard = await _fetch(api, period);
      if (generation != _generation) return;
      state = AsyncData(dashboard);
      _startPolling();
    } catch (error, stackTrace) {
      if (generation == _generation) {
        _startPolling();
      }
      // Keep the last good data; the caller surfaces the error to the user.
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  Co2ApiClient? _client(ApiConfig? config) {
    if (config == null || !config.isConfigured) {
      return null;
    }
    return Co2ApiClient(
      client: ref.read(httpClientProvider),
      baseUrl: config.apiUrl,
      apiKey: config.apiKey,
    );
  }

  Future<Co2Dashboard> _fetch(Co2ApiClient api, int period) async {
    final series = await api.fetchRange(period);
    final latest = await api.fetchLatest();
    return Co2Dashboard(series: series, latest: latest);
  }

  void _cancelTimer() {
    _timer?.cancel();
    _timer = null;
  }

  void _startPolling() {
    _cancelTimer();
    _timer = Timer.periodic(ref.read(pollIntervalProvider), (_) {
      unawaited(_poll());
    });
  }

  /// Appends the newest reading to the series when its timestamp is newer
  /// than the last point, dropping the oldest one to keep the window size
  /// stable. A failed or stale poll keeps the last good data.
  Future<void> _poll() async {
    final generation = _generation;
    try {
      final config = ref.read(apiConfigNotifierProvider).valueOrNull;
      final api = _client(config);
      if (api == null) return;
      final latest = await api.fetchLatest();
      if (generation != _generation) return;
      final current = state.valueOrNull;
      if (current == null) return;
      final series = current.series;
      if (series.isEmpty) {
        state = AsyncData(Co2Dashboard(series: [latest], latest: latest));
        return;
      }
      final lastDate = series.last.date;
      if (latest.date.isAfter(lastDate)) {
        state = AsyncData(Co2Dashboard(
          series: [...series.skip(1), latest],
          latest: latest,
        ));
      } else if (latest.date.isAtSameMomentAs(lastDate)) {
        if (current.latest.date != latest.date ||
            current.latest.co2 != latest.co2 ||
            current.latest.temp != latest.temp) {
          state = AsyncData(Co2Dashboard(
            series: series,
            latest: latest,
          ));
        }
      }
    } catch (_) {
      // Ignore: the next poll retries and the UI keeps the last good data.
    }
  }
}
