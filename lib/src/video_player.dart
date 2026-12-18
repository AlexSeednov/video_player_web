// Copyright 2013 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:js_interop';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';
import 'package:web/web.dart' as web;

import '../streaming_options.dart';
import 'duration_utils.dart';
import 'shaka.dart';
import 'pkg_web_tweaks.dart';
import 'video_views.dart';

/// Wraps a [web.HTMLVideoElement] so its API complies with what is expected by the plugin.
class VideoPlayer {
  /// Create a [VideoPlayer] from a [web.HTMLVideoElement] instance.
  VideoPlayer({
    required web.HTMLVideoElement videoElement,
    VideoPlayerWebOptions? options,
    VideoViews? views,
    @visibleForTesting StreamController<VideoEvent>? eventController,
  })  : _videoElement = videoElement,
        _eventController = eventController ?? StreamController<VideoEvent>(),
        _options = options ?? const VideoPlayerWebOptions(),
        views = views ?? VideoViews(videoElement) {
    if (_options case final VideoPlayerWebStreamingOptions options)
      options.validate();
  }

  /// Owned DOM subscriptions must end before disposing the media element.
  final List<StreamSubscription<web.Event>> _subscriptions = [];

  /// Options may change while Shaka is loading.
  VideoPlayerWebOptions _options;

  /// Avoid duplicate buffer events from DOM events, HLS and position polling.
  List<DurationRange>? _lastBufferedRanges;

  final StreamController<VideoEvent> _eventController;
  final web.HTMLVideoElement _videoElement;
  web.EventHandler? _onContextMenu;

  bool _isInitialized = false;
  bool _isBuffering = false;
  bool _isDisposed = false;

  ///
  ShakaPlayer? _shaka;

  ///
  bool _ready = true;

  ///
  bool _failed = false;

  /// The original DRM binding is scoped to this player.
  JSObject? _session;

  /// No access to stale sessions after a critical error.
  JSObject? get drmSession => _failed || _isDisposed ? null : _session;

  /// Returns the [Stream] of [VideoEvent]s from the inner [web.HTMLVideoElement].
  Stream<VideoEvent> get events => _eventController.stream;

  /// The wrapped [web.HTMLVideoElement], handed out by the plugin's
  /// `videoElementOf`.
  web.HTMLVideoElement get videoElement => _videoElement;

  /// The platform views that show [videoElement].
  final VideoViews views;

  /// Initializes the wrapped [web.HTMLVideoElement].
  ///
  /// This method sets the required DOM attributes so videos can [play] programmatically,
  /// and attaches listeners to the internal events from the [web.HTMLVideoElement]
  /// to react to them / expose them through the [VideoPlayer.events] stream.
  ///
  /// The [src] parameter is the URL of the video. It is passed in from the plugin
  /// `create` method so it can be set in the VideoElement *last*. This way, all
  /// the event listeners needed to integrate the videoElement with the plugin
  /// are attached before any events start firing (events start to fire when the
  /// `src` attribute is set).
  ///
  /// The `src` parameter is nullable for testing purposes.
  void initialize({
    String? src,
  }) {
    _videoElement
      ..autoplay = false
      ..controls = false
      ..playsInline = true;

    _ready = src == null;
    _listen(_videoElement.onCanPlay, (event) {
      if (!_ready || _failed) return;
      _onVideoElementInitialization(event);
      setBuffering(false);
      _sendBufferingRangesUpdate();
    });

    _listen(_videoElement.onCanPlayThrough, (_) {
      setBuffering(false);
    });

    _listen(_videoElement.onPlaying, (_) {
      setBuffering(false);
    });

    _listen(_videoElement.onWaiting, (_) {
      setBuffering(true);
      _sendBufferingRangesUpdate();
    });

    // The error event fires when some form of error occurs while attempting to load or perform the media.
    _listen(_videoElement.onError, (_) {
      setBuffering(false);
      // The Event itself (_) doesn't contain info about the actual error.
      // We need to look at the HTMLMediaElement.error.
      // See: https://developer.mozilla.org/en-US/docs/Web/API/HTMLMediaElement/error
      if (_videoElement.error != null) _reportError();
    });

    _listen(_videoElement.onPlay, (_) {
      _eventController.add(VideoEvent(
        eventType: VideoEventType.isPlayingStateUpdate,
        isPlaying: true,
      ));
    });

    _listen(_videoElement.onPause, (_) {
      _eventController.add(VideoEvent(
        eventType: VideoEventType.isPlayingStateUpdate,
        isPlaying: false,
      ));
    });

    _listen(_videoElement.onEnded, (_) {
      setBuffering(false);
      _eventController.add(VideoEvent(eventType: VideoEventType.completed));
    });

    // Report loading and eviction even while paused.
    _listen(
        const web.EventStreamProvider<web.Event>('progress')
            .forTarget(_videoElement),
        (_) => _sendBufferingRangesUpdate());
    _listen(_videoElement.onSeeked, (_) {
      _sendBufferingRangesUpdate();
      if (_videoElement.readyState >= web.HTMLMediaElement.HAVE_FUTURE_DATA) {
        setBuffering(false);
      }
    });
    _applyOptions();

    if (src != null) unawaited(_open(src));
  }

