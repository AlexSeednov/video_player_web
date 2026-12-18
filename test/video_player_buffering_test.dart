@TestOn('browser')
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter_test/flutter_test.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';
import 'package:video_player_web/streaming_options.dart';
import 'package:video_player_web/src/video_player.dart';
import 'package:web/web.dart' as web;

void main() {
  late web.HTMLVideoElement video;
  late VideoPlayer player;
  late List<(double, double)> ranges;
  late List<VideoEvent> events;
  late StreamSubscription<VideoEvent> subscription;
  setUp(() {
    video = web.HTMLVideoElement();
    ranges = [(0, 20)];
    _defineProperty(
        video,
        'buffered'.toJS,
        _PropertyDescriptor(
            get: (() {
          final JSObject result = JSObject();
          result.setProperty('length'.toJS, ranges.length.toJS);
          result.setProperty(
              'start'.toJS, ((int index) => ranges[index].$1).toJS);
          result.setProperty(
              'end'.toJS, ((int index) => ranges[index].$2).toJS);
          return result;
        }).toJS));
    player = VideoPlayer(videoElement: video);
    events = [];
    subscription = player.events.listen(events.add);
  });

  tearDown(() async {
    player.dispose();
    await subscription.cancel();
  });

  test('progress updates paused buffering, including eviction, without polling',
      () async {
    player.initialize();
    expect(video.paused, isTrue);
    video.dispatchEvent(web.Event('progress'));
    await pumpEventQueue();
    ranges = [(0, 65)];
    video.dispatchEvent(web.Event('progress'));
    video.dispatchEvent(web.Event('progress'));
    await pumpEventQueue();
    ranges = [(10, 65)];
    video.dispatchEvent(web.Event('progress'));
    await pumpEventQueue();
    final updates = events
        .where((event) => event.eventType == VideoEventType.bufferingUpdate)
        .toList();
    expect(updates.map((event) => event.buffered!.single.end.inSeconds),
        [20, 65, 65]);
    expect(updates.last.buffered!.single.start.inSeconds, 10);
  });

  test('canplay ends waiting after a buffered seek', () async {
    player.initialize();
    video.dispatchEvent(web.Event('waiting'));
    video.dispatchEvent(web.Event('canplay'));
    await pumpEventQueue();
    expect(
        events
            .where((event) => event.eventType == VideoEventType.bufferingStart)
            .length,
        1);
    expect(
        events
            .where((event) => event.eventType == VideoEventType.bufferingEnd)
            .length,
        1);
  });

  test('disposing removes buffer listeners', () async {
    player.initialize();
    player.dispose();
    video.dispatchEvent(web.Event('progress'));
    video.dispatchEvent(web.Event('waiting'));
    await pumpEventQueue();
    expect(events, isEmpty);
  });

  test('invalid policies are rejected before changing an active player',
      () async {
    await expectLater(
        player.setOptions(const VideoPlayerWebStreamingOptions(
          maxForwardBufferDuration: Duration.zero,
        )),
        throwsArgumentError);
    await expectLater(
        player.setOptions(const VideoPlayerWebStreamingOptions(
          backBufferDuration: Duration(seconds: -1),
        )),
        throwsArgumentError);
  });
}

/// Exposes a read-only TimeRanges getter without fetching a media resource.
@JS('Object.defineProperty')
external void _defineProperty(
    JSObject object, JSString property, _PropertyDescriptor descriptor);

///
extension type _PropertyDescriptor._(JSObject _) implements JSObject {
  external factory _PropertyDescriptor({required JSFunction get});
}
