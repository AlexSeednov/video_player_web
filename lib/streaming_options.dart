import 'package:video_player_platform_interface/video_player_platform_interface.dart';

/// Streaming options applied to Shaka before the first request.
class VideoPlayerWebStreamingOptions extends VideoPlayerWebOptions {
  /// Durations are media time, independent of playback speed. A complete
  /// segment may cross a threshold.
  const VideoPlayerWebStreamingOptions({
    this.maxForwardBufferDuration = const Duration(minutes: 10),
    this.backBufferDuration,
    this.previousPlayerId,
    this.mimeType,
    super.controls,
    super.allowContextMenu,
    super.allowRemotePlayback,
    super.poster,
  });

  /// Buffering goal ahead of the playhead.
  final Duration maxForwardBufferDuration;

  /// Played media to retain. Null preserves the engine default.
  final Duration? backBufferDuration;

  /// A previously reserved surface to reuse, for example during PiP.
  final int? previousPlayerId;

  /// Source type when the URL has no extension.
  final String? mimeType;

  /// Reject invalid policies before loading or changing an active source.
  void validate() {
    if (maxForwardBufferDuration <= Duration.zero) {
      throw ArgumentError.value(maxForwardBufferDuration,
          'maxForwardBufferDuration', 'Must be positive');
    }
    if (backBufferDuration != null && backBufferDuration! < Duration.zero) {
      throw ArgumentError.value(
          backBufferDuration, 'backBufferDuration', 'Must not be negative');
    }
  }
}

/// Carries web options into creation, before the first streaming fragment is loaded.
/// Other platform implementations continue to use [VideoCreationOptions].
final class VideoPlayerWebCreationOptions extends VideoCreationOptions {
  /// Creates a web player with its initial options already available.
  const VideoPlayerWebCreationOptions({
    required super.dataSource,
    required super.viewType,
    this.webOptions,
  });

  /// The initial native-control and streaming configuration.
  final VideoPlayerWebOptions? webOptions;
}