  /// Do not expose canplay until the requested key system is verified.
  Future<void> _open(String src) async {
    try {
      await ensureShaka();
      if (_isDisposed) return;
      final player = _shaka = ShakaPlayer();
      player.addEventListener(
          'error',
          ((ShakaErrorEvent event) {
            if (event.detail?.severity == 2) _reportError();
          }).toJS);
      player.addEventListener('segmentappended',
          ((web.Event _) => _sendBufferingRangesUpdate()).toJS);
      await player.attach(_videoElement).toDart;
      if (_isDisposed) return;
      final options = _options;
      String? mime;
      if (options is VideoPlayerWebStreamingOptions) {
        player.applyBufferPolicy(options);
        mime = options.mimeType;
      }
      player.configure('streaming.preferNativeHls', false.toJS);
      player.configure('streaming.fallbackToNativeHlsOnMseError', false.toJS);
      final drm = options is ShakaDrmConfiguration
          ? options as ShakaDrmConfiguration
          : null;
      _session = drm?.configureDrm(player);
      await player.load(src, null, mime).toDart;
      if (_isDisposed || _failed) return;
      if (drm != null && player.keySystem() != drm.keySystem) {
        _reportError();
        return;
      }
      _ready = true;
      if (_videoElement.readyState >= web.HTMLMediaElement.HAVE_FUTURE_DATA) {
        _onVideoElementInitialization(null);
        setBuffering(false);
        _sendBufferingRangesUpdate();
      }
    } catch (_) {
      _reportError();
    }
  }

  /// A platform error may contain signed URLs. Expose no raw diagnostics.
  void _reportError() {
    if (_isDisposed || _failed) return;
    _failed = true;
    _videoElement.pause();
    setBuffering(false);
    _eventController.addError(PlatformException(
      code: 'VideoError',
      message: 'Shaka playback failed',
    ));
  }

  /// Ignore queued DOM events after the player has been disposed.
  void _listen(Stream<web.Event> stream, void Function(web.Event) listener) {
    _subscriptions.add(stream.listen((event) {
      if (!_isDisposed) listener(event);
    }));
  }

  /// Attempts to play the video.
  ///
  /// If this method is called programmatically (without user interaction), it
  /// might fail unless the video is completely muted (or it has no Audio tracks).
  ///
  /// When called from some user interaction (a tap on a button), the above
  /// limitation should disappear.
  Future<void> play() {
    return _videoElement.play().toDart.catchError((Object e) {
      // play() attempts to begin playback of the media. It returns
      // a Promise which can get rejected in case of failure to begin
      // playback for any reason, such as permission issues.
      // The rejection handler is called with a DOMException.
      // See: https://developer.mozilla.org/en-US/docs/Web/API/HTMLMediaElement/play
      final web.DOMException exception = e as web.DOMException;
      _eventController.addError(PlatformException(
        code: exception.name,
        message: exception.message,
      ));
      return null;
    }, test: (Object e) => e is web.DOMException);
  }

