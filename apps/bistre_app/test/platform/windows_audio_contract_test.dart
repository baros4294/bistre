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

      debugLinuxPlayWavOverride = (_) async {
        if (allowPlayback) markAttempt();
        return allowPlayback;
      };
      addTearDown(() => debugLinuxPlayWavOverride = null);
      mockHostChannel(tester, (call) {
        if (call.method == 'playWavBytes') {
          markAttempt();
          if (allowPlayback) return true;
          throw PlatformException(
            code: 'wasapi_get_default_render_endpoint',
            message: 'wasapi_get_default_render_endpoint failed (0x80070490)',
            details: const <String, Object?>{
              'stage': 'wasapi_get_default_render_endpoint',
              'hresult': -2147023728,
              'hresultHex': '0x80070490',
            },
          );
        }
        if (call.method == 'playMediaFile') {
          markAttempt();
          return allowPlayback;
        }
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
      await tester.runAsync(BistreDesktopHost.cleanupChimeTempFiles);
    },
  );

  testWidgets(
    'desktop aligns canDictate with Linux and maps structured WASAPI PlatformException to false',
    (tester) async {
      final recorded = <String>[];
      mockHostChannel(tester, (call) {
        recorded.add(call.method);
        if (call.method == 'startMicCapture') {
          throw PlatformException(
            code: 'wasapi_get_default_capture_endpoint',
            message: 'wasapi_get_default_capture_endpoint failed (0x80070490)',
            details: const <String, Object?>{
              'stage': 'wasapi_get_default_capture_endpoint',
              'hresult': -2147023728,
              'hresultHex': '0x80070490',
            },
          );
        }
        if (call.method == 'playWavBytes') {
          throw PlatformException(
            code: 'wasapi_initialize_render',
            message: 'wasapi_initialize_render failed (0x88890004)',
            details: const <String, Object?>{
              'stage': 'wasapi_initialize_render',
              'hresult': -2004287484,
              'hresultHex': '0x88890004',
            },
          );
        }
        return null;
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
      expect(recorded, contains('startMicCapture'));
      expect(lastHostAudioError?.code, 'wasapi_get_default_capture_endpoint');
      expect(lastHostAudioError?.hresultHex, '0x80070490');
      expect(
        lastHostAudioError?.compactSummary,
        'wasapi_get_default_capture_endpoint (0x80070490)',
      );

      if (Platform.isWindows) {
        expect(
          await BistreDesktopHost.playWavBytes(CalmChime.wavBytes()),
          isFalse,
        );
        expect(recorded, contains('playWavBytes'));
        expect(lastHostAudioError?.code, 'wasapi_initialize_render');
        expect(lastHostAudioError?.hresultHex, '0x88890004');
      }
      if (Platform.isLinux) {
        debugLinuxPlayWavOverride = (_) => Future<bool>.error(
          'linux_wav_play_failed: paplay (exit 1): Connection refused',
        );
        addTearDown(() => debugLinuxPlayWavOverride = null);
        expect(
          await BistreDesktopHost.playWavBytes(
            CalmChime.wavBytes(),
            waitForCompletion: true,
          ),
          isFalse,
        );
        expect(
          lastHostAudioError?.compactSummary,
          contains('linux_wav_play_failed'),
        );
      }

      // MissingPluginException and silent false returns must still record structured audio errors.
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

  test('Windows runner removes WinMM/SAPI dictation and routes QuickAsk audio through HostAudioChannel', () {
    final runnerDir = Directory('windows/runner');
    expect(runnerDir.existsSync(), isTrue);
    final sources = runnerDir
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.cpp') || f.path.endsWith('.h'))
        .toList();
    final banned = RegExp(
      r'\b(waveInOpen|waveOutOpen|waveInStart|waveOutWrite|ISpInprocRecognizer|DictateOnce)\b|mmsystem\.h',
    );
    for (final file in sources) {
      final content = file.readAsStringSync();
      expect(
        banned.hasMatch(content),
        isFalse,
        reason: '${file.path} still references removed WinMM/SAPI dictation',
      );
    }

    final audioChannel = File('windows/runner/host_audio_channel.cpp')
        .readAsStringSync();
    for (final method in const [
      '"startMicCapture"',
      '"stopMicCapture"',
      '"playWavBytes"',
      '"speakTextAloud"',
      '"stopAudioPlayback"',
    ]) {
      expect(audioChannel, contains(method));
    }

    final hostAudio = File('windows/runner/host_audio.cpp').readAsStringSync();
    final winCmake = File('windows/runner/CMakeLists.txt').readAsStringSync();
    expect(hostAudio, contains('GetMixFormat'));
    expect(hostAudio, contains('EnumAudioEndpoints'));
    expect(hostAudio, contains('GetDevicePeriod'));
    expect(hostAudio, contains('CollectCandidateEndpoints'));
    expect(hostAudio, contains('wasapi_render_get_buffer'));
    expect(audioChannel, contains('OutputDebugStringA'));
    expect(winCmake, contains('host_audio_pcm.cpp'));
  });

  test('Desktop runners defer media/audio/OLE overhead out of startup and cap glibc arenas', () {
    final flutterWindow = File('windows/runner/flutter_window.cpp')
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
    // and never purges the active process working set via EmptyWorkingSet / SetProcessWorkingSetSize.
    expect(flutterWindow, isNot(contains('kPostBootTrimTimerId')));
    expect(flutterWindow, isNot(contains('kPostBootTrimDelayMs')));
    expect(flutterWindow, contains('method == "trimHostMemory"'));
    expect(flutterWindow, contains('PostPlatformThreadTask'));
    expect(flutterWindow, contains('_heapmin()'));
    expect(flutterWindow, contains('HeapCompact(GetProcessHeap(), 0)'));
    expect(flutterWindow, isNot(contains('EmptyWorkingSet')));
    expect(flutterWindow, isNot(contains('SetProcessWorkingSetSize')));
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
    expect(flutterWin, contains('"wasapi_window_shutdown"'));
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
