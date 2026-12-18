import 'dart:async';
import 'dart:js_interop';
import 'dart:ui_web' as ui_web;

import 'package:web/web.dart' as web;

import '../streaming_options.dart';

/// Implement on streaming options that require a specific key system.
/// The host supplies the license protocol without exposing URLs as HTTP headers.
abstract interface class ShakaDrmConfiguration {
  /// The key system required for this source.
  String get keySystem;

  /// Install request/response filters before player.load().
  JSObject configureDrm(JSObject player);
}

///
@JS('shaka.Player')
extension type ShakaPlayer._(JSObject _) implements JSObject {
  ///
  external ShakaPlayer();

  ///
  external JSPromise<JSAny?> attach(web.HTMLVideoElement video);

  ///
  external JSPromise<JSAny?> load(String url, double? start, String? mimeType);

  ///
  external bool configure(String path, JSAny value);

  ///
  external void addEventListener(String name, JSFunction listener);

  ///
  external String keySystem();

  ///
  external JSPromise<JSAny?> destroy();

  ///
  void applyBufferPolicy(VideoPlayerWebStreamingOptions options) {
    configure('streaming.bufferingGoal',
        (options.maxForwardBufferDuration.inMilliseconds / 1000).toJS);
    final back = options.backBufferDuration;
    if (back != null) {
      configure('streaming.bufferBehind', (back.inMilliseconds / 1000).toJS);
    }
  }
}

///
extension type ShakaErrorEvent(JSObject _) implements JSObject {
  ///
  external ShakaError? get detail;
}

///
extension type ShakaError(JSObject _) implements JSObject {
  ///
  external int get severity;
}

///
@JS('shaka.polyfill.installAll')
external void _installPolyfills();

///
@JS('shaka.Player')
external JSFunction? get _playerConstructor;

///
@JS('shaka')
external JSObject? get _library;

///
Future<void>? _loading;

/// Fetch once, retry a failed load on the next open.
Future<void> ensureShaka() => _loading ??= _load();

///
Future<void> _load() async {
  final script = web.HTMLScriptElement();
  try {
    if (_library == null || _playerConstructor == null) {
      final ready = Completer<void>();
      script
        ..src = ui_web.assetManager.getAssetUrl(
            'packages/video_player_web/assets/shaka/shaka-player-5.3.7.js')
        ..onload = ((web.Event _) => ready.complete()).toJS
        ..onerror = ((web.Event _) =>
            ready.completeError(StateError('Shaka unavailable'))).toJS;
      web.document.head!.append(script);
      await ready.future.timeout(const Duration(seconds: 15));
    }
    _installPolyfills();
  } catch (_) {
    _loading = null;
    rethrow;
  } finally {
    script.remove();
  }
}