  /// Pauses the video in the current position.
  void pause() {
    _videoElement.pause();
  }

  /// Controls whether the video should start again after it finishes.
  // ignore: use_setters_to_change_properties
  void setLooping(bool value) {
    _videoElement.loop = value;
  }

  /// Sets the volume at which the media will be played.
  ///
  /// Values must fall between 0 and 1, where 0 is muted and 1 is the loudest.
  ///
  /// When volume is set to 0, the `muted` property is also applied to the
  /// [web.HTMLVideoElement]. This is required for auto-play on the web.
  void setVolume(double volume) {
    assert(volume >= 0 && volume <= 1);

    // TODO(ditman): Do we need to expose a "muted" API?
    // https://github.com/flutter/flutter/issues/60721

    // If the volume is set to 0.0, only change muted attribute, but don't adjust the volume.
    _videoElement.muted = volume == 0.0;
    // Set the volume only if it's greater than 0.0.
    if (volume > 0.0) {
      _videoElement.volume = volume;
    }
  }

  /// Sets the playback `speed`.
  ///
  /// A `speed` of 1.0 is "normal speed," values lower than 1.0 make the media
  /// play slower than normal, higher values make it play faster.
  ///
  /// `speed` cannot be negative.
  ///
  /// The audio is muted when the fast forward or slow motion is outside a useful
  /// range (for example, Gecko mutes the sound outside the range 0.25 to 4.0).
  ///
  /// The pitch of the audio is corrected by default.
  void setPlaybackSpeed(double speed) {
    assert(speed > 0);

    _videoElement.playbackRate = speed;
  }

  /// Moves the playback head to a new `position`.
  ///
  /// `position` cannot be negative.
  void seekTo(Duration position) {
    assert(!position.isNegative);

    // Don't seek if video is already at target position.
    //
    // This is needed because the core plugin will pause and seek to the end of
    // the video when it finishes, and that causes an infinite loop of `ended`
    // events on the web.
    //
    // See: https://github.com/flutter/flutter/issues/77674
    if (position == _videoElementCurrentTime) {
      return;
    }

    _videoElement.currentTime = position.inMilliseconds.toDouble() / 1000;
  }

  /// Returns the current playback head position as a [Duration].
  Duration getPosition() {
    _sendBufferingRangesUpdate();
    return _videoElementCurrentTime;
  }

  /// Returns the currentTime of the underlying video element.
  Duration get _videoElementCurrentTime {
    return Duration(milliseconds: (_videoElement.currentTime * 1000).round());
  }

  /// Sets options
  Future<void> setOptions(VideoPlayerWebOptions options) async {
    if (_isDisposed) return;
    if (options is VideoPlayerWebStreamingOptions) options.validate();
    _options = options;
    _applyOptions();
    if (options is VideoPlayerWebStreamingOptions) {
      _shaka?.applyBufferPolicy(options);
    }
  }

  /// Applying options never changes src, detaches MSE, or clears buffered data.
  void _applyOptions() {
    final options = _options;
    // In case this method is called multiple times, reset options.
    _resetOptions();

    if (options.controls.enabled) {
      _videoElement.controls = true;
      final String controlsList = options.controls.controlsList;
      if (controlsList.isNotEmpty) {
        _videoElement.controlsList = controlsList;
      }

      if (!options.controls.allowPictureInPicture) {
        _videoElement.disablePictureInPicture = true;
      }
    }

    if (!options.allowContextMenu) {
      _onContextMenu = ((web.Event event) => event.preventDefault()).toJS;
      _videoElement.addEventListener('contextmenu', _onContextMenu);
    }

    if (!options.allowRemotePlayback) {
      _videoElement.disableRemotePlayback = true;
    }

    if (options.poster != null) {
      _videoElement.poster = options.poster!.toString();
    }
  }

