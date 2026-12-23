import 'package:flutter/foundation.dart';

/// Shared tri-state (+ refreshing/empty) async model for secondary panels so in-flight
/// loads and backend/FFI errors are never disguised as empty data.
@immutable
sealed class AsyncPanelState<T> {
  const AsyncPanelState();

  /// Initial load is in flight with no settled data yet.
  const factory AsyncPanelState.loading() = AsyncPanelLoading<T>;

  /// A reload is in flight while prior settled [data] remains visible.
  const factory AsyncPanelState.refreshing(T data) = AsyncPanelRefreshing<T>;

  /// Settled with non-empty [data].
  const factory AsyncPanelState.ready(T data) = AsyncPanelReady<T>;

  /// Settled with no items to show.
  const factory AsyncPanelState.empty() = AsyncPanelEmpty<T>;

  /// The last fetch threw [error] with an optional localized [message].
  const factory AsyncPanelState.error(Object error, {String? message}) =
      AsyncPanelError<T>;

  bool get isLoading => this is AsyncPanelLoading<T>;
  bool get isRefreshing => this is AsyncPanelRefreshing<T>;
  bool get isBusy => isLoading || isRefreshing;
  bool get hasError => this is AsyncPanelError<T>;

  /// Returns settled or prior data when available, or `null` in loading/empty/error states.
  T? get dataOrNull => switch (this) {
    AsyncPanelReady<T>(:final data) ||
    AsyncPanelRefreshing<T>(:final data) => data,
    _ => null,
  };

  /// Transitions to refreshing when prior data exists, otherwise initial loading.
  AsyncPanelState<T> get busy => switch (dataOrNull) {
    final data? => AsyncPanelState.refreshing(data),
    null => const AsyncPanelState.loading(),
  };
}

/// Initial fetch in flight; panels render calm skeleton rows instead of empty copy.
@immutable
final class AsyncPanelLoading<T> extends AsyncPanelState<T> {
  const AsyncPanelLoading();
  @override
  bool operator ==(Object other) => other is AsyncPanelLoading<T>;
  @override
  int get hashCode => runtimeType.hashCode;
}

/// Reload in flight while prior [data] stays visible behind an indeterminate progress bar.
@immutable
final class AsyncPanelRefreshing<T> extends AsyncPanelState<T> {
  const AsyncPanelRefreshing(this.data);
  final T data;
  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is AsyncPanelRefreshing<T> && other.data == data);
  @override
  int get hashCode => Object.hash(runtimeType, data);
}

/// Settled with populated [data].
@immutable
final class AsyncPanelReady<T> extends AsyncPanelState<T> {
  const AsyncPanelReady(this.data);
  final T data;
  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is AsyncPanelReady<T> && other.data == data);
  @override
  int get hashCode => Object.hash(runtimeType, data);
}

/// Settled with zero items.
@immutable
final class AsyncPanelEmpty<T> extends AsyncPanelState<T> {
  const AsyncPanelEmpty();
  @override
  bool operator ==(Object other) => other is AsyncPanelEmpty<T>;
  @override
  int get hashCode => runtimeType.hashCode;
}

/// Fetch failed with [error]; panels render an inline error state with a Retry action.
@immutable
final class AsyncPanelError<T> extends AsyncPanelState<T> {
  const AsyncPanelError(this.error, {this.message});
  final Object error;
  final String? message;
  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is AsyncPanelError<T> &&
          other.error == error &&
          other.message == message);
  @override
  int get hashCode => Object.hash(runtimeType, error, message);
}

/// Mutable per-panel async load tracker with monotonic sequence guard for stale responses.
class AsyncLoadSlot {
  String threadId = '';
  bool loading = false;
  Object? error;
  int seq = 0;

  int begin() {
    loading = true;
    error = null;
    return ++seq;
  }

  void succeed(String id) {
    threadId = id;
    loading = false;
    error = null;
  }

  void fail(Object e) {
    loading = false;
    error = e;
  }
}
