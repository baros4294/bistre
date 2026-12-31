import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:bistre_app/bridge/api.dart';
import 'package:flutter_test/flutter_test.dart';

typedef _NativeMalloc = Pointer<Uint8> Function(IntPtr size);
typedef _DartMalloc = Pointer<Uint8> Function(int size);
typedef _NativeFree = Void Function(Pointer<Uint8> ptr);
typedef _DartFree = void Function(Pointer<Uint8> ptr);

final _DartMalloc _cMalloc = DynamicLibrary.process()
    .lookup<NativeFunction<_NativeMalloc>>('malloc')
    .asFunction<_DartMalloc>();
final _DartFree _cFree = DynamicLibrary.process()
    .lookup<NativeFunction<_NativeFree>>('free')
    .asFunction<_DartFree>();

class _TrackedAllocator {
  final Map<int, int> live = <int, int>{};
  int? failAboveBytes;

  Pointer<Uint8> alloc(int len) {
    if (len <= 0) return nullptr;
    if (failAboveBytes != null && len > failAboveBytes!) {
      return nullptr;
    }
    final ptr = _cMalloc(len);
    if (ptr != nullptr) {
      live[ptr.address] = len;
    }
    return ptr;
  }

  void free(Pointer<Uint8> ptr, int len) {
    if (ptr == nullptr) return;
    final recorded = live.remove(ptr.address);
    expect(recorded, len, reason: 'freed buffer size must match allocation');
    _cFree(ptr);
  }
}

BistreStreamPushResult _makePushResult(int status, int len) {
  return Struct.create<BistreStreamPushResult>()
    ..status = status
    ..len = len;
}

