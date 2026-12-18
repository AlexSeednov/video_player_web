@TestOn('browser')
library;

import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player_web/src/shaka.dart';
import 'package:video_player_web/src/video_player.dart';
import 'package:video_player_web/streaming_options.dart';
import 'package:web/web.dart' as web;

///
void main() {
  final script = web.HTMLScriptElement()
    ..text = '''
    window.shaka = {polyfill: {installAll(){}}, Player: class extends EventTarget {
      constructor() { super(); window.engine = this; this.loads = 0; }
      async attach(video) { this.video = video; }
      configure(key, value) { this[key] = value; return true; }
      async load(url, time, mime) { this.url = url; this.mime = mime; this.loads++; }
      keySystem() { return ""; }
      async destroy() { this.destroyed = true; }
    }};
  ''';
  setUpAll(() => web.document.head!.append(script));
  tearDownAll(() => script.remove());

  test('a clear stream cannot initialize when the caller requested DRM',
      () async {
    final video = web.HTMLVideoElement();
    final player =
        VideoPlayer(videoElement: video, options: const _Protected());
    final failure =
        expectLater(player.events, emitsError(isA<PlatformException>()));
    player.initialize(src: 'https://example.invalid/clear.m3u8');
    await failure;
    expect(video.paused, isTrue);
    await player.dispose();
  });

  for (final mime in ['application/x-mpegurl', 'video/mp4', 'audio/mp4']) {
    test('Shaka loads $mime once and updates buffering in place', () async {
      final video = web.HTMLVideoElement();
      final player = VideoPlayer(
          videoElement: video,
          options: VideoPlayerWebStreamingOptions(
            mimeType: mime,
            maxForwardBufferDuration: const Duration(seconds: 120),
            backBufferDuration: const Duration(seconds: 30),
          ));
      player.initialize(src: 'https://example.invalid/play');
      await pumpEventQueue();
      final js = web.window.getProperty<JSObject>('engine'.toJS);
      Object? value(String key) => js.getProperty<JSAny?>(key.toJS)?.dartify();
      expect(value('mime'), mime);
      expect(value('streaming.bufferingGoal'), 120);
      expect(value('streaming.bufferBehind'), 30);
      await player.setOptions(const VideoPlayerWebStreamingOptions(
          maxForwardBufferDuration: Duration(seconds: 60)));
      expect(value('streaming.bufferingGoal'), 60);
      expect(value('loads'), 1);
      expect(video.hasAttribute('src'), isFalse);
      await player.dispose();
      expect(value('destroyed'), isTrue);
    });
  }
}

/// A protected source with an engine that reports no keys.
final class _Protected extends VideoPlayerWebStreamingOptions
    implements ShakaDrmConfiguration {
  ///
  const _Protected();

  ///
  @override
  String get keySystem => 'com.widevine.alpha';

  ///
  @override
  JSObject configureDrm(JSObject player) => JSObject();
}
