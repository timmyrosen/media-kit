import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Owns asynchronous native callbacks that can outlive their video output.
class VideoCallbackLifecycle {
  bool _isDisposed = false;
  bool get isCurrent => !_isDisposed;
  void dispose() => _isDisposed = true;

  Future<void> run(Future<void> Function() action) async {
    if (!isCurrent) return;
    try {
      await action();
    } catch (error, stack) {
      if (!isCurrent) return;
      FlutterError.reportError(FlutterErrorDetails(
          exception: error,
          stack: stack,
          library: 'media_kit_video',
          context: ErrorDescription('during a native video callback')));
    }
  }
}

/// Serializes support checks and attachment, including the first async gap.
class PictureInPictureAttachment {
  bool _inFlight = false;

  Future<bool> attach({
    required bool Function() isCurrent,
    required Future<bool> Function() isSupported,
    required Future<bool> Function() start,
    required Future<void> Function() stopStale,
    required Future<void> Function() updateMetadata,
  }) async {
    if (_inFlight || !isCurrent()) return false;
    _inFlight = true;
    bool started = false;
    Future<void> cleanup() async {
      if (!started) return;
      started = false;
      try {
        await stopStale();
      } catch (error, stack) {
        FlutterError.reportError(FlutterErrorDetails(
            exception: error,
            stack: stack,
            library: 'media_kit_video',
            context: ErrorDescription(
                'while cleaning up stale Picture-in-Picture')));
      }
    }

    try {
      if (!await isSupported() || !isCurrent()) return false;
      started = await start();
      if (!started) return false;
      if (!isCurrent()) {
        await cleanup();
        return false;
      }
      await updateMetadata();
      if (!isCurrent()) {
        await cleanup();
        return false;
      }
      return true;
    } catch (error, stack) {
      if (!isCurrent()) await cleanup();
      if (!isCurrent()) return false;
      // A detached host window is temporary. A later layout/lifecycle event
      // retries attachment; local playback continues without a retry loop.
      if (error is PlatformException && error.code == 'NO_WINDOW') return false;
      FlutterError.reportError(FlutterErrorDetails(
          exception: error,
          stack: stack,
          library: 'media_kit_video',
          context: ErrorDescription('while attaching Picture-in-Picture')));
      return false;
    } finally {
      _inFlight = false;
    }
  }
}