void main() {
  test('UTF-8 scratch encoder emits single U+FFFD for lone surrogates', () {
    final alloc = _TrackedAllocator();
    final captured = <Uint8List>[];

    final bridge = BistreNativeBridge.forTesting(
      alloc: alloc.alloc,
      free: alloc.free,
      streamProjectorPushInto: (handle, deltaPtr, deltaLen, outPtr, outCap) {
        captured.add(
          deltaLen == 0
              ? Uint8List(0)
              : Uint8List.fromList(deltaPtr.asTypedList(deltaLen)),
        );
        return _makePushResult(0, 0);
      },
      streamProjectorReadLastOut: (_, _, _) => 0,
      shutdownRuntimeFn: (reqId, cb) {
        cb.asFunction<void Function(int, int, Pointer<Uint8>, int)>()(
          reqId,
          0,
          nullptr,
          0,
        );
      },
    );

    // Trailing high surrogate, lone low surrogate, high + non-low, valid emoji pair.
    bridge.streamProjectorPushBin(1, 'a\uD83D');
    bridge.streamProjectorPushBin(1, '\uDE00b');
    bridge.streamProjectorPushBin(1, '\uD83Dx');
    bridge.streamProjectorPushBin(1, '\uD83D\uDE00');

    expect(captured[0], <int>[0x61, 0xEF, 0xBF, 0xBD]);
    expect(captured[1], <int>[0xEF, 0xBF, 0xBD, 0x62]);
    expect(captured[2], <int>[0xEF, 0xBF, 0xBD, 0x78]);
    expect(captured[3], <int>[0xF0, 0x9F, 0x98, 0x80]);

    for (final chunk in captured) {
      expect(() => utf8.decode(chunk, allowMalformed: false), returnsNormally);
    }

    expect(bridge.debugHasStreamScratch, isTrue);
    expect(alloc.live.length, 2); // input + output scratch, zero _writtenPtr
  });

  test('scratch pool OOM throws StateError without corrupting old buffer and shutdownRuntime disposes', () async {
    final alloc = _TrackedAllocator();
    final seenLens = <int>[];

    final bridge = BistreNativeBridge.forTesting(
      alloc: alloc.alloc,
      free: alloc.free,
      streamProjectorPushInto: (handle, deltaPtr, deltaLen, outPtr, outCap) {
        seenLens.add(deltaLen);
        if (outCap > 0) {
          outPtr[0] = 42;
        }
        return _makePushResult(0, 1);
      },
      streamProjectorReadLastOut: (_, _, _) => 0,
      shutdownRuntimeFn: (reqId, cb) {
        cb.asFunction<void Function(int, int, Pointer<Uint8>, int)>()(
          reqId,
          0,
          nullptr,
          0,
        );
      },
    );

    final first = bridge.streamProjectorPushBin(1, 'ok');
    expect(first, <int>[42]);
    final liveBeforeOom = Map<int, int>.from(alloc.live);
    expect(liveBeforeOom.length, 2);

    // Force OOM when input scratch tries to grow beyond initial 4096 bytes.
    alloc.failAboveBytes = 4096;
    expect(
      () => bridge.streamProjectorPushBin(1, 'x' * 5000),
      throwsStateError,
    );
    expect(alloc.live, liveBeforeOom);

    // Existing scratch buffer remains intact and usable after OOM.
    final afterOom = bridge.streamProjectorPushBin(1, 'still-ok');
    expect(afterOom, <int>[42]);
    expect(seenLens, <int>[2, 8]);

    await bridge.shutdownRuntime();
    expect(bridge.debugHasStreamScratch, isFalse);
    expect(alloc.live, isEmpty);
  });

  test('mic capture keeps callables open across errors, restarts, and failed stops until ended', () async {
    final alloc = _TrackedAllocator();
    final eventCallbacks =
        <void Function(int kind, Pointer<Uint8> ptr, int len)>[];
    var failStart = false;
    var failStop = false;

    Pointer<Uint8> allocPayload(List<int> bytes) {
      final ptr = alloc.alloc(bytes.length);
      ptr.asTypedList(bytes.length).setAll(0, bytes);
      return ptr;
    }

    final bridge = BistreNativeBridge.forTesting(
      alloc: alloc.alloc,
      free: alloc.free,
      audioStartMicCapture: (reqId, eventCb, cb) {
        final asyncDone = cb
            .asFunction<void Function(int, int, Pointer<Uint8>, int)>();
        if (failStart) {
          final errBytes = utf8.encode('Microphone capture failed: no mic.');
          final errPtr = allocPayload(errBytes);
          asyncDone(reqId, 1, errPtr, errBytes.length);
          return;
        }
        eventCallbacks.add(
          eventCb.asFunction<void Function(int, Pointer<Uint8>, int)>(),
        );
        asyncDone(reqId, 0, nullptr, 0);
      },
      audioStopMicCapture: (reqId, cb) {
        final asyncDone = cb
            .asFunction<void Function(int, int, Pointer<Uint8>, int)>();
        if (failStop) {
          final errBytes = utf8.encode('Microphone stop failed: busy.');
          final errPtr = allocPayload(errBytes);
          asyncDone(reqId, 1, errPtr, errBytes.length);
          return;
        }
        asyncDone(reqId, 0, nullptr, 0);
      },
    );

    final s1Frames = <Uint8List>[];
    final s1Errors = <String>[];
    var s1Ended = 0;
    await bridge.audioStartMicCapture(
      onFrame: (pcm, _) => s1Frames.add(pcm),
      onError: s1Errors.add,
      onEnded: () => s1Ended++,
    );
    expect(bridge.debugActiveMicCallableCount, 1);

    // Error event must not close callable; trailing ended event closes it.
    final errPayload = utf8.encode('Microphone unplugged');
    eventCallbacks[0](2, allocPayload(errPayload), errPayload.length);
    await Future<void>.delayed(Duration.zero);
    expect(s1Errors, <String>['Microphone unplugged']);
    expect(bridge.debugActiveMicCallableCount, 1);

    eventCallbacks[0](1, nullptr, 0);
    await Future<void>.delayed(Duration.zero);
    expect(s1Ended, 1);
    expect(bridge.debugActiveMicCallableCount, 0);
    expect(alloc.live, isEmpty);

    // Rapid restart: s2 stays alive until its own ended event; stale frames are drained & freed.
    final s2Frames = <Uint8List>[];
    var s2Ended = 0;
    await bridge.audioStartMicCapture(
      onFrame: (pcm, _) => s2Frames.add(pcm),
      onError: (_) {},
      onEnded: () => s2Ended++,
    );
    final s3Frames = <Uint8List>[];
    var s3Ended = 0;
    await bridge.audioStartMicCapture(
      onFrame: (pcm, _) => s3Frames.add(pcm),
      onError: (_) {},
      onEnded: () => s3Ended++,
    );
    expect(bridge.debugActiveMicCallableCount, 2);

    // Stale frame on superseded session 2 is freed and ignored.
    final staleFrame = Uint8List.fromList(<int>[0, 0, 0, 0, 9, 8]);
    eventCallbacks[1](0, allocPayload(staleFrame), staleFrame.length);
    eventCallbacks[1](1, nullptr, 0);
    await Future<void>.delayed(Duration.zero);
    expect(s2Frames, isEmpty);
    expect(s2Ended, 0);
    expect(bridge.debugActiveMicCallableCount, 1);
    expect(alloc.live, isEmpty);

    // Failed stop must not close session 3 callable prematurely.
    failStop = true;
    await expectLater(bridge.audioStopMicCapture(), throwsStateError);
    expect(bridge.debugActiveMicCallableCount, 1);

    // Session 3 still receives frames and closes cleanly on ended.
    final liveFrame = Uint8List.fromList(<int>[0, 0, 0, 0, 1, 2]);
    eventCallbacks[2](0, allocPayload(liveFrame), liveFrame.length);
    eventCallbacks[2](1, nullptr, 0);
    await Future<void>.delayed(Duration.zero);
    expect(s3Frames.length, 1);
    expect(s3Ended, 1);
    expect(bridge.debugActiveMicCallableCount, 0);
    expect(alloc.live, isEmpty);

    // Failed start closes its own callable immediately.
    failStart = true;
    await expectLater(
      bridge.audioStartMicCapture(onFrame: (_, _) {}, onError: (_) {}),
      throwsStateError,
    );
    expect(bridge.debugActiveMicCallableCount, 0);
    expect(alloc.live, isEmpty);
  });

  test('subscribeEvents unsubscribes only active generation and closes callables cleanly', () async {
    final alloc = _TrackedAllocator();
    final eventCallbacks =
        <void Function(int kind, Pointer<Uint8> ptr, int len)>[];
    var unsubscribeCalls = 0;

    final bridge = BistreNativeBridge.forTesting(
      alloc: alloc.alloc,
      free: alloc.free,
      subscribeEventsFn: (cb) {
        eventCallbacks.add(
          cb.asFunction<void Function(int, Pointer<Uint8>, int)>(),
        );
      },
      unsubscribeEventsFn: (reqId, cb) {
        unsubscribeCalls++;
        cb.asFunction<void Function(int, int, Pointer<Uint8>, int)>()(
          reqId,
          0,
          nullptr,
          0,
        );
      },
    );

    final s1Events = <EventFrame>[];
    final s2Events = <EventFrame>[];
    final sub1 = bridge.subscribeEvents().listen(s1Events.add);
    final sub2 = bridge.subscribeEvents().listen(s2Events.add);
    expect(eventCallbacks, hasLength(2));

    // Cancelling the superseded stream must not unsubscribe the active one.
    await sub1.cancel();
    expect(unsubscribeCalls, 0);

    // Closing the superseded native callback keeps stream 2 alive.
    eventCallbacks[0](255, nullptr, 0);
    eventCallbacks[1](3, nullptr, 0);
    await Future<void>.delayed(Duration.zero);
    expect(s1Events, isEmpty);
    expect(s2Events, hasLength(1));
    expect(s2Events.single.kind, 3);
    expect(unsubscribeCalls, 0);

    // Cancelling the active stream unsubscribes exactly once.
    await sub2.cancel();
    expect(unsubscribeCalls, 1);

    eventCallbacks[1](255, nullptr, 0);
    await Future<void>.delayed(Duration.zero);
    expect(unsubscribeCalls, 1);
    expect(alloc.live, isEmpty);
  });

  test('null-returning allocator throws StateError in _copyBytes and synthesizeSpeech without leaks', () {
    final alloc = _TrackedAllocator();
    final nullBridge = BistreNativeBridge.forTesting(
      alloc: (_) => nullptr,
      free: alloc.free,
    );

    expect(() => nullBridge.projectDisplayFrameBin('hello'), throwsStateError);
    expect(alloc.live, isEmpty);

    for (var failOnCall = 1; failOnCall <= 4; failOnCall++) {
      var calls = 0;
      var nativeInvoked = false;
      final bridge = BistreNativeBridge.forTesting(
        alloc: (len) {
          calls++;
          if (calls == failOnCall) return nullptr;
          return alloc.alloc(len);
        },
        free: alloc.free,
        synthesizeSpeechFn: (_, _, _, _, _, _, _, _, _, _) {
          nativeInvoked = true;
        },
      );

      expect(
        () => bridge.synthesizeSpeech(
          providerId: 'openai',
          modelId: 'tts-1',
          text: 'hello world',
          voice: 'alloy',
        ),
        throwsStateError,
      );
      expect(nativeInvoked, isFalse);
      expect(
        alloc.live,
        isEmpty,
        reason: 'prior buffers must be freed when allocation $failOnCall fails',
      );
    }
  });

  test('reclaimIdleMemory frees scratch pool and next push reallocates initial capacity', () async {
    final alloc = _TrackedAllocator();
    var reclaimCalls = 0;

    final bridge = BistreNativeBridge.forTesting(
      alloc: alloc.alloc,
      free: alloc.free,
      streamProjectorPushInto: (handle, deltaPtr, deltaLen, outPtr, outCap) {
        if (outCap > 0) outPtr[0] = 7;
        return _makePushResult(0, 1);
      },
      streamProjectorReadLastOut: (_, _, _) => 0,
      reclaimIdleMemoryFn: (reqId, cb) {
        reclaimCalls++;
        cb.asFunction<void Function(int, int, Pointer<Uint8>, int)>()(
          reqId,
          0,
          nullptr,
          0,
        );
      },
    );

    // Grow input scratch beyond initial 4096 bytes.
    final large = bridge.streamProjectorPushBin(1, 'a' * 5000);
    expect(large, <int>[7]);
    expect(bridge.debugHasStreamScratch, isTrue);
    expect(alloc.live.length, 2);
    expect(alloc.live.values.any((cap) => cap > 4096), isTrue);

    await bridge.reclaimIdleMemory();
    expect(reclaimCalls, 1);
    expect(bridge.debugHasStreamScratch, isFalse);
    expect(alloc.live, isEmpty);

    // Next small push reallocates input and output at initial 4096-byte cap.
    final small = bridge.streamProjectorPushBin(1, 'ok');
    expect(small, <int>[7]);
    expect(bridge.debugHasStreamScratch, isTrue);
    expect(alloc.live.length, 2);
    expect(alloc.live.values, everyElement(4096));

    await bridge.reclaimIdleMemory();
    expect(alloc.live, isEmpty);
  });
}