  void _resetOptions() {
    _videoElement.controls = false;
    _videoElement.removeAttribute('controlsList');
    _videoElement.removeAttribute('disablePictureInPicture');
    if (_onContextMenu != null) {
      _videoElement.removeEventListener('contextmenu', _onContextMenu);
      _onContextMenu = null;
    }
    _videoElement.removeAttribute('disableRemotePlayback');
    _videoElement.removeAttribute('poster');
  }

  /// Disposes of the current [web.HTMLVideoElement].
  Future<void> dispose({bool retainViews = false}) async {
    if (_isDisposed) return;
    _isDisposed = true;
    for (final subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    _subscriptions.clear();
    final player = _shaka;
    _shaka = null;
    _session = null;
    try {
      if (player != null) await player.destroy().toDart;
    } finally {
      unawaited(_eventController.close());

      _videoElement.removeAttribute('src');
      if (_onContextMenu != null) {
        _videoElement.removeEventListener('contextmenu', _onContextMenu);
        _onContextMenu = null;
      }
      _videoElement.load();
      if (!retainViews) views.disposeAll();
    }
  }

  // Handler to mark (and broadcast) when this player [_isInitialized].
  //
  // (Used as a JS event handler for "canplay" and "loadedmetadata")
  //
  // This function can be called multiple times by different JS Events, but it'll
  // only broadcast an "initialized" event the first time it's called, and ignore
  // the rest of the calls.
  void _onVideoElementInitialization(Object? _) {
    if (!_isInitialized) {
      _isInitialized = true;
      _sendInitialized();
    }
  }

  // Sends an [VideoEventType.initialized] [VideoEvent] with info about the wrapped video.
  void _sendInitialized() {
    final Duration? duration =
        convertNumVideoDurationToPluginDuration(_videoElement.duration);

    final Size? size = _videoElement.videoHeight.isFinite
        ? Size(
            _videoElement.videoWidth.toDouble(),
            _videoElement.videoHeight.toDouble(),
          )
        : null;

    _eventController.add(
      VideoEvent(
        eventType: VideoEventType.initialized,
        duration: duration,
        size: size,
      ),
    );
  }

  /// Caches the current "buffering" state of the video.
  ///
  /// If the current buffering state is different from the previous one
  /// ([_isBuffering]), this dispatches a [VideoEvent].
  @visibleForTesting
  void setBuffering(bool buffering) {
    if (_isDisposed) return;
    if (_isBuffering != buffering) {
      _isBuffering = buffering;
      _eventController.add(VideoEvent(
        eventType: _isBuffering
            ? VideoEventType.bufferingStart
            : VideoEventType.bufferingEnd,
      ));
    }
  }

  // Broadcasts the [web.HTMLVideoElement.buffered] status through the [events] stream.
  void _sendBufferingRangesUpdate() {
    if (_isDisposed) return;
    final List<DurationRange> ranges = _toDurationRange(_videoElement.buffered);
    if (listEquals(ranges, _lastBufferedRanges)) return;
    _lastBufferedRanges = ranges;
    _eventController.add(VideoEvent(
      buffered: ranges,
      eventType: VideoEventType.bufferingUpdate,
    ));
  }

  // Converts from [html.TimeRanges] to our own List<DurationRange>.
  List<DurationRange> _toDurationRange(web.TimeRanges buffered) {
    final List<DurationRange> durationRange = <DurationRange>[];
    for (int i = 0; i < buffered.length; i++) {
      durationRange.add(DurationRange(
        Duration(milliseconds: (buffered.start(i) * 1000).round()),
        Duration(milliseconds: (buffered.end(i) * 1000).round()),
      ));
    }
    return durationRange;
  }
}
