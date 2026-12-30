import 'dart:async';
import 'dart:io';

import 'package:bistre_app/app/shell_notifiers.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/settings/general/general_settings_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/platform/android_host_contract.dart';
import 'package:bistre_app/platform/calm_chime.dart';
import 'package:bistre_app/platform/desktop_host.dart';
import 'package:bistre_app/platform/desktop_host_helpers.dart';
import 'package:bistre_app/platform/host_channel.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

void main() {
  testWidgets(
    'playNotificationSound returns bool and Settings Preview shows error toast on failure',
    (tester) async {
      registerDesktopHostHooks();
      var allowPlayback = false;
      Completer<void>? playAttempt;
      void markAttempt() {
        final pending = playAttempt;
        if (pending != null && !pending.isCompleted) {
          pending.complete();
        }
      }

      debugDesktopPlayWavOverride =
          (_, {required bool waitForCompletion}) async {
            markAttempt();
            if (!allowPlayback) {
              throw StateError(
                'Audio playback failed: No active output device. Connect speakers or headphones and try again.',
              );
            }
            return true;
          };
      addTearDown(() => debugDesktopPlayWavOverride = null);
      final channelMethods = <String>[];
      mockHostChannel(tester, (call) {
        channelMethods.add(call.method);
        return null;
      });

      expect(
        await tester.runAsync(BistreDesktopHost.playNotificationSound),
        isFalse,
      );
      allowPlayback = true;
      expect(
        await tester.runAsync(BistreDesktopHost.playNotificationSound),
        isTrue,
      );

      allowPlayback = false;
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final l10n = loadShellCatalogs();
      final ctrl = await pumpAppearancePreview(tester, gw: gw, l10n: l10n);
      Future<void> waitForPlayAttempt() async {
        while (!playAttempt!.isCompleted) {
          await tester.runAsync(() => Future<void>(() {}));
          await tester.pump();
        }
        await tester.pump();
      }

      playAttempt = Completer<void>();
      await tester.tap(
        find.widgetWithText(
          EngravedButton,
          l10n.t(L10nKey.settingsDesktopNotifyPreview),
        ),
      );
      await waitForPlayAttempt();
      expect(ctrl.toast.value?.key, L10nKey.toastNotificationSoundFailed);
      expect(ctrl.toast.value?.tone, ToastTone.error);
      expect(ctrl.toast.value?.detail, isNotNull);
      expect(ctrl.toast.value?.detail, isNotEmpty);

      allowPlayback = true;
      ctrl.dismissToast();
      playAttempt = Completer<void>();
      await tester.tap(
        find.widgetWithText(
          EngravedButton,
          l10n.t(L10nKey.settingsDesktopNotifyPreview),
        ),
      );
      await waitForPlayAttempt();
      expect(ctrl.toast.value, isNull);
      expect(channelMethods, isNot(contains('playWavBytes')));
      expect(channelMethods, isNot(contains('playMediaFile')));
      await tester.runAsync(BistreDesktopHost.cleanupChimeTempFiles);
    },
  );

  testWidgets(
    'desktop routes playWavBytes and mic capture via Rust FFI without MethodChannel audio calls',
    (tester) async {
      final recorded = <String>[];
      mockHostChannel(tester, (call) {
        recorded.add(call.method);
        return null;
      });
      debugDesktopStartMicCaptureOverride =
          ({required onFrame, required onError}) => Future<bool>.error(
            'Microphone capture failed: No default input device. Connect a microphone and try again.',
          );
      debugDesktopPlayWavOverride = (_, {required bool waitForCompletion}) =>
          Future<bool>.error(
            'Audio playback failed: No active output device. Connect speakers or headphones and try again.',
          );
      addTearDown(() {
        debugDesktopStartMicCaptureOverride = null;
        debugDesktopPlayWavOverride = null;
      });

      expect(
        await invokeHostChannel<int>(
          const MethodChannel('bistre/desktop_host'),
          'getTotalMemoryBytes',
          0,
        ),
        0,
      );
      expect(BistreDesktopHost.canDictate, isFalse);
      expect(BistreDesktopHost.canCaptureMic, isTrue);
      expect(await BistreDesktopHost.startMicCapture(), isFalse);
      expect(recorded, isNot(contains('startMicCapture')));
      expect(
        lastHostAudioError?.compactSummary,
        contains('Microphone capture failed'),
      );

      expect(
        await BistreDesktopHost.playWavBytes(
          CalmChime.wavBytes(),
          waitForCompletion: true,
        ),
        isFalse,
      );
      expect(recorded, isNot(contains('playWavBytes')));
      expect(
        lastHostAudioError?.compactSummary,
        contains('Audio playback failed'),
      );

      // Android MethodChannel fallback error mapping still records structured errors when invoked.
      clearLastHostAudioError();
      mockHostChannel(tester, (call) {
        if (call.method == 'playWavBytes') {
          throw MissingPluginException(
            'No implementation found for playWavBytes',
          );
        }
        return false;
      });
      expect(
        await invokeChannelBool(
          const MethodChannel('bistre/desktop_host'),
          'playWavBytes',
          const <String, Object?>{},
        ),
        isFalse,
      );
      expect(lastHostAudioError?.code, 'playWavBytes_missing_plugin');
      expect(
        lastHostAudioError?.compactSummary,
        contains('playWavBytes_missing_plugin'),
      );

      clearLastHostAudioError();
      expect(
        await invokeChannelBool(
          const MethodChannel('bistre/desktop_host'),
          'startMicCapture',
        ),
        isFalse,
      );
      expect(lastHostAudioError?.code, 'startMicCapture_returned_false');
    },
  );

  test('Windows runner removes legacy C++ host_audio* files and audio MethodChannel handlers', () {
    final runnerDir = Directory('windows/runner');
    expect(runnerDir.existsSync(), isTrue);
    final sources = runnerDir
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.cpp') || f.path.endsWith('.h'))
        .toList();
    final banned = RegExp(
      r'\b(waveInOpen|waveOutOpen|waveInStart|waveOutWrite|ISpInprocRecognizer|DictateOnce|HostAudioChannel)\b|mmsystem\.h',
    );
    for (final file in sources) {
      expect(
        file.uri.pathSegments.last.startsWith('host_audio'),
        isFalse,
        reason: 'Superseded C++ audio file still present: ${file.path}',
      );
      final content = file.readAsStringSync();
      expect(
        banned.hasMatch(content),
        isFalse,
        reason:
            '${file.path} still references removed WinMM/SAPI/HostAudioChannel code',
      );
    }

    final cppFiles = sources.where((f) => f.path.endsWith('.cpp')).toList();
    expect(cppFiles, isNotEmpty);
    for (final file in cppFiles) {
      final content = file.readAsStringSync();
      for (final removedMethod in const [
        '"playWavBytes"',
        '"startMicCapture"',
        '"stopMicCapture"',
      ]) {
        expect(
          content,
          isNot(contains(removedMethod)),
          reason:
              '${file.path} still references removed audio method $removedMethod',
        );
      }
    }
    final hostDispatch = File('windows/runner/host_dispatch.cpp')
        .readAsStringSync();
    expect(hostDispatch, contains('"speakTextAloud"'));
    expect(hostDispatch, contains('"stopAudioPlayback"'));

    final winCmake = File('windows/runner/CMakeLists.txt').readAsStringSync();
    expect(winCmake, isNot(contains('host_audio')));
    expect(winCmake, isNot(contains('bistre_host_audio_test')));
  });

  test('Desktop runners defer media/audio/OLE overhead out of startup and cap glibc arenas', () {
    final flutterWindow = File('windows/runner/flutter_window.cpp')
        .readAsStringSync();
    final hostDispatch = File('windows/runner/host_dispatch.cpp')
        .readAsStringSync();
    final hostDrop = File('windows/runner/host_drop.cpp').readAsStringSync();
    final winCmake = File('windows/runner/CMakeLists.txt').readAsStringSync();
    final linuxMain = File('linux/runner/main.cc').readAsStringSync();

    // FlutterWindow::OnCreate must not eagerly instantiate HostMedia or HostAudioChannel.
    final onCreateStart = flutterWindow.indexOf(
      'bool FlutterWindow::OnCreate()',
    );
    final onCreateEnd = flutterWindow.indexOf(
      'void FlutterWindow::OnDestroy()',
    );
    expect(onCreateStart, isNonNegative);
    expect(onCreateEnd, greaterThan(onCreateStart));
    final onCreateBody = flutterWindow.substring(onCreateStart, onCreateEnd);
    expect(onCreateBody, isNot(contains('std::make_unique<HostMedia>')));
    expect(onCreateBody, isNot(contains('std::make_unique<HostAudioChannel>')));

    // File drop uses native Win32 DragAcceptFiles instead of OleInitialize.
    expect(hostDrop, contains('DragAcceptFiles'));
    expect(hostDrop, isNot(contains('OleInitialize')));

    // Media Foundation and OLE Automation are delay-loaded under MSVC; WIC has
    // no direct DLL imports (loaded via COM CoCreateInstance), so omitting
    // /DELAYLOAD:windowscodecs.dll avoids MSVC linker warning LNK4199.
    expect(winCmake, contains('/DELAYLOAD:mfplat.dll'));
    expect(winCmake, contains('/DELAYLOAD:oleaut32.dll'));
    expect(winCmake, isNot(contains('/DELAYLOAD:windowscodecs.dll')));

    // Windows runner exposes post-settle host-channel heap compaction with zero fixed 3s boot timer
    // and trims the process working set only in host_dispatch.cpp (never EmptyWorkingSet).
    final winRunnerCppFiles = Directory('windows/runner')
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.cpp'))
        .toList();
    expect(winRunnerCppFiles, isNotEmpty);
    for (final file in winRunnerCppFiles) {
      final content = file.readAsStringSync();
      final isHostDispatch = file.path
          .replaceAll('\\', '/')
          .endsWith('/host_dispatch.cpp');
      expect(
        content,
        isNot(contains('kPostBootTrimTimerId')),
        reason: '${file.path} must not define a post-boot trim timer',
      );
      expect(
        content,
        isNot(contains('kPostBootTrimDelayMs')),
        reason: '${file.path} must not define a post-boot trim delay',
      );
      expect(
        content,
        isNot(contains('EmptyWorkingSet')),
        reason: '${file.path} must not call EmptyWorkingSet',
      );
      if (!isHostDispatch) {
        expect(
          content,
          isNot(contains('SetProcessWorkingSetSize')),
          reason:
              '${file.path} must not purge the working set outside host_dispatch.cpp',
        );
      }
    }
    expect(hostDispatch, contains('method == "trimHostMemory"'));
    expect(flutterWindow, contains('PostPlatformThreadTask'));
    expect(hostDispatch, contains('_heapmin()'));
    expect(hostDispatch, contains('HeapCompact(GetProcessHeap(), 0)'));
    expect(
      hostDispatch,
      contains(
        'SetProcessWorkingSetSize(GetCurrentProcess(), static_cast<SIZE_T>(-1),',
      ),
    );
    expect(winCmake, isNot(contains('psapi.lib')));

    // Linux runner caps glibc arenas/thresholds, bounds llvmpipe threads, and trims glibc heaps
    // without broadcasting foreground fl_engine_notify_low_memory_warning on visible windows.
    final linuxApp = File('linux/runner/my_application.cc').readAsStringSync();
    expect(linuxMain, contains('mallopt(M_ARENA_MAX, 2)'));
    expect(linuxMain, contains('mallopt(M_MMAP_THRESHOLD, 128 * 1024)'));
    expect(linuxMain, contains('mallopt(M_TRIM_THRESHOLD, 128 * 1024)'));
    expect(linuxMain, contains('setenv("LP_NUM_THREADS", "2", 0)'));
    expect(linuxApp, isNot(contains('kPostBootTrimDelaySeconds')));
    expect(linuxApp, isNot(contains('post_boot_trim_cb')));
    expect(linuxApp, contains('FlEngine* engine;'));
    expect(linuxApp, isNot(contains('fl_engine_notify_low_memory_warning')));
    expect(linuxApp, contains('g_idle_add_full'));
    expect(linuxApp, contains('g_strcmp0(method, "trimHostMemory") == 0'));
    expect(linuxApp, contains('malloc_trim(0)'));

    // Rust allocator reclaim helpers never purge the active Windows working set.
    final ffiLib = File('../../crates/bistre-ffi/src/lib.rs')
        .readAsStringSync();
    final cryptoLib = File('../../crates/bistre-crypto/src/lib.rs')
        .readAsStringSync();
    expect(ffiLib, contains('HeapCompact(heap, 0)'));
    expect(ffiLib, isNot(contains('SetProcessWorkingSetSize')));
    expect(ffiLib, isNot(contains('EmptyWorkingSet')));
    expect(cryptoLib, contains('HeapCompact(heap, 0)'));
    expect(cryptoLib, isNot(contains('SetProcessWorkingSetSize')));
    expect(cryptoLib, isNot(contains('EmptyWorkingSet')));
  });

  test('Linux runner falls back to Skia when no hardware DRM render node is present', () {
    final linuxApp = File('linux/runner/my_application.cc').readAsStringSync();
    final linuxMain = File('linux/runner/main.cc').readAsStringSync();
    expect(linuxMain, contains('my_application_configure_renderer()'));
    expect(linuxApp, contains('has_hardware_drm_render_node()'));
    expect(linuxApp, contains('should_enable_impeller()'));
    expect(linuxApp, contains('should_use_software_renderer()'));
    expect(linuxApp, contains('my_application_configure_renderer()'));
    expect(linuxApp, contains('g_dir_open("/dev/dri", 0, nullptr)'));
    expect(linuxApp, contains('g_str_has_prefix(entry, "renderD")'));
    expect(linuxApp, contains('LIBGL_ALWAYS_SOFTWARE'));
    expect(linuxApp, contains('BISTRE_IMPELLER'));
    expect(linuxApp, contains('FLUTTER_LINUX_RENDERER'));
    expect(linuxApp, contains('GDK_GL'));
    expect(linuxApp, contains('epoxy_eglGetPlatformDisplayEXT'));
    expect(
      linuxApp,
      contains(
        'fl_dart_project_set_enable_impeller(project, should_enable_impeller())',
      ),
    );
  });

  test('Windows runner falls back to Skia when no hardware DXGI adapter is present', () {
    final winMain = File('windows/runner/main.cpp').readAsStringSync();
    expect(winMain, contains('HasHardwareDxgiAdapter()'));
    expect(winMain, contains('CreateDXGIFactory1'));
    expect(winMain, contains('DXGI_ADAPTER_FLAG_SOFTWARE'));
    expect(winMain, contains('LOAD_LIBRARY_SEARCH_SYSTEM32'));
    expect(winMain, contains('BISTRE_IMPELLER'));
    expect(winMain, contains('flutter::ImpellerSwitch::Disabled'));
  });

  test('Windows runner guards Destroy/OnDestroy on window_handle_ and resets shutting_down_ on Create', () {
    final win32 = File('windows/runner/win32_window.cpp').readAsStringSync();
    final flutterWin = File('windows/runner/flutter_window.cpp')
        .readAsStringSync();
    expect(win32, contains('if (window_handle_ != nullptr) {\n    Destroy();'));
    expect(
      win32,
      contains('if (window_handle_ != nullptr && !on_destroy_called_)'),
    );
    expect(flutterWin, contains('shutting_down_ = false;'));
    expect(flutterWin, contains('speech_->StopSpeaking()'));
    expect(flutterWin, contains('media_->Stop()'));
  });
}

Future<FolioController> pumpAppearancePreview(
  WidgetTester tester, {
  required RecordingStubGateway gw,
  required BistreLocalizationController l10n,
}) async {
  final ctrl = FolioController(
    gateway: gw,
    defaultThreadTitle: l10n.t(L10nKey.sidebarNewFolio),
    translateKey: l10n.t,
  );
  addTearDown(() async {
    ctrl.dispose();
    await gw.shutdown();
  });
  await ctrl.lifecycleController.bootstrap('memory');
  await pumpThemed(tester, GeneralSettingsView(controller: ctrl), settle: true);
  final previewFinder = find.widgetWithText(
    EngravedButton,
    l10n.t(L10nKey.settingsDesktopNotifyPreview),
  );
  await tester.scrollUntilVisible(
    previewFinder,
    200,
    scrollable: find.byType(Scrollable).first,
  );
  await tester.pumpAndSettle();
  return ctrl;
}
