// Copyright 2013 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:js_interop';
import 'dart:ui_web' as ui_web;

import 'package:flutter/material.dart';
import 'package:flutter_web_plugins/flutter_web_plugins.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';
import 'package:web/web.dart' as web;

import 'src/video_player.dart';
import 'src/video_view.dart';
import 'src/video_views.dart';
import 'streaming_options.dart';

export 'src/shaka.dart' show ShakaDrmConfiguration;

/// The web implementation of [VideoPlayerPlatform].
///
/// This class implements the `package:video_player` functionality for the web.
class VideoPlayerPlugin extends VideoPlayerPlatform {
  /// Registers this class as the default instance of [VideoPlayerPlatform].
  static void registerWith(Registrar registrar) {
    VideoPlayerPlatform.instance = VideoPlayerPlugin();
  }

  /// The `<video>` element that plays [playerId], or `null` when there is no
  /// such player.
  ///
  /// For the browser features the platform interface does not cover, such as
  /// Picture-in-Picture. The element exists from the moment the player is
  /// created, even while no `VideoPlayer` widget shows it.
  static web.HTMLVideoElement? videoElementOf(int playerId) {
    final VideoPlayerPlatform platform = VideoPlayerPlatform.instance;
    if (platform is! VideoPlayerPlugin) {
      return null;
    }
    return platform._videoPlayers[playerId]?.videoElement;
  }

  // Map of playerId -> VideoPlayer instances.
  final Map<int, VideoPlayer> _videoPlayers = <int, VideoPlayer>{};

  static int _playerCounter = 1;

  ///
  final _surfaces = <int, _Surface>{};

  ///
  final _reserved = <int, _Surface>{};

  ///
  static VideoPlayerPlugin? get _active {
    final platform = VideoPlayerPlatform.instance;
    return platform is VideoPlayerPlugin ? platform : null;
  }

  /// Only the next controller explicitly referring to this id may claim it.
  static void reserveVideo(int id) {
    final plugin = _active;
    final surface = plugin?._surfaces[id];
    if (surface != null) plugin!._reserved[id] = surface;
  }

  /// Safe after successful transfer and on cancellation.
  static void releaseVideo(int id) {
    final plugin = _active;
    final surface = plugin?._reserved.remove(id);
    if (surface != null && !plugin!._surfaces.containsKey(id)) {
      surface.views.disposeAll();
    }
  }

  ///
  static JSObject? drmSessionOf(int id) =>
      _active?._videoPlayers[id]?.drmSession;

  @override
  Future<void> init() async {
    for (final id in _videoPlayers.keys.toList()) {
      await dispose(id);
    }
    for (final surface in _reserved.values) {
      surface.views.disposeAll();
    }
    _reserved.clear();
  }

  @override
  Future<void> dispose(int playerId) async {
    final player = _videoPlayers.remove(playerId);
    if (player == null) return;
    try {
      await player.dispose(retainViews: true);
    } finally {
      final surface = _surfaces.remove(playerId);
      if (!_reserved.containsKey(playerId)) surface?.views.disposeAll();
    }
  }

  @override
  Future<int> create(DataSource dataSource) {
    return createWithOptions(
      VideoCreationOptions(
        dataSource: dataSource,
        // Web only supports platform views.
        viewType: VideoViewType.platformView,
      ),
    );
  }

  @override
  Future<int> createWithOptions(VideoCreationOptions options) async {
    // Parameter options.viewType is ignored because web only supports platform views.

    final DataSource dataSource = options.dataSource;
    final int playerId = _playerCounter++;

    late String uri;
    switch (dataSource.sourceType) {
      case DataSourceType.network:
        // Do NOT modify the incoming uri, it can be a Blob, and Safari doesn't
        // like blobs that have changed.
        uri = dataSource.uri ?? '';
      case DataSourceType.asset:
        String assetUrl = dataSource.asset!;
        if (dataSource.package != null && dataSource.package!.isNotEmpty) {
          assetUrl = 'packages/${dataSource.package}/$assetUrl';
        }
        assetUrl = ui_web.assetManager.getAssetUrl(assetUrl);
        uri = assetUrl;
      case DataSourceType.file:
        return Future<int>.error(UnimplementedError(
            'web implementation of video_player cannot play local files'));
      case DataSourceType.contentUri:
        return Future<int>.error(UnimplementedError(
            'web implementation of video_player cannot play content uri'));
    }

    final config =
        options is VideoPlayerWebCreationOptions ? options.webOptions : null;
    int? previous;
    if (config is VideoPlayerWebStreamingOptions) {
      config.validate();
      previous = config.previousPlayerId;
    }
    final surface = (!_surfaces.containsKey(previous)
            ? _reserved.remove(previous)
            : null) ??
        _Surface(playerId);
    _surfaces[playerId] = surface;
    _videoPlayers[playerId] = VideoPlayer(
      videoElement: surface.video,
      views: surface.views,
      options: config,
    )..initialize(src: uri);

    return playerId;
  }

  @override
  Future<void> setLooping(int playerId, bool looping) async {
    return _player(playerId).setLooping(looping);
  }

  @override
  Future<void> play(int playerId) async {
    return _player(playerId).play();
  }

  @override
  Future<void> pause(int playerId) async {
    return _player(playerId).pause();
  }

  @override
  Future<void> setVolume(int playerId, double volume) async {
    return _player(playerId).setVolume(volume);
  }

  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async {
    return _player(playerId).setPlaybackSpeed(speed);
  }

  @override
  Future<void> seekTo(int playerId, Duration position) async {
    return _player(playerId).seekTo(position);
  }

  @override
  Future<Duration> getPosition(int playerId) async {
    return _player(playerId).getPosition();
  }

  @override
  Stream<VideoEvent> videoEventsFor(int playerId) {
    return _player(playerId).events;
  }

  @override
  Future<void> setWebOptions(int playerId, VideoPlayerWebOptions options) {
    return _player(playerId).setOptions(options);
  }

  // Retrieves a [VideoPlayer] by its internal `id`.
  // It must have been created earlier from the [create] method.
  VideoPlayer _player(int id) {
    return _videoPlayers[id]!;
  }

  /// The video keeps playing when the view goes, as on the other platforms:
  /// see `VideoViews`.
  @override
  Widget buildView(int playerId) {
    final surface = _surfaces[playerId];
    if (surface == null) return const SizedBox.shrink();
    return VideoView(
      key: ObjectKey(surface),
      viewType: surface.type,
      views: surface.views,
    );
  }

  /// Sets the audio mode to mix with other sources (ignored).
  @override
  Future<void> setMixWithOthers(bool mixWithOthers) => Future<void>.value();
}

/// The registry keeps factories for the tab lifetime, so retain views weakly.
final class _Surface {
  ///
  _Surface(int id) : type = 'videoPlayer-$id' {
    video.id = 'videoElement-$id';
    _register(type, WeakReference(views));
  }

  ///
  final String type;

  ///
  final video = web.HTMLVideoElement()
    ..style.border = 'none'
    ..style.height = '100%'
    ..style.width = '100%';

  ///
  late final views = VideoViews(video);

  ///
  static void _register(String type, WeakReference<VideoViews> reference) {
    ui_web.platformViewRegistry.registerViewFactory(
      type,
      (int id) => reference.target?.create(id) ?? web.HTMLDivElement(),
    );
  }
}
