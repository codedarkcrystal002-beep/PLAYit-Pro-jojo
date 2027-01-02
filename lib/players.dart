import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:just_audio/just_audio.dart' as ja;
import 'package:audio_service/audio_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:screen_brightness/screen_brightness.dart';
import 'package:volume_controller/volume_controller.dart';
import 'package:google_mlkit_translation/google_mlkit_translation.dart';

// Keeps app video wallpaper visible beneath modal sheets, while preventing
// duplicate wallpaper players when a full page is pushed above the current one.
final PlayitWallpaperRouteObserver playitRouteObserver =
    PlayitWallpaperRouteObserver();

class PlayitWallpaperRouteObserver extends NavigatorObserver {
  final Map<Route<dynamic>, Set<void Function(bool)>> _listeners = {};

  void subscribe(Route<dynamic> route, void Function(bool) listener) {
    (_listeners[route] ??= <void Function(bool)>{}).add(listener);
  }

  void unsubscribe(Route<dynamic> route, void Function(bool) listener) {
    final listeners = _listeners[route];
    listeners?.remove(listener);
    if (listeners != null && listeners.isEmpty) _listeners.remove(route);
  }

  void _notify(Route<dynamic>? route, bool keepWallpaper) {
    if (route == null) return;
    for (final listener in List<void Function(bool)>.from(_listeners[route] ?? {})) {
      listener(keepWallpaper);
    }
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didPush(route, previousRoute);
    _notify(previousRoute, route is PopupRoute<dynamic>);
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didPop(route, previousRoute);
    _notify(previousRoute, true);
  }
}

class PlayitEqualizerController {
  static const MethodChannel _fxChannel = MethodChannel('com.playit.pro/audio_fx');
  // Keep the native Android effects attached to the active audio session.
  // Recreating them on every slider movement can cause audible clicks/buzzing.
  static int _activeSessionId = 0;
  // Keep the last native-channel error visible to the app's diagnostics instead
  // of silently making every Android audio effect appear to work.
  static String? lastNativeError;
  static Set<String> unavailableNativeEffects = <String>{};

  static bool enabled = false;
  static bool _toggleBusy = false;
  static String preset = 'Normal';
  static List<double> bands = [0.0, 0.0, 0.0, 0.0, 0.0]; // -12.0 to +12.0 dB
  static int reverbIndex = 0; // 0: None, 1..6: Presets
  static double bassBoost = 0.0; // 0.0 to 1.0
  static double virtualizer = 0.0; // 0.0 to 1.0

  static const List<String> bandLabels = ['60Hz', '230Hz', '910Hz', '3600Hz', '14000Hz'];
  static const List<String> reverbNames = [
    'None',
    'Small Room',
    'Medium Room',
    'Large Room',
    'Medium Hall',
    'Large Hall',
    'Plate',
  ];

  static const Map<String, List<double>> presets = {
    'Normal': [0.0, 0.0, 0.0, 0.0, 0.0],
    'Classical': [4.0, 3.0, -1.5, 3.5, 4.0],
    'Dance': [5.0, 3.5, 1.0, 3.5, 2.0],
    'Flat': [0.0, 0.0, 0.0, 0.0, 0.0],
    'Folk': [3.0, 2.0, 0.0, 2.0, -1.0],
    'Heavy Metal': [4.5, 1.5, 3.5, 4.0, 1.5],
    'Hip Hop': [5.5, 3.5, 0.5, 2.5, 3.0],
    'Jazz': [3.5, 2.0, -1.5, 2.5, 4.0],
    'Pop': [-1.0, 2.5, 4.5, 3.0, -1.0],
    'Rock': [4.5, 2.5, -1.0, 2.5, 4.0],
  };

  static Future<void> load() async {
    final p = await SharedPreferences.getInstance();
    enabled = p.getBool('eq_enabled') ?? false;
    preset = p.getString('eq_preset') ?? 'Normal';
    reverbIndex = (p.getInt('eq_reverb') ?? 0).clamp(0, reverbNames.length - 1).toInt();
    bassBoost = (p.getDouble('eq_bass') ?? 0.0).clamp(0.0, 1.0).toDouble();
    virtualizer = (p.getDouble('eq_virt') ?? 0.0).clamp(0.0, 1.0).toDouble();
    final raw = p.getStringList('eq_bands');
    if (raw != null && raw.length == 5) {
      bands = raw.map((e) => (double.tryParse(e) ?? 0.0).clamp(-12.0, 12.0).toDouble()).toList();
    }
  }

    static Future<void> saveAndApply({int? audioSessionId}) async {
    final p = await SharedPreferences.getInstance();
    await p.setBool('eq_enabled', enabled);
    await p.setString('eq_preset', preset);
    await p.setInt('eq_reverb', reverbIndex);
    await p.setDouble('eq_bass', bassBoost);
    await p.setDouble('eq_virt', virtualizer);
    await p.setStringList('eq_bands', bands.map((e) => e.toStringAsFixed(2)).toList());
    await syncToNative(sessionId: audioSessionId);
    
    GlobalAudio.eqEnabled = enabled;
    GlobalAudio.eqBands = List<double>.from(bands);
  } 

  static Future<void> selectPreset(String name, {int? audioSessionId}) async {

    final vals = presets[name];
    if (vals != null) {
      bands = List<double>.from(vals);
    }
    preset = name;
    await saveAndApply(audioSessionId: audioSessionId);
  }
  // Release Android AudioEffect objects after the OFF transition. This avoids
  // leaving a disabled effect attached to the audio session and allows a clean
  // reinitialization the next time the Equalizer is switched ON.
  static Future<void> releaseNativeEffects() async {
    try {
      await _fxChannel.invokeMethod('release');
      _activeSessionId = 0;
    } on PlatformException catch (e) {
      lastNativeError = '${e.code}: ${e.message ?? 'Could not release Android audio effects'}';
    } catch (e) {
      lastNativeError = e.toString();
    }
  }

  static Future<void> syncToNative({int? sessionId}) async {
    try {
      final targetSessionId = sessionId ?? 0;
      // Android AudioEffect instances must be attached to the active just_audio
      // session. Recreate them only when that session changes.
      if (targetSessionId > 0 && targetSessionId != _activeSessionId) {
        await _fxChannel.invokeMethod('init', {'sessionId': targetSessionId});
        _activeSessionId = targetSessionId;
        final status = await _fxChannel.invokeMapMethod<String, bool>('getAudioFxStatus');
        if (status != null) {
          unavailableNativeEffects = status.entries
              .where((entry) => entry.value != true)
              .map((entry) => entry.key)
              .toSet();
        }
      }
      if (targetSessionId <= 0) {
        lastNativeError = 'Waiting for Android audio session';
        return;
      }
      await _fxChannel.invokeMethod('setBands', {'bands': bands});
      await _fxChannel.invokeMethod('setBassBoost', {'strength': bassBoost});
      // Virtualizer is optional and device-dependent. Its failure must not stop
      // Equalizer, BassBoost, or Reverb from being synchronized.
      try {
        await _fxChannel.invokeMethod('setVirtualizer', {'strength': virtualizer});
        unavailableNativeEffects.remove('virtualizer');
      } on PlatformException {
        unavailableNativeEffects.add('virtualizer');
      }
      await _fxChannel.invokeMethod('setReverb', {'preset': reverbIndex});
      await _fxChannel.invokeMethod('setEnabled', {'enabled': enabled});
      lastNativeError = unavailableNativeEffects.isEmpty
          ? null
          : 'Not supported by Android: ${unavailableNativeEffects.join(', ')}';
    } on PlatformException catch (e) {
      lastNativeError = '${e.code}: ${e.message ?? 'Android audio effect error'}';
    } catch (e) {
      lastNativeError = e.toString();
    }
  }
  

  static void showSheet(BuildContext context, Color accent, {int? audioSessionId}) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xE6000000),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (_) => StatefulBuilder(
        builder: (ctx, setModal) {
          final presetKeys = ['Custom', ...presets.keys];
          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(18, 14, 18, 22),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      IconButton(
                        icon: const Icon(Icons.chevron_left_rounded, color: Colors.white),
                        onPressed: () => Navigator.pop(ctx),
                      ),
                      const Text(
                        'Equalizer',
                        style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Colors.white),
                      ),
                      const Spacer(),
                      Text(
                        enabled ? 'ON' : 'OFF',
                        style: TextStyle(
                          color: enabled ? accent : Colors.white54,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Switch(
                        value: enabled,
                        activeColor: accent,
                        onChanged: _toggleBusy ? null : (v) async {
                          // Keep the current music-player route and playback
                          // untouched while switching effects. Serialize rapid
                          // taps so an OFF transition cannot overlap an ON one.
                          _toggleBusy = true;
                          setModal(() => enabled = v);
                          try {
                            await saveAndApply(audioSessionId: audioSessionId);
                            if (!v) await releaseNativeEffects();
                          } finally {
                            _toggleBusy = false;
                            if (ctx.mounted) setModal(() {});
                          }
                        },
                      ),
                    ],
                  ),
                  if (lastNativeError != null) ...[
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Text(
                        lastNativeError!,
                        style: const TextStyle(color: Colors.orangeAccent, fontSize: 11),
                      ),
                    ),
                  ],
                  const SizedBox(height: 8),
                  SizedBox(
                    height: 38,
                    child: ListView.separated(
                      scrollDirection: Axis.horizontal,
                      itemCount: presetKeys.length,
                      separatorBuilder: (_, __) => const SizedBox(width: 8),
                      itemBuilder: (_, i) {
                        final pName = presetKeys[i];
                        final selected = preset == pName;
                        return ChoiceChip(
                          label: Text(pName),
                          selected: selected,
                          selectedColor: accent,
                          backgroundColor: Colors.white10,
                          labelStyle: TextStyle(
                            color: selected ? Colors.black : Colors.white,
                            fontWeight: selected ? FontWeight.bold : FontWeight.normal,
                          ),
                          onSelected: (_) async {
                            if (pName == 'Custom') {
                              setModal(() => preset = 'Custom');
                              await saveAndApply(audioSessionId: audioSessionId);
                            } else {
                              await selectPreset(pName, audioSessionId: audioSessionId);
                              setModal(() {});
                            }
                          },
                        );
                      },
                    ),
                  ),
                  const SizedBox(height: 18),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    children: List.generate(5, (i) {
                      return Column(
                        children: [
                          SizedBox(
                            height: 155,
                            child: RotatedBox(
                              quarterTurns: -1,
                              child: SliderTheme(
                                data: SliderTheme.of(ctx).copyWith(
                                  trackHeight: 3,
                                  thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 8),
                                ),
                                child: Slider(
                                  min: -12.0,
                                  max: 12.0,
                                  value: bands[i].clamp(-12.0, 12.0),
                                  activeColor: enabled ? accent : Colors.white38,
                                  inactiveColor: Colors.white24,
                                  onChanged: (v) async {
                                    setModal(() {
                                      bands[i] = v;
                                      preset = 'Custom';
                                    });
                                    await saveAndApply(audioSessionId: audioSessionId);
                                  },
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            bandLabels[i],
                            style: const TextStyle(fontSize: 11, color: Colors.white70),
                          ),
                        ],
                      );
                    }),
                  ),
                  const SizedBox(height: 12),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text('Reverb', style: TextStyle(color: Colors.white70, fontSize: 14)),
                      DropdownButton<int>(
                        value: reverbIndex,
                        dropdownColor: const Color(0xE6000000),
                        underline: const SizedBox.shrink(),
                        items: List.generate(
                          reverbNames.length,
                          (i) => DropdownMenuItem(
                            value: i,
                            child: Text(
                              reverbNames[i],
                              style: TextStyle(color: i == 0 ? Colors.white70 : accent),
                            ),
                          ),
                        ),
                        onChanged: (val) async {
                          if (val == null) return;
                          setModal(() => reverbIndex = val);
                          await saveAndApply(audioSessionId: audioSessionId);
                        },
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'BassBooster (${(bassBoost * 100).round()}%)',
                              style: const TextStyle(fontSize: 12, color: Colors.white70),
                            ),
                            Slider(
                              min: 0.0,
                              max: 1.0,
                              value: bassBoost,
                              activeColor: accent,
                              inactiveColor: Colors.white24,
                              onChanged: (v) async {
                                setModal(() => bassBoost = v);
                                await saveAndApply(audioSessionId: audioSessionId);
                              },
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Virtualizer (${(virtualizer * 100).round()}%)',
                              style: const TextStyle(fontSize: 12, color: Colors.white70),
                            ),
                            Slider(
                              min: 0.0,
                              max: 1.0,
                              value: virtualizer,
                              activeColor: accent,
                              inactiveColor: Colors.white24,
                              onChanged: (v) async {
                                setModal(() => virtualizer = v);
                                await saveAndApply(audioSessionId: audioSessionId);
                              },
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}


// Video Equalizer is intentionally separate from the Android music Equalizer.
// It applies MPV/FFmpeg audio filters only to the current video Player.
class PlayitVideoEqualizerController {
  static bool enabled = false;
  static String preset = 'Normal';
  static List<double> bands = [0, 0, 0, 0, 0];
  static double bassBoost = 0;
  static double virtualizer = 0;
  static int reverbIndex = 0;
  static String? lastApplyError;
  static const List<String> reverbNames = ['None', 'Small Room', 'Medium Room', 'Large Room', 'Medium Hall', 'Large Hall', 'Plate'];
  static const List<int> frequencies = [60, 230, 910, 3600, 14000];
  static const List<String> labels = ['60Hz', '230Hz', '910Hz', '3.6kHz', '14kHz'];

  static Future<void> load() async {
    final p = await SharedPreferences.getInstance();
    enabled = p.getBool('video_eq_enabled') ?? false;
    preset = p.getString('video_eq_preset') ?? 'Normal';
    bassBoost = (p.getDouble('video_eq_bass') ?? 0).clamp(0.0, 1.0).toDouble();
    virtualizer = (p.getDouble('video_eq_virtualizer') ?? 0).clamp(0.0, 1.0).toDouble();
    reverbIndex = (p.getInt('video_eq_reverb') ?? 0).clamp(0, reverbNames.length - 1).toInt();
    final raw = p.getStringList('video_eq_bands');
    if (raw != null && raw.length == 5) {
      bands = raw.map((v) => (double.tryParse(v) ?? 0).clamp(-12.0, 12.0).toDouble()).toList();
    }
  }

  static Future<void> save(Player player) async {
    final p = await SharedPreferences.getInstance();
    await p.setBool('video_eq_enabled', enabled);
    await p.setString('video_eq_preset', preset);
    await p.setDouble('video_eq_bass', bassBoost);
    await p.setDouble('video_eq_virtualizer', virtualizer);
    await p.setInt('video_eq_reverb', reverbIndex);
    await p.setStringList('video_eq_bands', bands.map((v) => v.toStringAsFixed(2)).toList());
    await apply(player);
  }

  static Future<void> apply(Player player) async {
    if (player.platform is! NativePlayer) return;
    final nativePlayer = player.platform as NativePlayer;
    if (!enabled) {
      await nativePlayer.setProperty('af', '');
      return;
    }

    final filters = <String>[];
    for (var i = 0; i < bands.length; i++) {
      final gain = bands[i].clamp(-12.0, 12.0).toDouble();
      if (gain.abs() >= 0.05) {
        filters.add('equalizer=f=${frequencies[i]}:width_type=o:width=1:g=${gain.toStringAsFixed(2)}');
      }
    }
    if (bassBoost > 0.001) {
      filters.add('bass=f=80:width_type=o:width=1:g=${(bassBoost * 12).toStringAsFixed(2)}');
    }
    if (virtualizer > 0.001) {
      filters.add('extrastereo=m=${(1.0 + virtualizer).toStringAsFixed(2)}');
    }
    if (reverbIndex > 0) {
      final delay = 35 + (reverbIndex * 25);
      final decay = (0.20 + reverbIndex * 0.08).clamp(0.0, 0.75).toDouble();
      filters.add('aecho=0.8:0.88:$delay:${decay.toStringAsFixed(2)}');
    }

    // Apply filters one at a time. A single unavailable FFmpeg filter must not
    // take down the entire audio chain. If the final chain still fails, clear
    // it explicitly so MPV can return to the original unfiltered audio.
    final accepted = <String>[];
    final rejected = <String>[];
    try {
      await nativePlayer.setProperty('af', '');
      for (final filter in filters) {
        final candidate = [...accepted, filter];
        final candidateValue = 'lavfi=[${candidate.join(',')}]';
        try {
          await nativePlayer.setProperty('af', candidateValue);
          accepted.add(filter);
        } catch (_) {
          rejected.add(filter.split('=').first);
        }
      }
      // Re-apply the final supported chain, or clear all filters when none work.
      await nativePlayer.setProperty(
        'af',
        accepted.isEmpty ? '' : 'lavfi=[${accepted.join(',')}]',
      );
      lastApplyError = rejected.isEmpty
          ? null
          : 'Unsupported video audio filter(s): ${rejected.join(', ')}';
    } catch (e) {
      // Critical fallback: never leave a failed filter chain attached to playback.
      try {
        await nativePlayer.setProperty('af', '');
        lastApplyError = 'Equalizer unavailable; original audio restored. $e';
      } catch (clearError) {
        lastApplyError = 'Audio filter failed and could not be cleared: $clearError';
      }
    }
  }


  static Future<void> selectPreset(String name, Player player) async {
    final values = PlayitEqualizerController.presets[name];
    if (values != null) bands = List<double>.from(values);
    preset = name;
    await save(player);
  }
  static void showSheet(BuildContext context, Color accent, Player player) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xE6000000),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (_) => StatefulBuilder(
        builder: (ctx, setModal) {
          final presetKeys = ['Custom', ...PlayitEqualizerController.presets.keys];
          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(18, 14, 18, 22),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      IconButton(
                        icon: const Icon(Icons.chevron_left_rounded, color: Colors.white),
                        onPressed: () => Navigator.pop(ctx),
                      ),
                      const Text(
                        'Equalizer',
                        style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Colors.white),
                      ),
                      const Spacer(),
                      Text(
                        enabled ? 'ON' : 'OFF',
                        style: TextStyle(
                          color: enabled ? accent : Colors.white54,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Switch(
                        value: enabled,
                        activeColor: accent,
                        onChanged: (v) async {
                          setModal(() => enabled = v);
                          await save(player);
                        },
                      ),
                    ],
                  ),
                  if (lastApplyError != null) ...[
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Text(
                        'Video audio filter: ${lastApplyError!}',
                        style: const TextStyle(color: Colors.orangeAccent, fontSize: 11),
                      ),
                    ),
                  ],
                  const SizedBox(height: 8),
                  SizedBox(
                    height: 38,
                    child: ListView.separated(
                      scrollDirection: Axis.horizontal,
                      itemCount: presetKeys.length,
                      separatorBuilder: (_, __) => const SizedBox(width: 8),
                      itemBuilder: (_, i) {
                        final pName = presetKeys[i];
                        final selected = preset == pName;
                        return ChoiceChip(
                          label: Text(pName),
                          selected: selected,
                          selectedColor: accent,
                          backgroundColor: Colors.white10,
                          labelStyle: TextStyle(
                            color: selected ? Colors.black : Colors.white,
                            fontWeight: selected ? FontWeight.bold : FontWeight.normal,
                          ),
                          onSelected: (_) async {
                            if (pName == 'Custom') {
                              setModal(() => preset = 'Custom');
                              await save(player);
                            } else {
                              await selectPreset(pName, player);
                              setModal(() {});
                            }
                          },
                        );
                      },
                    ),
                  ),
                  const SizedBox(height: 18),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    children: List.generate(5, (i) {
                      return Column(
                        children: [
                          SizedBox(
                            height: 155,
                            child: RotatedBox(
                              quarterTurns: -1,
                              child: SliderTheme(
                                data: SliderTheme.of(ctx).copyWith(
                                  trackHeight: 3,
                                  thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 8),
                                ),
                                child: Slider(
                                  min: -12.0,
                                  max: 12.0,
                                  value: bands[i].clamp(-12.0, 12.0).toDouble(),
                                  activeColor: enabled ? accent : Colors.white38,
                                  inactiveColor: Colors.white24,
                                  onChanged: (v) async {
                                    setModal(() {
                                      bands[i] = v;
                                      preset = 'Custom';
                                    });
                                    await save(player);
                                  },
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            labels[i],
                            style: const TextStyle(fontSize: 11, color: Colors.white70),
                          ),
                        ],
                      );
                    }),
                  ),
                  const SizedBox(height: 12),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text('Reverb', style: TextStyle(color: Colors.white70, fontSize: 14)),
                      DropdownButton<int>(
                        value: reverbIndex,
                        dropdownColor: const Color(0xE6000000),
                        underline: const SizedBox.shrink(),
                        items: List.generate(
                          reverbNames.length,
                          (i) => DropdownMenuItem(
                            value: i,
                            child: Text(
                              reverbNames[i],
                              style: TextStyle(color: i == 0 ? Colors.white70 : accent),
                            ),
                          ),
                        ),
                        onChanged: (val) async {
                          if (val == null) return;
                          setModal(() => reverbIndex = val);
                          await save(player);
                        },
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'BassBooster (${(bassBoost * 100).round()}%)',
                              style: const TextStyle(fontSize: 12, color: Colors.white70),
                            ),
                            Slider(
                              min: 0.0,
                              max: 1.0,
                              value: bassBoost,
                              activeColor: accent,
                              inactiveColor: Colors.white24,
                              onChanged: (v) async {
                                setModal(() => bassBoost = v);
                                await save(player);
                              },
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Virtualizer (${(virtualizer * 100).round()}%)',
                              style: const TextStyle(fontSize: 12, color: Colors.white70),
                            ),
                            Slider(
                              min: 0.0,
                              max: 1.0,
                              value: virtualizer,
                              activeColor: accent,
                              inactiveColor: Colors.white24,
                              onChanged: (v) async {
                                setModal(() => virtualizer = v);
                                await save(player);
                              },
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

class AppVideoWallpaperView extends StatefulWidget {
  final String path;
  const AppVideoWallpaperView({super.key, required this.path});
  @override
  State<AppVideoWallpaperView> createState() => AppVideoWallpaperViewState();
}

class AppVideoWallpaperViewState extends State<AppVideoWallpaperView>
    with WidgetsBindingObserver {
  late final Player _player;
  late final VideoController _controller;
  bool _opening = false;
  bool _disposed = false;
  StreamSubscription<ja.PlayerState>? _musicStateSubscription;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    GlobalAudio.appWallpaperMuted.addListener(_applyWallpaperVolume);
    GlobalAudio.currentTitle.addListener(_applyWallpaperVolume);
    GlobalAudio.videoPlaybackActive.addListener(_applyWallpaperVolume);
    _player = Player();
    _controller = VideoController(_player);
    _musicStateSubscription = GlobalAudio.player.playerStateStream.listen((_) {
      unawaited(_applyWallpaperVolume());
    });
    _startLoop();
  }

  Future<void> _applyWallpaperVolume() async {
    if (_disposed) return;
    try {
      await _player.setVolume(
        (GlobalAudio.appWallpaperMuted.value ||
                GlobalAudio.currentTitle.value != null ||
                GlobalAudio.videoPlaybackActive.value)
            ? 0
            : 100,
      );
    } catch (error) {
      debugPrint('PLAYit Pro wallpaper volume update failed: $error');
    }
  }

  Future<void> _startLoop() async {
    if (_opening || _disposed) return;
    _opening = true;
    try {
      await _player.setVolume(
        (GlobalAudio.appWallpaperMuted.value ||
                GlobalAudio.currentTitle.value != null ||
                GlobalAudio.videoPlaybackActive.value)
            ? 0
            : 100,
      );
      await _player.setPlaylistMode(PlaylistMode.loop);
      await _player.open(Media(widget.path), play: true);
    } catch (error) {
      debugPrint('PLAYit Pro app video wallpaper failed: $error');
    } finally {
      _opening = false;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      // Stop rendering/audio while the app is not visible. The same player is
      // retained so it can resume without requiring an app restart.
      unawaited(_player.pause());
    } else if (state == AppLifecycleState.resumed) {
      // media_kit may pause its texture when Android backgrounds the Activity.
      // Explicitly re-apply volume and resume the existing looping player.
      Future<void>.delayed(const Duration(milliseconds: 350), () async {
        if (!mounted || _disposed ||
            WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) return;
        await _applyWallpaperVolume();
        try {
          if (!_player.state.playing) await _player.play();
        } catch (error) {
          debugPrint('PLAYit Pro app video wallpaper resume failed: $error');
          // Re-open only if the native player lost its media after backgrounding.
          if (!_disposed && !_opening) await _startLoop();
        }
      });
    }
  }

  @override
  void dispose() {
    _disposed = true;
    WidgetsBinding.instance.removeObserver(this);
    GlobalAudio.appWallpaperMuted.removeListener(_applyWallpaperVolume);
    GlobalAudio.currentTitle.removeListener(_applyWallpaperVolume);
    GlobalAudio.videoPlaybackActive.removeListener(_applyWallpaperVolume);
    _musicStateSubscription?.cancel();
    _player.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Video(
        controller: _controller,
        fit: BoxFit.cover,
        controls: NoVideoControls,
      );
}


class AppWallpaperBackground extends StatefulWidget {
  final String? wall;
  final double opacity;
  final double blur;
  final Widget child;

  const AppWallpaperBackground({
    super.key,
    required this.wall,
    required this.opacity,
    required this.blur,
    required this.child,
  });

  @override
  State<AppWallpaperBackground> createState() => _AppWallpaperBackgroundState();
}

class _AppWallpaperBackgroundState extends State<AppWallpaperBackground> {
  Route<dynamic>? _route;
  late final void Function(bool) _routeListener = (keepWallpaper) {
    if (mounted && _showWallpaper != keepWallpaper) {
      setState(() => _showWallpaper = keepWallpaper);
    }
  };
  bool _showWallpaper = true;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of(context);
    if (route != _route) {
      if (_route != null) playitRouteObserver.unsubscribe(_route!, _routeListener);
      _route = route;
      if (route != null) {
        playitRouteObserver.subscribe(route, _routeListener);
        _showWallpaper = route.isCurrent;
      }
    }
  }

  @override
  void dispose() {
    if (_route != null) playitRouteObserver.unsubscribe(_route!, _routeListener);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<String?>(
      valueListenable: GlobalAudio.appWallpaperVideoPath,
      builder: (_, videoPath, __) {
        final validVideo = videoPath != null && File(videoPath).existsSync();
        final validImage = !validVideo && widget.wall != null && File(widget.wall!).existsSync();
        return Stack(
          fit: StackFit.expand,
          children: [
            if (validVideo && _showWallpaper)
              AppVideoWallpaperView(key: ValueKey(videoPath), path: videoPath!)
            else if (validImage && _showWallpaper)
              Image(
                image: ResizeImage(FileImage(File(widget.wall!)), width: 1080),
                fit: BoxFit.cover,
                filterQuality: FilterQuality.low,
              )
            else
              const ColoredBox(color: Color(0xE6000000)),
            if (_showWallpaper)
              BackdropFilter(
                filter: ImageFilter.blur(sigmaX: widget.blur, sigmaY: widget.blur),
                child: ColoredBox(
                  color: Colors.black.withValues(
                    alpha: (validVideo || validImage) ? widget.opacity : 0.0,
                  ),
                ),
              ),
            widget.child,
          ],
        );
      },
    );
  }
}

class GlobalAudio {
  static final ja.AudioPlayer player = ja.AudioPlayer();
  static final ValueNotifier<AssetEntity?> currentSong = ValueNotifier<AssetEntity?>(null);
  // Also tracks private files, which are not represented by AssetEntity.
  static final ValueNotifier<String?> currentTitle = ValueNotifier<String?>(null);
  static final ValueNotifier<bool> isPrivateTrack = ValueNotifier<bool>(false);
  static List<AssetEntity> queue = [];
  static int index = 0;
  static int playMode = 0; // 0: loop all, 1: loop one, 2: shuffle
  static String? wallPath;
  static final ValueNotifier<String?> appWallpaperVideoPath = ValueNotifier<String?>(null);
  // Live wallpaper audio is muted by default; the user can explicitly enable it.
  static final ValueNotifier<bool> appWallpaperMuted = ValueNotifier<bool>(true);
  // True while a foreground video player is actively playing.
  static final ValueNotifier<bool> videoPlaybackActive = ValueNotifier<bool>(false);
  // Secondary screens temporarily take over the wallpaper surface.
  static final ValueNotifier<bool> wallpaperScreenActive = ValueNotifier<bool>(false);
  // Per-song looping video artwork; paths are persisted by the library UI.
  static final Map<String, String> songVideoCovers = <String, String>{};
  static final ValueNotifier<int> songVideoCoverRevision = ValueNotifier<int>(0);
  // Dedicated artwork for Android media controls; falls back to the app wallpaper.
  static String? mediaControlWallPath;
  static double opacity = 0.55;
  static double blur = 0.0;
  static bool eqEnabled = false;
  static List<double> eqBands = [0.0, 0.0, 0.0, 0.0, 0.0];
  static Timer? sleepTimer;
  static int sleepMode = 0;
  static final ValueNotifier<int> sleepRemainingSec = ValueNotifier<int>(0);
  static bool _listenerAttached = false;

  static void initListener() {
    if (_listenerAttached) return;
    _listenerAttached = true;
    player.androidAudioSessionIdStream.listen((sessionId) {
      if (sessionId != null && sessionId > 0) {
        PlayitEqualizerController.saveAndApply(audioSessionId: sessionId);
      }
    });
    player.currentIndexStream.listen((idx) {
      if (idx != null && idx >= 0 && idx < queue.length) {
        index = idx;
        currentSong.value = queue[idx];
        currentTitle.value = queue[idx].title ?? 'Unknown Track';
        isPrivateTrack.value = false;
      }
    });
    player.processingStateStream.listen((state) {
      if (state == ja.ProcessingState.completed && playMode == 0) {
        next();
      }
    });
  }

  static Future<void> loadSavedSettings() async {
    final p = await SharedPreferences.getInstance();
    playMode = p.getInt('aud_play_mode') ?? 0;
    await PlayitEqualizerController.load();
    eqEnabled = PlayitEqualizerController.enabled;
    eqBands = List<double>.from(PlayitEqualizerController.bands);
  }

  static Future<void> savePlayMode() async {
    final p = await SharedPreferences.getInstance();
    await p.setInt('aud_play_mode', playMode);
  }

  static Future<void> applyEqualizer() async {
    PlayitEqualizerController.enabled = eqEnabled;
    PlayitEqualizerController.bands = List<double>.from(eqBands);
    await PlayitEqualizerController.saveAndApply(
      audioSessionId: player.androidAudioSessionId,
    );
  }

  static Future<void> playList(List<AssetEntity> list, int idx) async {
    if (list.isEmpty || idx < 0 || idx >= list.length) return;
    initListener();
    queue = list;
    index = idx;
    final song = list[idx];
    currentSong.value = song;
    currentTitle.value = song.title ?? 'Unknown Track';
    isPrivateTrack.value = false;
    final f = await song.originFile ?? await song.file;
    if (f == null) return;

    Uri? defaultArtUri;
    final artworkPath = mediaControlWallPath ?? wallPath;
    if (artworkPath != null && File(artworkPath).existsSync()) {
      defaultArtUri = Uri.file(artworkPath);
    }

    final sources = <ja.AudioSource>[];
    int validInitialIdx = 0;
    for (int i = 0; i < list.length; i++) {
      final s = list[i];
      final sf = (i == idx) ? f : (await s.originFile ?? await s.file);
      if (sf != null) {
        if (i == idx) validInitialIdx = sources.length;
        // The selected app wallpaper is the media-session artwork on Android.
        // Per-song cover art remains available inside the app UI only.
        final itemArt = defaultArtUri;
        sources.add(
          ja.AudioSource.uri(
            Uri.file(sf.path),
            tag: MediaItem(
              id: s.id,
              album: 'PLAYit Pro',
              title: s.title ?? 'Unknown Track',
              artist: 'PLAYit Pro',
              duration: s.duration > 0 ? Duration(seconds: s.duration) : null,
              artUri: itemArt,
            ),
          ),
        );
      }
    }
    if (sources.isEmpty) return;
    await player.setAudioSource(
      ja.ConcatenatingAudioSource(children: sources),
      initialIndex: validInitialIdx,
    );
    await player.setLoopMode(playMode == 1 ? ja.LoopMode.one : ja.LoopMode.all);
    await player.setShuffleModeEnabled(playMode == 2);
    await applyEqualizer();
    unawaited(player.play().catchError((Object error) {
      debugPrint('PLAYit Pro: playback failed: $error');
    }));
  }

  static Future<void> refreshNotificationArtwork() async {
    if (queue.isEmpty) return;

    final current = (player.currentIndex ?? index).clamp(0, queue.length - 1).toInt();
    final wasPlaying = player.playing;
    final position = player.position;

    Uri? wallpaperArt;
    final wallpaper = mediaControlWallPath ?? wallPath;
    if (wallpaper != null && await File(wallpaper).exists()) {
      wallpaperArt = Uri.file(wallpaper);
    }

    final sources = <ja.AudioSource>[];
    var selectedIndex = 0;
    for (var i = 0; i < queue.length; i++) {
      final song = queue[i];
      final file = await song.originFile ?? await song.file;
      if (file == null) continue;
      if (i == current) selectedIndex = sources.length;
      sources.add(
        ja.AudioSource.uri(
          Uri.file(file.path),
          tag: MediaItem(
            id: song.id,
            album: 'PLAYit Pro',
            title: song.title ?? 'Unknown Track',
            artist: 'PLAYit Pro',
            duration: song.duration > 0 ? Duration(seconds: song.duration) : null,
            artUri: wallpaperArt,
          ),
        ),
      );
    }

    if (sources.isEmpty) return;
    await player.pause();
    await player.setAudioSource(
      ja.ConcatenatingAudioSource(children: sources),
      initialIndex: selectedIndex,
    );
    await player.setLoopMode(playMode == 1 ? ja.LoopMode.one : ja.LoopMode.all);
    await player.setShuffleModeEnabled(playMode == 2);
    await applyEqualizer();
    await player.seek(position);
    if (wasPlaying) {
      await player.play();
    }
  }

  static Future<void> playPrivateFile(File file, String title) async {
    if (!await file.exists()) throw Exception('Private media file not found');
    initListener();
    // Private files live outside MediaStore, so the mini-player tracks their title separately.
    queue = [];
    index = 0;
    currentSong.value = null;
    currentTitle.value = title;
    isPrivateTrack.value = true;
    try {
      await player.setAudioSource(
        ja.AudioSource.uri(
          Uri.file(file.path),
          tag: MediaItem(
            id: file.path,
            album: 'PLAYit Pro - Privacy Folder',
            title: title,
            artist: 'PLAYit Pro',
          ),
        ),
      );
      await player.setLoopMode(ja.LoopMode.off);
      await player.setShuffleModeEnabled(false);
      await player.play();
    } catch (_) {
      currentTitle.value = null;
      isPrivateTrack.value = false;
      rethrow;
    }
  }

  static bool _isStopAndCloseRunning = false;

  static Future<void> stopAndClose() async {
    if (_isStopAndCloseRunning) return;
    _isStopAndCloseRunning = true;
    sleepTimer?.cancel();
    sleepTimer = null;
    sleepMode = 0;
    sleepRemainingSec.value = 0;

    try {
      // Close the mini-player without tearing down the Android media session.
      // In particular, do not seek or call stop() during the same frame that
      // removes the mini-player: both operations can trigger an audio-session
      // transition on some Android builds. Playback is paused; the next song
      // selection replaces the prepared source normally.
      if (player.playing) {
        await player.pause();
      }
    } catch (error) {
      debugPrint('PLAYit Pro: audio stop failed: $error');
    } finally {
      queue = [];
      index = 0;
      currentSong.value = null;
      currentTitle.value = null;
      isPrivateTrack.value = false;
      _isStopAndCloseRunning = false;
    }
  }

  static void next() {
    if (queue.isEmpty) return;
    if (player.hasNext) {
      player.seekToNext();
    } else if (playMode == 2) {
      playList(queue, Random().nextInt(queue.length));
    } else {
      playList(queue, (index + 1) % queue.length);
    }
  }

  static void prev() {
    if (queue.isEmpty) return;
    if (player.hasPrevious) {
      player.seekToPrevious();
    } else {
      playList(queue, (index - 1 + queue.length) % queue.length);
    }
  }

  static void setSleepTimer(int mins) {
    sleepTimer?.cancel();
    sleepMode = mins;
    if (mins > 0) {
      sleepRemainingSec.value = mins * 60;
      sleepTimer = Timer.periodic(const Duration(seconds: 1), (t) {
        if (sleepRemainingSec.value <= 1) {
          t.cancel();
          player.pause();
          sleepMode = 0;
          sleepRemainingSec.value = 0;
        } else {
          sleepRemainingSec.value--;
        }
      });
    } else {
      sleepRemainingSec.value = 0;
    }
  }
}


/// Bridges the existing just_audio player to Android's media session.
/// This is the single owner of notification and lock-screen state.
class PlayitAudioHandler extends BaseAudioHandler with QueueHandler, SeekHandler {
  final ja.AudioPlayer _player = GlobalAudio.player;

  PlayitAudioHandler() {
    _player.playbackEventStream.listen(
      _broadcastPlaybackState,
      onError: (Object error, StackTrace stackTrace) {
        playbackState.add(
          playbackState.value.copyWith(
            playing: false,
            processingState: AudioProcessingState.error,
          ),
        );
      },
    );

    _player.sequenceStateStream.listen((sequenceState) {
      final sequence = sequenceState?.sequence ?? [];
      final items = sequence
          .map((source) => source.tag)
          .whereType<MediaItem>()
          .toList(growable: false);
      queue.add(items);

      final currentTag = sequenceState?.currentSource?.tag;
      if (currentTag is MediaItem) {
        mediaItem.add(currentTag);
      }
    });

    _player.currentIndexStream.listen((index) {
      final sequence = _player.sequence ?? [];
      if (index != null && index >= 0 && index < sequence.length) {
        final tag = sequence[index].tag;
        if (tag is MediaItem) mediaItem.add(tag);
      }
    });
  }

  void _broadcastPlaybackState(ja.PlaybackEvent event) {
    final processingState = switch (_player.processingState) {
      ja.ProcessingState.idle => AudioProcessingState.idle,
      ja.ProcessingState.loading => AudioProcessingState.loading,
      ja.ProcessingState.buffering => AudioProcessingState.buffering,
      ja.ProcessingState.ready => AudioProcessingState.ready,
      ja.ProcessingState.completed => AudioProcessingState.completed,
    };

    playbackState.add(
      PlaybackState(
        controls: [
          MediaControl.skipToPrevious,
          if (_player.playing) MediaControl.pause else MediaControl.play,
          MediaControl.skipToNext,
        ],
        systemActions: const {
          MediaAction.seek,
          MediaAction.seekForward,
          MediaAction.seekBackward,
        },
        androidCompactActionIndices: const [0, 1, 2],
        processingState: processingState,
        playing: _player.playing,
        updatePosition: _player.position,
        bufferedPosition: _player.bufferedPosition,
        speed: _player.speed,
        queueIndex: event.currentIndex,
      ),
    );
  }

  @override
  Future<void> play() => _player.play();

  @override
  Future<void> pause() => _player.pause();

  @override
  Future<void> seek(Duration position) => _player.seek(position);

  @override
  Future<void> skipToNext() async {
    if (_player.hasNext) {
      await _player.seekToNext();
    } else {
      GlobalAudio.next();
    }
  }

  @override
  Future<void> skipToPrevious() async {
    if (_player.hasPrevious) {
      await _player.seekToPrevious();
    } else {
      GlobalAudio.prev();
    }
  }

  @override
  Future<void> skipToQueueItem(int index) async {
    final sequence = _player.sequence ?? [];
    if (index >= 0 && index < sequence.length) {
      await _player.seek(Duration.zero, index: index);
    }
  }

  @override
  Future<void> stop() async {
    await GlobalAudio.stopAndClose();
  }
}

class SwipeVideoPlayer extends StatefulWidget {
  final List<AssetEntity> videos;
  final int initialIndex;
  final File? file;
  final String? title;
  final Color accent;
  final Set<String> favIds;
  final Function(String)? onToggleFav;
  final Map<String, String> songArts;

  const SwipeVideoPlayer({
    super.key,
    this.videos = const [],
    this.initialIndex = 0,
    this.file,
    this.title,
    required this.accent,
    this.favIds = const {},
    this.onToggleFav,
    this.songArts = const {},
  });

  @override
  State<SwipeVideoPlayer> createState() => _SwipeVideoPlayerState();
}

class _SwipeVideoPlayerState extends State<SwipeVideoPlayer> with WidgetsBindingObserver {
  late Player _player;
  late VideoController _videoCtrl;
  late int _idx;
  final TransformationController _zoomController = TransformationController();
  final Map<int, Offset> _zoomPointers = <int, Offset>{};
  double _pinchStartDistance = 0.0;
  double _pinchStartScale = 1.0;
  bool _isPinching = false;
  bool _pinchGestureInProgress = false;
  bool _showControls = true;
  bool _isLocked = false;
  bool _isLandscape = false;
  bool _playing = true;
  bool _isSeeking = false;
  bool _isSwipeSeeking = false;
  double _swipeStartX = 0;
  Duration _swipeBasePosition = Duration.zero;
  Duration _swipePreviewPosition = Duration.zero;
  Duration _pos = Duration.zero;
  Duration _dur = Duration.zero;
  double _speed = 1.0;
  BoxFit _fit = BoxFit.contain;
  int _loopMode = 2; // 0: shuffle, 1: loop one, 2: next, 3: random
  double _brightness = 0.5;
  double _brightnessBeforeNightMode = 0.5;
  double _volume = 0.5;
  bool _nightMode = false;
  double _audioSyncOffsetSec = 0.0;
  DateTime _lastPositionUiUpdate = DateTime.fromMillisecondsSinceEpoch(0);
  String? _externalSubtitleName;
  String? _gestureText;
  IconData? _gestureIcon;
  String? _toastMsg;
  Timer? _hideTimer;
  Timer? _toastTimer;
  Timer? _vidSleepTimer;
  int _vidSleepMode = 0;
  final List<StreamSubscription> _subsList = [];
  var _subs = [];
  
  
  String _subtitleText = '';
  String _rawSubtitleText = '';
  bool _hinglishSubtitleEnabled = false;
  OnDeviceTranslator? _hinglishTranslator;
  bool _hinglishFirstTranslationPending = true;
  final Map<String, String> _hinglishTranslationCache = <String, String>{};
  int _subtitleTranslationToken = 0;
  bool _hinglishPreparing = false;
  // Bumped whenever the video or subtitle selection changes, so a slow model
  // download cannot enable Hinglish for something the user has moved on from.
  int _hinglishRequestId = 0;
  final Set<String> _hinglishPrefetching = <String>{};
  // Translations still running, so dispose() can close the translator after them.
  final Set<Future<void>> _pendingTranslations = <Future<void>>{};
  // Blocks new translation calls as soon as this State starts disposing.
  bool _hinglishDisposing = false;
  bool _hinglishDiagnosticShowing = false;
  double _zoomScale = 1.0;
  int _zoomPercent = 100;
  bool _showZoomIndicator = false;
  Timer? _zoomIndicatorTimer;
  String _title = '';
  Set<String> _localFavIds = {};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _idx = widget.initialIndex;
    _localFavIds = Set<String>.from(widget.favIds);
    _player = Player();
    unawaited(_attachEmbeddedSubtitleObserver());
    if (_player.platform is NativePlayer) {
      // Allow mpv to select the device's supported hardware decoder (including 4K paths).
      // Actual maximum resolution and codecs still depend on the Android device and file codec.
      (_player.platform as NativePlayer).setProperty('hwdec', 'auto');
      (_player.platform as NativePlayer).setProperty('vd-lavc-dr', 'yes');
      // Give FFmpeg's MP4 demuxer more data/time to inspect files with
      // unusual or late-arriving MP4 metadata (some VidMate downloads).
      (_player.platform as NativePlayer).setProperty('demuxer-lavf-probesize', '33554432');
      (_player.platform as NativePlayer).setProperty('demuxer-lavf-analyzeduration', '20');
      (_player.platform as NativePlayer).setProperty('demuxer-max-bytes', '134217728');
    }
    _videoCtrl = VideoController(_player);
    _attachPlayerStreams();
    _initDeviceHardware();
    _loadVideo(_idx);
    _setControlsVisible(true);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive || state == AppLifecycleState.paused || state == AppLifecycleState.detached) {
      // Release the app-only override as soon as Android takes focus, so the
      // system brightness slider in Quick Settings remains available.
      unawaited(ScreenBrightness().resetApplicationScreenBrightness().catchError((_) {}));
    } else if (state == AppLifecycleState.resumed) {
      Future<void>.delayed(const Duration(milliseconds: 450), () async {
        if (!mounted) return;
        try {
          final systemValue = await ScreenBrightness().system;
          if (mounted) setState(() { _brightness = systemValue; _brightnessBeforeNightMode = systemValue; });
        } catch (_) {}
      });
    }
  }

  Future<void> _restoreOriginalVideoAudio() async {
    try {
      final platform = _player.platform;
      if (platform is NativePlayer) {
        await platform.setProperty('af', '');
      }
      await Future<void>.delayed(const Duration(milliseconds: 180));
      if (mounted) await _player.play();
      PlayitVideoEqualizerController.lastApplyError =
          'Video EQ filter failed; original audio was restored.';
    } catch (e) {
      PlayitVideoEqualizerController.lastApplyError =
          'Could not restore original video audio: $e';
    }
  }

  void _setControlsVisible(bool visible) {
    _hideTimer?.cancel();
    setState(() => _showControls = visible);
    if (visible) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
      _hideTimer = Timer(const Duration(seconds: 3), () {
        if (mounted && _playing && !_isSeeking) {
          _setControlsVisible(false);
        }
      });
    } else {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    }
  }

  void _onZoomPointerDown(PointerDownEvent event) {
    _zoomPointers[event.pointer] = event.position;
    if (_zoomPointers.length == 2 && !_isLocked) {
      final points = _zoomPointers.values.toList(growable: false);
      _pinchStartDistance = (points[0] - points[1]).distance;
      _pinchStartScale = _zoomController.value.getMaxScaleOnAxis().clamp(0.25, 4.0).toDouble();
      _isPinching = _pinchStartDistance > 0;
      _pinchGestureInProgress = _isPinching;
      _hideTimer?.cancel();
      _zoomIndicatorTimer?.cancel();
      if (_isPinching) setState(() { _showZoomIndicator = true; _zoomPercent = (_pinchStartScale * 100).round(); });
    }
  }

  void _onZoomPointerMove(PointerMoveEvent event) {
    if (!_zoomPointers.containsKey(event.pointer)) return;
    _zoomPointers[event.pointer] = event.position;
    if (!_isPinching || _isLocked || _zoomPointers.length < 2 || _pinchStartDistance <= 0) return;
    final points = _zoomPointers.values.take(2).toList(growable: false);
    final distance = (points[0] - points[1]).distance;
    // Recalculate from the scale and finger distance captured at gesture start.
    // This allows the scale to move both upward and downward during the same pinch.
    final targetScale = (_pinchStartScale * (distance / _pinchStartDistance)).clamp(0.25, 4.0).toDouble();
    _zoomScale = targetScale;
    _zoomController.value = Matrix4.identity()..scale(targetScale);
    if (mounted) setState(() { _showZoomIndicator = true; _zoomPercent = (targetScale * 100).round(); });
  }

  void _onZoomPointerEnd(PointerEvent event) {
    _zoomPointers.remove(event.pointer);
    if (_zoomPointers.isEmpty) _pinchGestureInProgress = false;
    if (_zoomPointers.length < 2) {
      _isPinching = false;
      _pinchStartDistance = 0.0;
      _pinchStartScale = _zoomController.value.getMaxScaleOnAxis().clamp(0.25, 4.0).toDouble();
      _zoomIndicatorTimer?.cancel();
      _zoomIndicatorTimer = Timer(const Duration(milliseconds: 850), () {
        if (mounted) setState(() => _showZoomIndicator = false);
      });
    }
  }

  // ---- Hindi -> Roman ------------------------------------------------------

  // Words whose everyday spelling differs from a letter-by-letter reading.
  static const Map<String, String> _romanWords = <String, String>{
    'है':'hai', 'हैं':'hain', 'नहीं':'nahi', 'में':'mein', 'मैं':'main',
    'यह':'yeh', 'ये':'ye', 'वह':'woh', 'वे':'woh', 'हूँ':'hoon', 'हूं':'hoon',
    'हाँ':'haan', 'हां':'haan', 'क्यों':'kyun', 'आ':'aa', 'आप':'aap',
    'वाला':'wala', 'वाली':'wali', 'वाले':'wale', 'वाह':'wah', 'वापस':'wapas',
    'तुम्हारा':'tumhara', 'तुम्हारी':'tumhari', 'तुम्हारे':'tumhare',
    'हमारा':'hamara', 'हमारी':'hamari', 'हमारे':'hamare',
    'हमें':'humein', 'तुम्हें':'tumhe', 'उन्हें':'unhe', 'इन्हें':'inhe',
    'मुझे':'mujhe', 'ज्यादा':'zyada', 'ज़्यादा':'zyada', 'बहुत':'bahut',
    'गए':'gaye', 'गई':'gayi', 'आए':'aaye', 'आई':'aayi',
    'लिए':'liye', 'दिए':'diye', 'किए':'kiye', 'चाहिए':'chahiye',
    'कह':'keh', 'रह':'reh', 'रहना':'rehna', 'कहना':'kehna',
    'यहाँ':'yahan', 'यहां':'yahan', 'वहाँ':'wahan', 'वहां':'wahan',
    'कहाँ':'kahan', 'कहां':'kahan', 'शहर':'shehar', 'पहले':'pehle',
    'पहला':'pehla', 'पहली':'pehli', 'बकवास':'bakwas', 'विश्वास':'vishwas',
    'दोस्तों':'doston', 'लोगों':'logon', 'डॉक्टर':'doctor',
    'हम':'hum', 'हमने':'humne', 'हमको':'humko', 'हमसे':'humse',
  };

  static const Map<String, String> _romanConsonants = <String, String>{
    'क':'k','ख':'kh','ग':'g','घ':'gh','ङ':'n','च':'ch','छ':'chh','ज':'j','झ':'jh','ञ':'n',
    'ट':'t','ठ':'th','ड':'d','ढ':'dh','ण':'n','त':'t','थ':'th','द':'d','ध':'dh','न':'n',
    'प':'p','फ':'ph','ब':'b','भ':'bh','म':'m','य':'y','र':'r','ल':'l','व':'v','श':'sh',
    'ष':'sh','स':'s','ह':'h','ळ':'l',
  };
  // Consonants followed by a nukta (dot below).
  static const Map<String, String> _romanNukta = <String, String>{
    'क':'q','ख':'kh','ग':'g','ज':'z','ड':'d','ढ':'dh','फ':'f',
  };
  static const Map<String, String> _romanVowels = <String, String>{
    'अ':'a','आ':'aa','इ':'i','ई':'ii','उ':'u','ऊ':'uu','ऋ':'ri','ए':'e','ऐ':'ai',
    'ओ':'o','औ':'au','ऑ':'o','ऍ':'e',
  };
  static const Map<String, String> _romanMatras = <String, String>{
    'ा':'aa','ि':'i','ी':'ii','ु':'u','ू':'uu','ृ':'ri','े':'e','ै':'ai',
    'ो':'o','ौ':'au','ॉ':'o','ॅ':'e',
  };

  String _romanizeHindiWord(String word) {
    final exception = _romanWords[word];
    if (exception != null) return exception;

    // Each unit is one syllable: consonant, vowel and optional nasal/h ending.
    // 'A' marks the unwritten vowel, which Hindi often leaves unpronounced.
    final consonants = <String>[];
    final vowels = <String>[];
    final endings = <String>[];
    void add(String consonant, String vowel) {
      consonants.add(consonant);
      vowels.add(vowel);
      endings.add('');
    }

    for (var i = 0; i < word.length; i++) {
      final ch = word[i];
      var consonant = _romanConsonants[ch];
      if (consonant != null) {
        if (i + 1 < word.length && word[i + 1] == '़') {
          consonant = _romanNukta[ch] ?? consonant;
          i++;
        }
        var vowel = 'A';
        if (i + 1 < word.length) {
          final matra = _romanMatras[word[i + 1]];
          if (matra != null) {
            vowel = matra;
            i++;
          } else if (word[i + 1] == '्') {
            vowel = '';
            i++;
          }
        }
        add(consonant, vowel);
      } else if (_romanVowels.containsKey(ch)) {
        add('', _romanVowels[ch]!);
      } else if ((ch == 'ं' || ch == 'ँ') && endings.isNotEmpty) {
        final next = i + 1 < word.length ? word[i + 1] : '';
        endings[endings.length - 1] =
            next.isNotEmpty && 'पफबभम'.contains(next) ? 'm' : 'n';
      } else if (ch == 'ः' && endings.isNotEmpty) {
        endings[endings.length - 1] = 'h';
      } else if (ch.codeUnitAt(0) >= 0x0966 && ch.codeUnitAt(0) <= 0x096F) {
        add('${ch.codeUnitAt(0) - 0x0966}', '');
      }
    }

    // Drop silent vowels: "करना" is "karna", not "karana".
    final last = vowels.length - 1;
    if (last > 0 && vowels[last] == 'A' && endings[last].isEmpty) vowels[last] = '';
    for (var i = last - 1; i > 0; i--) {
      if (vowels[i] == 'A' &&
          endings[i].isEmpty &&
          consonants[i].isNotEmpty &&
          vowels[i - 1].isNotEmpty &&
          endings[i - 1].isEmpty &&
          consonants[i + 1].isNotEmpty &&
          vowels[i + 1].isNotEmpty) {
        vowels[i] = '';
      }
    }

    final out = StringBuffer();
    for (var i = 0; i < vowels.length; i++) {
      var vowel = vowels[i];
      final wordEnd = i == last && endings[i].isEmpty;
      if (vowel == 'A') vowel = 'a';
      // "wala", "sawaal": Hinglish writes this sound with a w.
      final consonant =
          consonants[i] == 'v' && vowels[i] == 'aa' ? 'w' : consonants[i];
      if (vowel == 'aa' && wordEnd && (last > 0 || consonants[i].isNotEmpty)) vowel = 'a';
      if (vowel == 'ii') vowel = wordEnd ? 'i' : 'ee';
      if (vowel == 'uu') vowel = wordEnd ? 'u' : 'oo';
      out
        ..write(consonant)
        ..write(vowel)
        ..write(endings[i]);
    }
    return out.toString();
  }

  // ---- Formal Hindi -> conversational Hinglish -----------------------------

  // Applied to the Devanagari text, before romanization, so that matching does
  // not depend on spelling. Longer phrases come first. The substitutes keep the
  // grammatical gender of the word they replace wherever possible.
  static const Map<String, String> _casualHindi = <String, String>{
    'कृपया प्रतीक्षा करें':'please wait करो',
    'क्षमा कीजिए':'sorry', 'क्षमा करें':'sorry', 'माफ़ कीजिए':'sorry', 'माफ कीजिए':'sorry',
    'वास्तव में':'actually', 'इस प्रकार':'ऐसे', 'किस प्रकार':'कैसे',
    'के अतिरिक्त':'के अलावा', 'शामिल होने':'join करने', 'शामिल हो जाओ':'join करो',
    'किन्तु':'लेकिन', 'किंतु':'लेकिन', 'परन्तु':'लेकिन', 'परंतु':'लेकिन',
    'यदि':'अगर', 'अत्यधिक':'बहुत ज़्यादा', 'अधिक':'ज़्यादा', 'केवल':'सिर्फ',
    'कृपया':'please', 'धन्यवाद':'thanks', 'अवश्य':'ज़रूर', 'शीघ्र':'जल्दी',
    'प्रारंभ':'शुरू', 'आरंभ':'शुरू', 'समाप्त':'खत्म', 'पर्याप्त':'काफ़ी',
    'आवश्यकता':'ज़रूरत', 'आवश्यक':'ज़रूरी', 'सहायता':'help', 'समस्या':'problem',
    'प्रयास':'effort', 'समय':'time', 'प्रतीक्षा':'wait', 'चेतावनी':'warning', 'सक्रिय':'active',
    'संगठित':'organized', 'व्यवस्थित':'organized', 'शत्रु':'enemy', 'मित्र':'friend',
    'क्रोधित':'गुस्सा', 'क्रोध':'गुस्सा', 'भयभीत':'डरा हुआ', 'भय':'डर',
    'विचित्र':'अजीब', 'कठिन':'मुश्किल', 'स्थिति':'situation', 'शक्तिशाली':'powerful',
    'शक्ति':'power', 'मृत्यु':'मौत', 'सुरक्षा':'safety', 'रहस्य':'secret',
    'गुप्त':'secret', 'समूह':'group', 'महत्वपूर्ण':'important', 'निर्णय':'decision',
    'अनुमति':'permission', 'प्रश्न':'सवाल', 'असंभव':'impossible', 'संभव':'possible',
    // Prefer everyday English terms over Sanskritized vocabulary in anime dialogue.
    'मानव रूप':'human form', 'मानव':'human', 'मनुष्य':'human', 'मनुष्यों':'humans',
    'अन्य':'other', 'अनेक':'many', 'प्राणी':'creature', 'जीव':'creature',
    'पशु':'animal', 'जानवरों':'animals', 'जानवर':'animal', 'रूप':'form',
    'आकार':'form', 'शरीर':'body', 'स्वरूप':'form', 'प्रकार':'type',
    'अस्तित्व':'existence', 'उद्देश्य':'purpose', 'कारण':'reason', 'वास्तविकता':'reality',
    'असाधारण':'unusual', 'अद्भुत':'amazing', 'भयानक':'terrible', 'प्राचीन':'ancient',
    'वर्तमान':'current', 'भविष्य':'future', 'अतीत':'past', 'आक्रमण':'attack',
    'रक्षा':'protect', 'उपयोग':'use', 'प्राप्त':'get', 'प्रदान':'give',
    // Additional high-frequency formal/bookish Hindi terms. Keep common
    // conversational Hindi (मैं, तुम, क्या, है, नहीं, etc.) unchanged.
    'तथा':'and', 'एवं':'and', 'अथवा':'or', 'अन्यथा':'otherwise',
    'अतः':'so', 'इसलिए':'isliye', 'क्योंकि':'kyunki', 'फलस्वरूप':'as a result',
    'वस्तुतः':'actually', 'निश्चित रूप से':'definitely', 'निःसंदेह':'definitely',
    'कदापि':'never', 'सदैव':'hamesha', 'तत्काल':'right away',
    'तुरंत':'right away', 'विलंब':'delay', 'विलम्ब':'delay', 'पूर्व':'before',
    'पश्चात':'after', 'उपरांत':'after', 'संबंधित':'related', 'समस्त':'all',
    'संपूर्ण':'complete', 'पूर्णतः':'completely', 'विशेषतः':'especially',
    'विशेषकर':'especially', 'सामान्यतः':'usually', 'प्रायः':'usually',
    'अधिकांश':'most', 'अल्प':'few', 'न्यूनतम':'minimum', 'अधिकतम':'maximum',
    'प्रत्येक':'each', 'व्यक्ति':'person', 'व्यक्तियों':'people',
    'महिला':'woman', 'पुरुष':'man', 'बालक':'boy', 'बालिका':'girl',
    'युवक':'young man', 'युवती':'young woman', 'परिवार':'family',
    'आवश्यकता है':'need', 'अनिवार्य':'must', 'उचित':'right', 'अनुचित':'wrong',
    'उपयुक्त':'suitable', 'अनुपयुक्त':'not suitable', 'अपराध':'crime',
    'अपराधी':'criminal', 'दंड':'punishment', 'सजा':'punishment',
    'आदेश':'order', 'निर्देश':'instruction', 'सूचना':'information',
    'घोषणा':'announcement', 'निवेदन':'request', 'आग्रह':'request',
    'स्वीकार':'accept', 'अस्वीकार':'reject', 'अस्वीकृत':'rejected',
    'अनुमोदन':'approval', 'सहमति':'agreement', 'असहमति':'disagreement',
    'उपलब्ध':'available', 'अनुपलब्ध':'unavailable', 'सफलता':'success',
    'असफलता':'failure', 'विफल':'failed', 'प्रभावित':'affected',
    'प्रभाव':'effect', 'परिणाम':'result', 'निष्कर्ष':'conclusion',
    'प्रमाण':'proof', 'सबूत':'proof', 'सत्य':'truth', 'असत्य':'false',
    'झूठ':'lie', 'वास्तविक':'real', 'काल्पनिक':'fictional',
    'प्राकृतिक':'natural', 'अप्राकृतिक':'unnatural', 'संदेह':'doubt',
    'संदिग्ध':'suspicious', 'विश्वास':'trust', 'अविश्वास':'distrust',
    'आश्चर्य':'surprise', 'आश्चर्यजनक':'surprising', 'क्रूर':'cruel',
    'निर्दयी':'cruel', 'दयालु':'kind', 'साहसी':'brave', 'बहादुर':'brave',
    'निर्बल':'weak', 'दुर्बल':'weak', 'बलवान':'strong', 'सामर्थ्य':'ability',
    'क्षमता':'ability', 'कौशल':'skill', 'ज्ञान':'knowledge', 'बुद्धिमान':'smart',
    'मूर्ख':'fool', 'अज्ञानी':'ignorant', 'शत्रुता':'hostility',
    'मित्रता':'friendship', 'युद्ध':'war', 'संघर्ष':'fight', 'विजय':'victory',
    'पराजय':'defeat', 'स्वतंत्रता':'freedom', 'बंधन':' ಬಂಧन',
    'कारागार':'prison', 'कैद':'prison', 'कैदी':'prisoner',
    'आवश्यकतानुसार':'as needed', 'यथाशीघ्र':'as soon as possible',
    'कृत्रिम':'artificial', 'प्राचीनतम':'oldest', 'आधुनिक':'modern',
    'विकसित':'developed', 'विकास':'development', 'परिवर्तन':'change',
    'परिवर्तित':'changed', 'निर्माण':'creation', 'निर्मित':'created',
    'विनाश':'destruction', 'विनष्ट':'destroyed', 'उत्पन्न':'created',
    'उत्पत्ति':'origin', 'कार्यक्षेत्र':'field', 'प्रक्रिया':'process',
    'पद्धति':'method', 'व्यवहार':'behaviour', 'आचरण':'behaviour',
    'परिस्थिति':'situation', 'परिस्थितियाँ':'situations', 'घटना':'incident',
    'घटनाएँ':'incidents', 'स्थान':'place', 'क्षेत्र':'area', 'दिशा':'direction',
    'मार्ग':'way', 'उपाय':'solution', 'समाधान':'solution', 'विकल्प':'option',
    'चयन':'choice', 'उद्देश्यपूर्ण':'intentional', 'अनजाने में':'by accident',
    'जानबूझकर':'on purpose', 'सावधान':'careful', 'सावधानी':'care',
    'सुरक्षित':'safe', 'असुरक्षित':'unsafe', 'खतरनाक':'dangerous',
    'विनम्र':'polite', 'असभ्य':'rude', 'सम्मान':'respect', 'अपमान':'insult',
    'अपमानित':'insulted', 'प्रशंसा':'praise', 'आलोचना':'criticism',
    'अनुभव':'experience', 'अनुभूति':'feeling', 'भावना':'emotion',
    'विचार':'thought', 'कल्पना':'imagination', 'स्मृति':'memory',
    'याददाश्त':'memory', 'संदेश':'message', 'उत्तर':'answer', 'प्रत्युत्तर':'reply',
    'प्रतीत':'seem', 'दृश्य':'scene', 'अदृश्य':'invisible', 'दृष्टि':'sight',
    'श्रवण':'hearing', 'आवाज़':'voice', 'ध्वनि':'sound', 'उच्चारण':'pronunciation',
    'प्रवेश':'entry', 'निकास':'exit', 'आगमन':'arrival', 'प्रस्थान':'departure',
    'उपस्थिति':'presence', 'अनुपस्थिति':'absence', 'साक्षात्कार':'interview',
    'परिचय':'introduction', 'पहचान':'identity', 'अपरिचित':'unknown',
    'परिचित':'familiar', 'अचानक':'suddenly', 'क्रमशः':'one by one',
    'धीरे-धीरे':'slowly', 'अंततः':'finally', 'अंतिमतः':'finally',
  };

  // Formal "aap" to familiar "tum".
  static const Map<String, String> _casualYou = <String, String>{
    'आपका':'तुम्हारा', 'आपकी':'तुम्हारी', 'आपके':'तुम्हारे', 'आपको':'तुम्हें',
    'आपसे':'तुमसे', 'आपने':'तुमने', 'आप':'तुम',
    'कीजिए':'करो', 'कीजिये':'करो', 'दीजिए':'दो', 'दीजिये':'दो',
    'लीजिए':'लो', 'लीजिये':'लो', 'आइए':'आओ', 'आइये':'आओ', 'जाइए':'जाओ',
    'जाइये':'जाओ', 'रुकिए':'रुको', 'रुकिये':'रुको', 'देखिए':'देखो',
    'देखिये':'देखो', 'सुनिए':'सुनो', 'सुनिये':'सुनो', 'बताइए':'बताओ',
    'बताइये':'बताओ', 'रहिए':'रहो', 'चलिए':'चलो', 'बैठिए':'बैठो',
  };

  String _replaceHindi(String input, Map<String, String> table) {
    var out = input;
    for (final entry in table.entries) {
      // Most entries are absent from a given line; skip them cheaply.
      if (!out.contains(entry.key)) continue;
      // Dart's \b does not work with Devanagari, so check the neighbours.
      out = out.replaceAll(
        RegExp('(?<![\u0900-\u0963])${entry.key}(?![\u0900-\u0963])'),
        entry.value,
      );
    }
    return out;
  }

  String _useCasualYou(String input) {
    // Work clause by clause so a verb is only changed when "aap" is its subject.
    return input.splitMapJoin(
      RegExp(r'[,.?!;।\n]| कि | लेकिन '),
      onNonMatch: (clause) {
        final words = clause.split(RegExp(r'\s+'));
        final saysYou = words.contains('आप');
        var out = clause;
        if (saysYou && !words.any(const ['मैं', 'हम', 'वे', 'वो', 'ये', 'लोग'].contains)) {
          out = out
              .replaceAll(RegExp('(?<![\u0900-\u0963])हैं(?![\u0900-\u0963])'), 'हो')
              .replaceAll(RegExp('ेंगे(?![\u0900-\u0963])'), 'ोगे')
              .replaceAll(RegExp('ेंगी(?![\u0900-\u0963])'), 'ोगी');
        }
        return _replaceHindi(out, _casualYou);
      },
    );
  }

  // [source] is the English line, when there is one. It decides whether the
  // speaker is being respectful, in which case "aap" is kept.
  String _toHinglish(String input, {String source = ''}) {
    // Some keyboards and models emit nukta letters as single code points.
    const composed = <String, String>{
      '\u0958':'क़', '\u0959':'ख़', '\u095A':'ग़', '\u095B':'ज़',
      '\u095C':'ड़', '\u095D':'ढ़', '\u095E':'फ़',
    };
    var text = input;
    composed.forEach((from, to) => text = text.replaceAll(from, to));

    final respectful = RegExp(
      r"\b(sir|ma'?am|madam|master|lord|lady|mister|mr|mrs|sensei|your (majesty|highness|honou?r))\b|-(sama|san|dono)\b",
      caseSensitive: false,
    ).hasMatch(source);
    if (source.isNotEmpty && !respectful) text = _useCasualYou(text);
    text = _replaceHindi(text, _casualHindi);

    final roman = text
        .replaceAllMapped(
          RegExp('[\u0900-\u0963\u0966-\u097F]+'),
          (match) => _romanizeHindiWord(match[0]!),
        )
        .replaceAll('।', '.')
        .trim();
    if (roman.isEmpty) return roman;
    final result = _applyConversationalHinglish(roman);
    return result.isEmpty ? result : result[0].toUpperCase() + result.substring(1);
  }

  // ---- English side --------------------------------------------------------

  String _normalizeDialogue(String input) => input
      .toLowerCase()
      .replaceAll('’', "'")
      .replaceAll(RegExp(r"[^a-z0-9\s']"), ' ')
      .replaceAll(RegExp(r"\s+"), ' ')
      .trim();

  // Adapt common English subtitle lines directly, before ML Kit can flatten
  // their tone into formal Hindi. Rules match the whole line only, and a line
  // gets profanity only when the English already has it.
  String? _adaptEnglishDubbingDialogue(String input) {
    final normalized = _normalizeDialogue(input);
    final question = input.trim().endsWith('?');

    // Short reactions, where ML Kit has no context and tends to sound stiff.
    const reactions = <String, String>{
      'what': 'Kya?', 'why': 'Kyun?', 'how': 'Kaise?', 'who': 'Kaun?',
      'wait': 'Ruko!', 'hey wait': 'Oye, ruko!', 'stop': 'Ruk jao!',
      'stop it': 'Bas karo!', 'run': 'Bhaago!', "let's go": 'Chalo!',
      'come on': 'Chalo na!', 'i see': 'Accha...', 'really': 'Sach mein?',
      'seriously': 'Seriously?', 'no way': 'No way!', 'watch out': 'Bach ke!',
      'look out': 'Bach ke!', 'of course': 'Haan, bilkul.', 'i know': 'Pata hai.',
      "i don't know": 'Pata nahi.', 'never mind': 'Chhodo, jaane do.',
      'thank you': 'Thank you.', 'thanks': 'Thanks.', "i'm sorry": 'Sorry.',
      'bring it on': 'Aa ja, dekhte hain!', 'leave it to me': 'Mujh pe chhod do.',
      'damn it': 'Oh no yaar!', 'shut up': 'Chup kar!',
    };
    final reaction = reactions[normalized];
    if (reaction != null) {
      // "Run?" or "Really." should not be forced into a command or question.
      if (!question || reaction.endsWith('?')) return reaction;
    }

    final rules = <MapEntry<RegExp, String>>[
      // Keep already-natural English dialogue unchanged; translate only lines
      // where the short Hindi expression is more natural.
      MapEntry(RegExp(r"^what happened$"), "Kya hua?"),
      MapEntry(RegExp(r"^don't move$"), "Don't move!"),
      MapEntry(
        RegExp(r"^i know what you're thinking$"),
        "I know what you're thinking.",
      ),
      MapEntry(
        RegExp(r"^this is getting ridiculous$"),
        "This is getting ridiculous.",
      ),
      MapEntry(RegExp(r"^are you serious$"), "Are you serious?"),
      // Keep common anime exposition concise and avoid literal, formal Hindi phrasing.
      MapEntry(
        RegExp(r"^some of us have taken human form and others animal$"),
        "Hum mein se kuch ne humans form liya hai aur kuch ne animals ka.",
      ),
      // Preserve these natural English lines as explicitly requested.
      MapEntry(
        RegExp(r"^what are you doing here$"),
        "What are you doing here?",
      ),
      MapEntry(
        RegExp(r"^i don't believe this$"),
        "I don't believe this.",
      ),
      // Concise anime-dub style: preserve the intent without formal or padded Hindi.
      MapEntry(
        RegExp(r"^(i am only the one who saved your damn life remember|i'm only the one who saved your damn life remember)$"),
        "Yaad rakh, teri jaan maine bachayi thi!",
      ),
      MapEntry(
        RegExp(r"^you really think i'm scared of you$"),
        "Tujhe lagta hai main tujhse darta hoon?",
      ),
      MapEntry(
        RegExp(r"^shut up and listen for once$"),
        "Shut up and listen for once.",
      ),
      MapEntry(
        RegExp(r"^that was a mistake$"),
        "That was a mistake.",
      ),
      MapEntry(
        RegExp(r"^i didn't ask for your help$"),
        "I didn't ask for your help.",
      ),
      MapEntry(
        RegExp(r"^leave me alone right now$"),
        "Leave me alone right now.",
      ),
      MapEntry(
        RegExp(r"^don't you dare walk away from me$"),
        "Don't you dare walk away from me.",
      ),

      // User-approved simple, natural dub-style examples.
      MapEntry(
        RegExp(r"^well your tastes have always trended toward the eclectic$"),
        "Tumhari choice hamesha se alag rahi hai.",
      ),
      MapEntry(
        RegExp(r"^but it's practically like poison to us isn't it$"),
        "Par humare liye toh yeh poison hai, right?",
      ),
      MapEntry(
        RegExp(r"^it keeps those pesky fools outta my hair$"),
        "Kam se kam woh annoying fools door rehte hain.",
      ),
      MapEntry(RegExp(r"^(hey )?is something wrong$"), "Kya hua, koi problem hai?"),
      MapEntry(RegExp(r"^(yeah|yes) it's his voice$"), "Haan, yeh usi ki voice hai."),
      MapEntry(RegExp(r"^(now )?i remember$"), "Ab yaad aaya!"),
      MapEntry(
        RegExp(r"^when i was pulled out of that rock he was the guy$"),
        "Jab rock se nikala gaya tha, he was the guy...",
      ),
      MapEntry(
        RegExp(r"^they've increased their efforts to hunt down mononoke$"),
        "Humans ne mononoke ka hunt aur fast kar diya hai.",
      ),
      MapEntry(
        RegExp(r"^guess the mononoke got too cocky$"),
        "Lagta hai mononoke zyada overconfident ho gaye the.",
      ),
      MapEntry(
        RegExp(r"^and not only that they're also more organized now$"),
        "Aur ab woh pehle se zyada organized hain.",
      ),
      MapEntry(
        RegExp(r"^over the last several years (an )?undercover anti mononoke force$"),
        "Pehle se ek secret anti-mononoke force ban rahi hai.",
      ),
      MapEntry(
        RegExp(r"^those fools have been traveling in packs$"),
        "Woh fools group mein ghoom rahe hain.",
      ),
      MapEntry(RegExp(r"^the situation's deplorable$"), "Scene kaafi bad ho chuka hai."),
      MapEntry(RegExp(r"^i want you to join us$"), "Humein tumhara support chahiye."),
      MapEntry(
        RegExp(r"^flood the rivers set fire to the mountains$"),
        "Rivers mein flood lao, mountains jala do!",
      ),
      MapEntry(
        RegExp(r"^the task is to overcome the spirit within and recover the sword$"),
        "Humein andar ki spirit ko defeat karke sword wapas leni hai.",
      ),

      // Expressive lines. Strong language only where the English is strong.
      MapEntry(
        RegExp(r"^(shut the fuck up)( and )?(stop talking|don't talk|do not talk|quit talking)?( (nonsense|bullshit))?$"),
        "Shut the fuck up yaar, bakchodi mat kar!",
      ),
      MapEntry(
        RegExp(r"^(shut up|shut the hell up)( and )?(stop talking|don't talk|do not talk|quit talking)( nonsense)?$"),
        "Chup kar yaar, faaltu baat mat kar!",
      ),
      MapEntry(RegExp(r"^(you're|you are) (such a |a )?fucking idiot$"), "Chutiya hai kya tu, yaar?"),
      MapEntry(
        RegExp(r"^(you're|you are) (such a |a )?(stupid idiot|complete idiot|moron|fool|idiot)$"),
        "Pagal hai kya tu?",
      ),
      MapEntry(
        RegExp(r"^(i hate this|i can't stand this|i cannot stand this|i don't like any of this|i do not like any of this)$"),
        "Mujhe yeh sab bilkul pasand nahi.",
      ),
      MapEntry(RegExp(r"^(what the hell is this|what the hell is going on)$"), "Yeh kya ho raha hai?"),
      MapEntry(
        RegExp(r"^(what the fuck is this|what the fuck is going on|what is this bullshit)$"),
        "Yeh kya chutiyapa chal raha hai idhar?",
      ),
      MapEntry(RegExp(r"^oh shit (i'm|i am) (completely |totally |so )?(screwed|done for|in deep trouble)$"),
        "Shit... ab toh buri tarah lag gaye mere."),
      MapEntry(RegExp(r"^(oh crap|damn) (i'm|i am) (completely |totally |so )?(screwed|done for|in deep trouble)$"),
        "Oh no... ab toh buri tarah phans gaya main."),
      MapEntry(
        RegExp(r"^(you've got to be kidding me|you have got to be kidding me|are you kidding me|you gotta be kidding me)$"),
        "Mazak kar rahe ho kya?",
      ),
      MapEntry(RegExp(r"^what the hell$"), "Yeh kya ho raha hai?"),
      MapEntry(RegExp(r"^what the fuck$"), "Yeh kya bakchodi hai?"),
      MapEntry(RegExp(r"^god damn it$"), "Dhat teri!"),
      MapEntry(RegExp(r"^shit$"), "Shit yaar!"),
      MapEntry(RegExp(r"^(fuck off|get the fuck out)$"), "Dafa ho ja, bc!"),
      MapEntry(RegExp(r"^piss off$"), "Dafa ho ja!"),
    ];

    for (final rule in rules) {
      if (rule.key.hasMatch(normalized)) return rule.value;
    }
    return null;
  }

  // Rewrite slang and idioms into plain English so ML Kit translates the
  // meaning instead of the words.
  String _prepareEnglishForMlKit(String input) {
    const plain = <String, String>{
      r"you've gotta": 'you have to', r"i've gotta": 'i have to',
      r"we've gotta": 'we have to', r"gotta": 'have to', r"gonna": 'going to',
      r"wanna": 'want to', r"outta": 'out of',
      r"kinda": 'kind of', r"sorta": 'sort of', r"lemme": 'let me',
      r"gimme": 'give me', r"dunno": "don't know", r"c'mon": 'come on',
      r"i ain't": 'i am not', r"you ain't": 'you are not',
      r"we ain't": 'we are not', r"they ain't": 'they are not', r"ain't": 'is not', r"y'all": 'all of you', r"ya": 'you',
      r"a piece of cake": 'very easy', r"piece of cake": 'very easy',
      r"knock it off": 'stop it', r"cut it out": 'stop it',
      r"screwed up": 'made a mistake', r"hang in there": "don't give up",
      r"watch your back": 'be careful', r"beats me": "I don't know",
      r"my bad": 'my mistake', r"you bet": 'of course',
      r"out of the question": 'not possible', r"back off": 'stay away',
      r"get lost": 'go away', r"hold it right there": 'stop right there',
      r"you're on your own": 'nobody will help you',
      r"cost an arm and a leg": 'be very expensive',
      r"break a leg": 'good luck', r"spill the beans": 'tell the secret',
      r"under the weather": 'sick', r"call it a day": 'stop for today',
    };
    var text = input.replaceAll('’', "'").replaceAll(RegExp(r"'em\b"), 'them');
    for (final entry in plain.entries) {
      text = text.replaceAllMapped(
        RegExp('(?<![A-Za-z\'])${entry.key}(?![A-Za-z\'])', caseSensitive: false),
        (match) {
          final found = match[0]!;
          final startsUpper = found[0] != found[0].toLowerCase();
          final value = entry.value;
          return startsUpper ? value[0].toUpperCase() + value.substring(1) : value;
        },
      );
    }
    return text;
  }

  // ML Kit turns names into Hindi letters, so "Tanjiro" can come back as
  // "tanjeero". Restore the spelling used in the English line.
  String _restoreEnglishTerms(String hinglish, String source) {
    String key(String word) => word
        .toLowerCase()
        .replaceAll('ee', 'i')
        .replaceAll('oo', 'u')
        .replaceAll('w', 'v')
        .replaceAllMapped(RegExp(r'([a-z])\1'), (m) => m[1]!);

    const animeTerms = <String>{
      'mononoke', 'chakra', 'jutsu', 'senpai', 'sensei', 'shinigami', 'hokage',
      'bankai', 'nakama', 'shinobi', 'yokai', 'kaiju',
    };
    const ordinary = <String>{'I', "I'm", "I'll", "I've", "I'd"};
    // Keep the English content vocabulary that ML Kit has already carried
    // through into its Hindi-script output. This creates the requested
    // intermediate Hinglish balance without replacing Hindi grammar with
    // broken word-for-word English. Function words stay available for Hindi
    // sentence flow; meaningful nouns, verbs, adjectives and anime terms are
    // restored in English whenever their transliterated form is present.
    const functionWords = <String>{
      'the', 'a', 'an', 'and', 'or', 'but', 'if', 'then', 'than', 'that',
      'this', 'these', 'those', 'who', 'what', 'when', 'where', 'why', 'how',
      'which', 'whose', 'whom', 'with', 'from', 'into', 'onto', 'over', 'under',
      'for', 'to', 'of', 'in', 'on', 'at', 'by', 'as', 'is', 'am', 'are',
      'was', 'were', 'be', 'been', 'being', 'have', 'has', 'had', 'do', 'does',
      'did', 'will', 'would', 'can', 'could', 'should', 'may', 'might', 'must',
      'not', 'no', 'yes', 'it', 'its', 'he', 'she', 'they', 'we', 'you', 'me',
      'him', 'her', 'them', 'us', 'my', 'your', 'his', 'their', 'our', 'i',
      'so', 'very', 'just', 'only', 'also', 'too', 'there', 'here', 'now',
    };

    final terms = <String, String>{};
    for (final match in RegExp(r"[A-Za-z][A-Za-z'\-]*").allMatches(source)) {
      final word = match[0]!.replaceAll(RegExp(r"'s$"), '');
      if (word.length < 3 || ordinary.contains(word)) continue;
      final before = source.substring(0, match.start).trimRight();
      final startsSentence =
          before.isEmpty || RegExp(r'[.!?"\n\-]$').hasMatch(before);
      final after = source.substring(match.end);
      final isName = word[0] != word[0].toLowerCase() &&
          (!startsSentence || RegExp(r'^\s*[,!]').hasMatch(after));
      final lower = word.toLowerCase();
      final keepEnglishContentWord = word.length >= 4 && !functionWords.contains(lower);
      if (isName || animeTerms.contains(lower) || keepEnglishContentWord) {
        terms[key(word)] = word;
      }
    }
    if (terms.isEmpty) return hinglish;
    return hinglish.replaceAllMapped(
      RegExp(r'[A-Za-z]+'),
      (match) => terms[key(match[0]!)] ?? match[0]!,
    );
  }

  Future<String> _translateEnglishCue(
      OnDeviceTranslator translator, String text) async {
    // A cue starting each line with a dash has two speakers. Otherwise a line
    // break is only wrapping, and ML Kit does better with the whole sentence.
    final lines = text.split('\n').map((l) => l.trim()).where((l) => l.isNotEmpty).toList();
    final dialogue = lines.length > 1 && lines.every((l) => l.startsWith('-'));
    final parts = dialogue
        ? lines.map((l) => l.substring(1).trim()).toList()
        : <String>[lines.join(' ')];

    final results = <String>[];
    for (final part in parts) {
      var converted = _adaptEnglishDubbingDialogue(part);
      if (converted == null) {
        // Apply the same style rule to every anime and subtitle source:
        // preserve short, ordinary English lines instead of translating every
        // cue by default. Explicit natural exceptions above still take priority
        // (for example, "What happened?" -> "Kya hua?").
        final wordCount = RegExp(r"[A-Za-z0-9]+(?:['’-][A-Za-z0-9]+)*")
            .allMatches(part)
            .length;
        if (wordCount <= 5) {
          converted = part.trim();
        } else {
          // Longer cues target an intermediate Hinglish mix: retain meaningful
          // English content words wherever ML Kit carries them through, while
          // using casual Hindi for sentence structure and connective wording.
          // This aims for roughly 60% everyday English vocabulary and 40% Hindi
          // rather than formal Hindi or a mechanically split sentence. Do not
          // add explanatory wording or expand the source dialogue.
          final hindi = await _translateCue(
            translator,
            _prepareEnglishForMlKit(part),
          );
          converted = _restoreEnglishTerms(_toHinglish(hindi, source: part), part);
        }
      }
      results.add(dialogue ? '- $converted' : converted);
    }
    return results.join('\n');
  }

  // Whole-line fixes for translated or Hindi-subtitle lines.
  String _applyConversationalHinglish(String input) {
    final normalized = input
        .toLowerCase()
        .replaceAll('’', "'")
        .replaceAll(RegExp(r"[^a-z0-9\s]"), ' ')
        .replaceAll(RegExp(r"\s+"), ' ')
        .trim();

    final phraseRules = <MapEntry<RegExp, String>>[
      MapEntry(RegExp(r"^chup raho bakwas mat karo$"), "Chup raho, faaltu baat mat karo!"),
      MapEntry(RegExp(r"^tum bahut bade bevkoof ho$"), "Pagal ho kya tum?"),
      MapEntry(
        RegExp(r"^mujhe tumha?ri baat samajh nahi aayi$"),
        "Samajh nahi aaya tum kya keh rahe ho.",
      ),
      MapEntry(RegExp(r"^yeh bilkul impossible hai$"), "That's impossible!"),
      MapEntry(RegExp(r"^please mera wait karo$"), "Please mera wait karo."),
      MapEntry(RegExp(r"^yeh sirf galti se hua tha samjhe$"), "Bas galti se hua tha, okay?"),
      MapEntry(
        RegExp(r"^chup raho (v|w)arna main tumhara munh tod d(u|oo)nga$"),
        "Chup kar, warna abhi pitega tu!",
      ),
    ];

    for (final rule in phraseRules) {
      if (rule.key.hasMatch(normalized)) return rule.value;
    }
    var out = input;
    out = out.replaceAll(
      RegExp(r'\bkam se kam kahne ke liye\b', caseSensitive: false),
      'kam se kam',
    );
    out = out.replaceAll(
      RegExp(r'\badviteey\b', caseSensitive: false),
      'unusual',
    );
    return out;
  }

  bool _containsDevanagari(String value) => RegExp(r'[\u0900-\u097F]').hasMatch(value);

  Future<void> _prepareHinglishTranslation() async {
    if (_hinglishDisposing || !mounted) return;
    // ML Kit's translateText() downloads the English/Hindi models automatically
    // when they are missing, then keeps them on-device for later offline use.
    // Avoid the explicit ModelManager channel: on this device it is throwing a
    // native NullPointerException during downloadModel().
    _hinglishTranslator ??= OnDeviceTranslator(
      sourceLanguage: TranslateLanguage.english,
      targetLanguage: TranslateLanguage.hindi,
    );
  }

  String _shortError(Object error) {
    final text = error is PlatformException
        ? (error.message ?? error.code)
        : error.toString();
    return text.length > 160 ? '${text.substring(0, 160)}…' : text;
  }

  Future<void> _showHinglishDiagnostic(
    Object error, {
    required String stage,
    StackTrace? stackTrace,
  }) async {
    if (!mounted || _hinglishDiagnosticShowing) return;
    _hinglishDiagnosticShowing = true;

    // Query the native activity's actual shared FlutterEngine. This distinguishes
    // a missing plugin registration from a Dart-side channel/engine mismatch.
    String nativeEngineDiagnostic;
    try {
      final nativeResult = await const MethodChannel('com.playit.pro/audio_fx')
          .invokeMapMethod<String, dynamic>('getMlKitRegistrationDiagnostics')
          .timeout(const Duration(seconds: 4));
      nativeEngineDiagnostic = nativeResult == null
          ? 'Native ML Kit registration probe: returned no data'
          : nativeResult.entries.map((entry) => '${entry.key}: ${entry.value}').join('\n');
    } catch (probeError) {
      nativeEngineDiagnostic = 'Native ML Kit registration probe failed: $probeError';
    }
    if (!mounted) {
      _hinglishDiagnosticShowing = false;
      return;
    }

    final isMissingPlugin = error is MissingPluginException;
    final platformDetails = error is PlatformException
        ? 'Platform error code: ${error.code}\n'
            'Platform error message: ${error.message ?? 'unavailable'}\n'
            'Platform error details: ${error.details ?? 'unavailable'}'
        : 'Platform error details: not provided';
    final report = <String>[
      'PLAYit Pro Hinglish Translation Diagnostic',
      'Date: ${DateTime.now().toIso8601String()}',
      'Stage: $stage',
      'Status: FAILED',
      'Error type: ${error.runtimeType}',
      'Error: $error',
      'MissingPluginException: $isMissingPlugin',
      'Expected plugin: google_mlkit_translation',
      'Expected Android plugin class: com.google_mlkit_translation.GoogleMlKitTranslationPlugin',
      'Expected method channel: google_mlkit_on_device_translator',
      'Expected method: nlp#startLanguageTranslator',
      'Translator object created: ${_hinglishTranslator != null}',
      'Hinglish mode enabled: $_hinglishSubtitleEnabled',
      'First translation pending: $_hinglishFirstTranslationPending',
      'Operating system: ${Platform.operatingSystem}',
      'Native engine/plugin probe:\n$nativeEngineDiagnostic',
      'OS version: ${Platform.operatingSystemVersion}',
      platformDetails,
      if (stackTrace != null) 'Stack trace:\n$stackTrace',
      '',
      'Note: The native probe reports plugin attachment on the Activity shared FlutterEngine. Compare its engine identity and attachment status with the failure.',
    ].join('\n');

    debugPrint(report);
    showDialog<void>(
      context: context,
      barrierDismissible: true,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Hinglish translation diagnostic'),
        content: SingleChildScrollView(
          child: SelectableText(report),
        ),
        actions: [
          TextButton.icon(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: report));
              if (mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(content: Text('Hinglish diagnostic copied')),
                );
              }
            },
            icon: const Icon(Icons.copy),
            label: const Text('Copy report'),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('Close'),
          ),
        ],
      ),
    ).whenComplete(() {
      _hinglishDiagnosticShowing = false;
    });
  }

  void _cacheHinglish(String source, String converted) {
    // Bound memory use for long films with many unique subtitle cues.
    if (_hinglishTranslationCache.length >= 500) _hinglishTranslationCache.clear();
    _hinglishTranslationCache[source] = converted;
  }

  Future<String> _translateCue(OnDeviceTranslator translator, String text) async {
    // Do not start work with a translator after this player begins disposing.
    if (_hinglishDisposing || !mounted) {
      throw StateError('Hinglish translator is no longer available');
    }
    final request = translator.translateText(text);
    // This companion future always settles successfully and lets dispose()
    // wait for the native ML Kit request even when translation itself fails.
    final settled = request.then<void>((_) {}, onError: (Object _) {});
    _pendingTranslations.add(settled);
    try {
      return await request;
    } finally {
      await settled;
      _pendingTranslations.remove(settled);
    }
  }

  Future<void> _closeHinglishTranslator(OnDeviceTranslator translator) async {
    // dispose() blocks new requests first, so keep draining until every
    // request already started by this player has fully settled.
    while (_pendingTranslations.isNotEmpty) {
      await Future.wait(_pendingTranslations.toList());
    }
    try {
      await translator.close();
    } catch (error) {
      debugPrint('PLAYit Pro translator close failed: $error');
    }
  }

  // External files give us the upcoming cues, so translate a few in advance
  // to keep them in step with the video.
  Future<void> _prefetchHinglish(int positionMs) async {
    final translator = _hinglishTranslator;
    if (translator == null) return;
    final upcoming = _subs
        .where((sub) => sub['start'] > positionMs)
        .take(3)
        .map<String>((sub) => (sub['text'] as String).trim())
        .toList();
    for (final text in upcoming) {
      // Never call a translator that dispose() has already closed.
      if (!mounted) return;
      if (text.isEmpty ||
          _containsDevanagari(text) ||
          _hinglishTranslationCache.containsKey(text) ||
          !_hinglishPrefetching.add(text)) {
        continue;
      }
      try {
        _cacheHinglish(text, await _translateEnglishCue(translator, text));
      } catch (error) {
        debugPrint('PLAYit Pro Hinglish prefetch failed: $error');
      } finally {
        _hinglishPrefetching.remove(text);
      }
    }
  }

  Future<void> _updateSubtitleText(String raw) async {
    final cleaned = raw.trim();
    if (cleaned.isEmpty) {
      _subtitleTranslationToken++;
      if (mounted && _subtitleText.isNotEmpty) setState(() => _subtitleText = '');
      _rawSubtitleText = '';
      return;
    }
    if (!_hinglishSubtitleEnabled) return;
    // The same cue arrives from more than one source. Return before touching
    // the token, otherwise the repeat cancels the translation in progress.
    if (cleaned == _rawSubtitleText) return;
    _rawSubtitleText = cleaned;
    final token = ++_subtitleTranslationToken;
    try {
      String converted;
      if (_containsDevanagari(cleaned)) {
        converted = _toHinglish(cleaned);
      } else {
        converted = _hinglishTranslationCache[cleaned] ??
            _adaptEnglishDubbingDialogue(cleaned) ?? '';
        if (converted.isNotEmpty) {
          _cacheHinglish(cleaned, converted);
        }
        if (converted.isEmpty) {
          // Do not leave the previous cue on screen while translating.
          if (mounted && _subtitleText.isNotEmpty) setState(() => _subtitleText = '');
          await _prepareHinglishTranslation();
          if (!mounted) return;
          if (_hinglishFirstTranslationPending) {
            _showToast('Downloading translation models if needed…', duration: null);
          }
          converted = await _translateEnglishCue(_hinglishTranslator!, cleaned);
          _hinglishFirstTranslationPending = false;
          _cacheHinglish(cleaned, converted);
        }
      }
      if (mounted && token == _subtitleTranslationToken && converted != _subtitleText) {
        setState(() => _subtitleText = converted);
      }
    } catch (error, stackTrace) {
      debugPrint('PLAYit Pro Hinglish translation failed: $error');
      if (mounted && token == _subtitleTranslationToken) {
        setState(() => _subtitleText = cleaned);
        _showToast('Hinglish translation failed: ${_shortError(error)}',
            duration: const Duration(seconds: 4));
        unawaited(_showHinglishDiagnostic(
          error,
          stage: 'Subtitle cue translation',
          stackTrace: stackTrace,
        ));
      }
    }
  }

  Future<void> _attachEmbeddedSubtitleObserver() async {
    final platform = _player.platform;
    if (platform is! NativePlayer) return;
    try {
      await platform.observeProperty('sub-text', (value) async {
        if (!mounted || !_hinglishSubtitleEnabled || _subs.isNotEmpty) return;
        await _updateSubtitleText(value);
      });
    } catch (error) {
      debugPrint('PLAYit Pro embedded subtitle observer failed: $error');
    }
  }

  void _attachPlayerStreams() {
    _subsList.add(_player.stream.position.listen((p) {
      if (!mounted) return;
      if (!_isSeeking) _pos = p;
      String? found;
      if (_subs.isNotEmpty) {
        final ms = p.inMilliseconds;
        for (final sub in _subs) {
          if (ms >= sub['start'] && ms <= sub['end']) { found = sub['text']; break; }
        }
        if (_hinglishSubtitleEnabled && (found ?? '').trim() != _rawSubtitleText) {
          unawaited(_updateSubtitleText(found ?? ''));
          unawaited(_prefetchHinglish(ms));
        } else if (!_hinglishSubtitleEnabled && (found ?? '') != _subtitleText) {
          setState(() => _subtitleText = found ?? '');
        }
      }
      final now = DateTime.now();
      // Keep the video clock accurate, but rebuild controls at most 4 times per second.
      if (now.difference(_lastPositionUiUpdate).inMilliseconds >= 250) {
        _lastPositionUiUpdate = now;
        setState(() {});
      }
    }));
    _subsList.add(_player.stream.subtitle.listen((lines) {
      if (!mounted || !_hinglishSubtitleEnabled || _subs.isNotEmpty) return;
      final raw = lines.where((line) => line.trim().isNotEmpty).join('\n').trim();
      unawaited(_updateSubtitleText(raw));
    }));
    _subsList.add(_player.stream.duration.listen((d) {
      if (mounted && d > Duration.zero) setState(() => _dur = d);
    }));
    _subsList.add(_player.stream.playing.listen((pl) {
      GlobalAudio.videoPlaybackActive.value = pl;
      if (mounted) setState(() => _playing = pl);
    }));
    _subsList.add(_player.stream.tracks.listen((_) {
      if (mounted) setState(() {});
    }));
    _subsList.add(_player.stream.track.listen((_) {
      if (mounted) setState(() {});
    }));
    _subsList.add(_player.stream.error.listen((err) {
      if (!mounted || err.isEmpty) return;
      final lower = err.toLowerCase();
      if (lower.contains('audio filter') || lower.contains('filter initialized failed')) {
        // MPV can stop the audio output when a lavfi filter fails at runtime.
        // Detach the full filter chain and restart playback with the source audio.
        _showToast('Video EQ failed — restoring original audio');
        unawaited(_restoreOriginalVideoAudio());
      } else {
        _showToast('Playback error: $err');
      }
    }));
    _subsList.add(_player.stream.width.listen((w) {
      final h = _player.state.height ?? 0;
      if (w != null && w > 0 && h > 0) {
        final horiz = w >= h;
        if (_isLandscape != horiz) {
          _isLandscape = horiz;
          SystemChrome.setPreferredOrientations(
            horiz
                ? [DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight]
                : [DeviceOrientation.portraitUp],
          );
        }
      }
    }));
    _subsList.add(_player.stream.completed.listen((done) {
      if (!done || !mounted) return;
      if (_vidSleepMode == -1) {
        _player.pause();
        setState(() {
          _vidSleepMode = 0;
          _vidSleepTimer?.cancel();
        });
        return;
      }
      if (_loopMode == 1) {
        _player.seek(Duration.zero);
        _player.play();
      } else if (widget.videos.isNotEmpty) {
        if (_loopMode == 0 || _loopMode == 3) {
          _loadVideo(Random().nextInt(widget.videos.length));
        } else if (_loopMode == 2 && _idx + 1 < widget.videos.length) {
          _loadVideo(_idx + 1);
        }
      }
    }));
  }

  Future<void> _initDeviceHardware() async {
    try {
      _brightness = await ScreenBrightness().system;
      _brightnessBeforeNightMode = _brightness;
    } catch (_) {}
    try {
      VolumeController.instance.showSystemUI = false;
      _volume = await VolumeController.instance.getVolume();
    } catch (_) {}
  }

  Future<void> _loadVideo(int i) async {
    _zoomController.value = Matrix4.identity();
    File? f = widget.file;
    if (widget.videos.isNotEmpty) {
      f = await widget.videos[i].originFile ?? await widget.videos[i].file;
    }
    if (f == null) return;

    if (GlobalAudio.player.playing) {
      await GlobalAudio.player.pause();
    }
    setState(() {
      _idx = i;
      _title = widget.videos.isNotEmpty
          ? (widget.videos[i].title ?? widget.title ?? f!.path.split('/').last)
          : (widget.title ?? f!.path.split('/').last);
      _pos = Duration.zero;
      _dur = Duration.zero;
      _subs.clear();
      _subtitleText = '';
      _rawSubtitleText = '';
      _hinglishSubtitleEnabled = false;
      _hinglishRequestId++;
      _subtitleTranslationToken++;
      _audioSyncOffsetSec = 0.0;
    });
    try {
      await _player.open(Media(f.path), play: true);
    } catch (e) {
      if (mounted) _showToast('Unable to load video');
      return;
    }
    // Ensure embedded subtitle rendering is enabled for the newly opened video.
    if (_player.platform is NativePlayer) {
      (_player.platform as NativePlayer).setProperty('sub-visibility', 'yes');
    }
    await PlayitVideoEqualizerController.load();
    await PlayitVideoEqualizerController.apply(_player);
  }


  void _showToast(String msg, {Duration? duration = const Duration(seconds: 1)}) {
    _toastTimer?.cancel();
    setState(() => _toastMsg = msg);
    // A null duration keeps the message up, for model download status.
    if (duration == null) return;
    _toastTimer = Timer(duration, () {
      if (mounted) setState(() => _toastMsg = null);
    });
  }

  Future<void> _captureFrame() async {
    try {
      final Uint8List? bytes = await _player.screenshot(format: 'image/jpeg');
      if (bytes == null || bytes.isEmpty) {
        _showToast('Capture failed');
        return;
      }
      final prefs = await SharedPreferences.getInstance();
      final customDir = prefs.getString('capture_dir') ??
          '/storage/emulated/0/Pictures/PLAYit_Captures';
      final dir = Directory(customDir);
      if (!await dir.exists()) await dir.create(recursive: true);
      final filePath = '${dir.path}/Capture_${DateTime.now().microsecondsSinceEpoch}.jpg';
      await File(filePath).writeAsBytes(bytes, flush: false);
      _showToast('Screenshot saved');
    } catch (e) {
      debugPrint('PLAYit Pro screenshot capture failed: $e');
      _showToast('Capture failed');
    }
  }

  String _fmt(Duration d) {
    final h = d.inHours;
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return h > 0 ? '$h:$m:$s' : '$m:$s';
  }

  int _parseSrtTime(String raw) {
    final clean = raw.trim().replaceAll(',', '.');
    final parts = clean.split(':');
    // WebVTT allows MM:SS.mmm with no hour field.
    if (parts.length == 2) parts.insert(0, '0');
    if (parts.length != 3) return 0;
    final h = int.tryParse(parts[0]) ?? 0;
    final m = int.tryParse(parts[1]) ?? 0;
    final secParts = parts[2].split('.');
    final s = int.tryParse(secParts[0]) ?? 0;
    final ms = secParts.length > 1 ? int.tryParse(secParts[1].padRight(3, '0').substring(0, 3)) ?? 0 : 0;
    return h * 3600000 + m * 60000 + s * 1000 + ms;
  }

  Future<void> _pickAndLoadSubtitleFile() async {
    try {
      final res = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['srt', 'ass', 'ssa', 'vtt'],
      );
      if (res == null || res.files.single.path == null) return;
      final file = File(res.files.single.path!);
      final content = await file.readAsString();
      final blocks = content.replaceAll('\r\n', '\n').split('\n\n');     
      final parsed = [];
      
      
      for (final block in blocks) {
        final lines = block.split('\n').where((l) => l.trim().isNotEmpty).toList();
        if (lines.length < 2) continue;
        final timeLine = lines.firstWhere((l) => l.contains('-->'), orElse: () => '');
        if (timeLine.isEmpty) continue;
        final arrowParts = timeLine.split('-->');
        if (arrowParts.length != 2) continue;
        final startMs = _parseSrtTime(arrowParts[0]);
        final endMs = _parseSrtTime(arrowParts[1].trim().split(RegExp(r'\s+')).first);
        final textLines = lines.skip(lines.indexOf(timeLine) + 1).join('\n').trim();
        if (textLines.isNotEmpty) {
          parsed.add({
            'start': startMs,
            'end': endMs,
            'text': textLines.replaceAll(RegExp(r'<[^>]*>'), ''),
          });
        }
      }

      setState(() {
        _subs = parsed;
        _externalSubtitleName = file.path.split(Platform.pathSeparator).last;
        _subtitleText = '';
        _rawSubtitleText = '';
        // Invalidate any pending enable/preparation or translation work that
        // belonged to the previously selected subtitle.
        _hinglishRequestId++;
        _subtitleTranslationToken++;
      });
      if (_player.platform is NativePlayer) {
        await _player.setSubtitleTrack(SubtitleTrack.no());
        await (_player.platform as NativePlayer).setProperty('sub-visibility', 'no');
      }
      final lowerPath = file.path.toLowerCase();
      if (parsed.isEmpty && (lowerPath.endsWith('.ass') || lowerPath.endsWith('.ssa'))) {
        await _player.setSubtitleTrack(
            SubtitleTrack.uri(file.uri.toString(), title: _externalSubtitleName));
      }
      _showToast(parsed.isNotEmpty ? 'Subtitle loaded (${parsed.length} lines)' : 'Subtitle applied');
    } catch (_) {
      _showToast('Failed to load subtitle');
    }
  }

  void _openVideoListSheet() {
    if (widget.videos.isEmpty) return;
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xE6000000),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => SafeArea(
        child: SizedBox(
          height: MediaQuery.of(ctx).size.height * 0.62,
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(18, 16, 12, 10),
                child: Row(
                  children: [
                    const Expanded(
                      child: Text('Video List', style: TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.bold)),
                    ),
                    Text('${widget.videos.length} videos', style: const TextStyle(color: Colors.white54, fontSize: 12)),
                    IconButton(
                      icon: const Icon(Icons.close_rounded, color: Colors.white70),
                      onPressed: () => Navigator.pop(ctx),
                    ),
                  ],
                ),
              ),
              const Divider(color: Colors.white12, height: 1),
              Expanded(
                child: ListView.builder(
                  itemCount: widget.videos.length,
                  itemBuilder: (_, i) {
                    final item = widget.videos[i];
                    final name = item.title ?? 'Video ${i + 1}';
                    final selected = i == _idx;
                    return ListTile(
                      dense: true,
                      leading: Icon(Icons.play_circle_outline_rounded, color: selected ? widget.accent : Colors.white54),
                      title: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: selected ? widget.accent : Colors.white, fontWeight: selected ? FontWeight.w600 : FontWeight.normal)),
                      subtitle: Text(item.duration > 0 ? _fmt(Duration(seconds: item.duration)) : 'Video', style: const TextStyle(color: Colors.white38, fontSize: 11)),
                      trailing: selected ? Icon(Icons.equalizer_rounded, color: widget.accent) : null,
                      onTap: () {
                        Navigator.pop(ctx);
                        if (i != _idx) _loadVideo(i);
                      },
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _openSubtitleSheet() {
    final subtitleTracks = _player.state.tracks.subtitle
        .where((t) => t.id != 'auto' && t.id != 'no')
        .toList();

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xE6000000),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.of(ctx).size.height * 0.42,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
                child: Row(
                  children: [
                    IconButton(
                      icon: const Icon(Icons.close_rounded, color: Colors.white),
                      onPressed: () => Navigator.pop(ctx),
                    ),
                    const Expanded(
                      child: Text(
                        'Subtitle',
                        style: TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.bold,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1, color: Colors.white12),
              Flexible(
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    ListTile(
                      dense: true,
                      title: const Text('None', style: TextStyle(color: Colors.white)),
                      trailing: (_subs.isEmpty && _player.state.track.subtitle.id == 'no')
                          ? Icon(Icons.check, color: widget.accent)
                          : null,
                      onTap: () {
                        setState(() {
                          _subs.clear();
                          _subtitleText = '';
                          _rawSubtitleText = '';
                          _externalSubtitleName = null;
                          _hinglishSubtitleEnabled = false;
                          _hinglishRequestId++;
                          _subtitleTranslationToken++;
                        });
                        _player.setSubtitleTrack(SubtitleTrack.no());
                        if (_player.platform is NativePlayer) {
                          (_player.platform as NativePlayer).setProperty('sub-visibility', 'no');
                        }
                        Navigator.pop(ctx);
                        _showToast('Subtitles OFF');
                      },
                    ),
                    ...subtitleTracks.map((track) => ListTile(
                      dense: true,
                      title: Text(
                        track.title ?? track.language ?? 'Embedded subtitle ${track.id}',
                        style: const TextStyle(color: Colors.white),
                      ),
                      trailing: _player.state.track.subtitle.id == track.id
                          ? Icon(Icons.check_circle, color: widget.accent)
                          : null,
                      onTap: () {
                        setState(() {
                          _subs.clear();
                          _subtitleText = '';
                          _rawSubtitleText = '';
                          _externalSubtitleName = null;
                          _hinglishSubtitleEnabled = false;
                          _hinglishRequestId++;
                          _subtitleTranslationToken++;
                        });
                        _player.setSubtitleTrack(track);
                        if (_player.platform is NativePlayer) {
                          (_player.platform as NativePlayer).setProperty('sub-visibility', 'yes');
                        }
                        Navigator.pop(ctx);
                      },
                    )),
                    if (_externalSubtitleName != null)
                      ListTile(
                        dense: true,
                        title: Text(_externalSubtitleName!, style: const TextStyle(color: Colors.white)),
                        subtitle: const Text('External subtitle', style: TextStyle(color: Colors.white54)),
                        trailing: Icon(Icons.check_circle, color: widget.accent),
                        onTap: () {
                          // ASS/SSA are drawn by the player track, so leave it on.
                          // Parsed files use the overlay, with the player track off.
                          if (_subs.isNotEmpty) {
                            _player.setSubtitleTrack(SubtitleTrack.no());
                          }
                          Navigator.pop(ctx);
                        },
                      ),
                    ListTile(
                      dense: true,
                      title: const Text('Convert subtitles to Hinglish', style: TextStyle(color: Colors.white)),
                      subtitle: const Text('Translate English/Hindi subtitles into natural Roman Hinglish', style: TextStyle(color: Colors.white54)),
                      trailing: Icon(Icons.translate_rounded, color: widget.accent),
                      onTap: () async {
                        if (_hinglishPreparing) {
                          _showToast('Preparing on-device Hinglish…',
                              duration: const Duration(seconds: 3));
                          return;
                        }
                        _hinglishPreparing = true;
                        final requestId = ++_hinglishRequestId;
                        _showToast('Preparing offline Hinglish translation…', duration: null);
                        try {
                          await _prepareHinglishTranslation();
                          if (!mounted) return;
                          if (requestId != _hinglishRequestId) {
                            _showToast('Translation model ready');
                            return;
                          }
                          setState(() {
                            _hinglishSubtitleEnabled = true;
                            _subtitleText = '';
                            _rawSubtitleText = '';
                          });
                          if (_subs.isEmpty && _player.state.track.subtitle.id == 'no') {
                            final tracks = _player.state.tracks.subtitle.where((t) => t.id != 'auto' && t.id != 'no').toList();
                            if (tracks.isNotEmpty) await _player.setSubtitleTrack(tracks.first);
                          }
                          if (_player.platform is NativePlayer) {
                            // Hide MPV's native text while the converted Flutter overlay is active.
                            await (_player.platform as NativePlayer).setProperty('sub-visibility', 'no');
                          }
                          if (!mounted) return;
                          // Convert the cue already on screen, e.g. while paused.
                          if (_subs.isEmpty) {
                            unawaited(_updateSubtitleText(_player.state.subtitle
                                .where((line) => line.trim().isNotEmpty)
                                .join('\n')));
                          }
                          // The user may have closed the sheet during the download.
                          if (ctx.mounted && (ModalRoute.of(ctx)?.isCurrent ?? false)) {
                            Navigator.pop(ctx);
                          }
                          _showToast('Hinglish conversion enabled');
                        } catch (error, stackTrace) {
                          if (mounted) {
                            _showToast('Model setup failed: ${_shortError(error)}. See diagnostic.',
                                duration: const Duration(seconds: 5));
                            unawaited(_showHinglishDiagnostic(
                              error,
                              stage: 'Translator setup / first initialization',
                              stackTrace: stackTrace,
                            ));
                          }
                          debugPrint('PLAYit Pro translation model setup failed: $error');
                        } finally {
                          _hinglishPreparing = false;
                        }
                      },
                    ),
                    ListTile(
                      dense: true,
                      title: const Text('Select files', style: TextStyle(color: Colors.white)),
                      trailing: Icon(Icons.folder_open_rounded, color: widget.accent),
                      onTap: () async {
                        Navigator.pop(ctx);
                        await _pickAndLoadSubtitleFile();
                      },
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _applyAudioSyncOffset(double newOffset) {
    setState(() => _audioSyncOffsetSec = double.parse(newOffset.toStringAsFixed(1)));
    if (_player.platform is NativePlayer) {
      (_player.platform as NativePlayer).setProperty(
        'audio-delay',
        _audioSyncOffsetSec.toStringAsFixed(1),
      );
    }
  }

  void _openAudioTrackSheet() {
    final audios = _player.state.tracks.audio;
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xE6000000),
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
      builder: (ctx) => StatefulBuilder(
        builder: (stCtx, setModal) => SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: MediaQuery.of(ctx).size.height * 0.85),
            child: SingleChildScrollView(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        IconButton(
                          icon: const Icon(Icons.chevron_left_rounded, color: Colors.white),
                          onPressed: () => Navigator.pop(ctx),
                        ),
                        const Text('Audio track', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Colors.white)),
                      ],
                    ),
                    ListTile(
                      dense: true,
                      leading: Icon(
                        _player.state.track.audio.id == 'no' ? Icons.radio_button_checked : Icons.radio_button_unchecked,
                        color: _player.state.track.audio.id == 'no' ? widget.accent : Colors.white54,
                      ),
                      title: const Text('None', style: TextStyle(color: Colors.white)),
                      onTap: () {
                        _player.setAudioTrack(AudioTrack.no());
                        setModal(() {});
                      },
                    ),
                    ListTile(
                      dense: true,
                      leading: Icon(
                        _player.state.track.audio.id == 'auto' ? Icons.radio_button_checked : Icons.radio_button_unchecked,
                        color: _player.state.track.audio.id == 'auto' ? widget.accent : Colors.white54,
                      ),
                      title: const Text('Default', style: TextStyle(color: Colors.white)),
                      onTap: () {
                        _player.setAudioTrack(AudioTrack.auto());
                        setModal(() {});
                      },
                    ),
                    ...audios.where((a) => a.id != 'auto' && a.id != 'no').map(
                      (a) => ListTile(
                        dense: true,
                        leading: Icon(
                          _player.state.track.audio.id == a.id ? Icons.radio_button_checked : Icons.radio_button_unchecked,
                          color: _player.state.track.audio.id == a.id ? widget.accent : Colors.white54,
                        ),
                        title: Text(a.title ?? a.language ?? a.id, style: const TextStyle(color: Colors.white)),
                        onTap: () {
                          _player.setAudioTrack(a);
                          setModal(() {});
                        },
                      ),
                    ),
                    const Divider(color: Colors.white12),
                    Row(
                      children: [
                        const Expanded(
                          child: Text('Sync adjust', style: TextStyle(color: Colors.white, fontSize: 15)),
                        ),
                        IconButton(
                          icon: const Icon(Icons.remove_circle_outline, color: Colors.white70),
                          onPressed: () {
                            _applyAudioSyncOffset(_audioSyncOffsetSec - 0.1);
                            setModal(() {});
                          },
                        ),
                        Container(
                          constraints: const BoxConstraints(minWidth: 64),
                          alignment: Alignment.center,
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                          decoration: BoxDecoration(
                            color: Colors.white10,
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Text(
                            '${_audioSyncOffsetSec.toStringAsFixed(1)}s',
                            style: TextStyle(color: widget.accent, fontWeight: FontWeight.bold),
                          ),
                        ),
                        IconButton(
                          icon: const Icon(Icons.add_circle_outline, color: Colors.white70),
                          onPressed: () {
                            _applyAudioSyncOffset(_audioSyncOffsetSec + 0.1);
                            setModal(() {});
                          },
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  void _openVideoTimerSheet() {
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xE6000000),
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(18),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('Timer', style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold, color: Colors.white)),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  ChoiceChip(
                    label: const Text('Off'),
                    selected: _vidSleepMode == 0,
                    selectedColor: widget.accent,
                    onSelected: (_) {
                      _vidSleepTimer?.cancel();
                      setState(() => _vidSleepMode = 0);
                      Navigator.pop(ctx);
                      _showToast('Timer OFF');
                    },
                  ),
                  ChoiceChip(
                    label: const Text('End of video'),
                    selected: _vidSleepMode == -1,
                    selectedColor: widget.accent,
                    onSelected: (_) {
                      _vidSleepTimer?.cancel();
                      setState(() => _vidSleepMode = -1);
                      Navigator.pop(ctx);
                      _showToast('Pause at end of video');
                    },
                  ),
                  ...[15, 30, 45, 60].map(
                    (mins) => ChoiceChip(
                      label: Text('$mins min'),
                      selected: _vidSleepMode == mins,
                      selectedColor: widget.accent,
                      onSelected: (_) {
                        _vidSleepTimer?.cancel();
                        setState(() => _vidSleepMode = mins);
                        _vidSleepTimer = Timer(Duration(minutes: mins), () {
                          if (mounted) {
                            _player.pause();
                            setState(() => _vidSleepMode = 0);
                          }
                        });
                        Navigator.pop(ctx);
                        _showToast('Timer set: $mins min');
                      },
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Align(
                alignment: Alignment.centerLeft,
                child: OutlinedButton.icon(
                  icon: const Icon(Icons.edit_outlined),
                  label: const Text('Custom minutes'),
                  onPressed: () {
                    final controller = TextEditingController();
                    showDialog<void>(
                      context: ctx,
                      builder: (dialogCtx) => AlertDialog(
                        title: const Text('Set custom timer'),
                        content: TextField(
                          controller: controller,
                          autofocus: true,
                          keyboardType: TextInputType.number,
                          decoration: const InputDecoration(labelText: 'Minutes (1–1440)'),
                        ),
                        actions: [
                          TextButton(onPressed: () => Navigator.pop(dialogCtx), child: const Text('Cancel')),
                          TextButton(
                            onPressed: () {
                              final mins = int.tryParse(controller.text.trim());
                              if (mins == null || mins < 1 || mins > 1440) return;
                              _vidSleepTimer?.cancel();
                              setState(() => _vidSleepMode = mins);
                              _vidSleepTimer = Timer(Duration(minutes: mins), () {
                                if (mounted) {
                                  _player.pause();
                                  setState(() => _vidSleepMode = 0);
                                }
                              });
                              Navigator.pop(dialogCtx);
                              Navigator.pop(ctx);
                              _showToast('Timer set: $mins min');
                            },
                            child: const Text('Set'),
                          ),
                        ],
                      ),
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _openMoreMenuSheet() {
    final currentId = widget.videos.isNotEmpty ? widget.videos[_idx].id : (_title.isNotEmpty ? _title : 'file');
    bool isFav = _localFavIds.contains(currentId);

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xE6000000),
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(22))),
      builder: (ctx) => StatefulBuilder(
        builder: (stCtx, setModal) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(18, 16, 18, 22),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceAround,
                  children: [
                    _menuActionBtn(
                      icon: Icons.audiotrack_rounded,
                      label: 'Audio track',
                      accent: widget.accent,
                      active: false,
                      onTap: () {
                        Navigator.pop(ctx);
                        _openAudioTrackSheet();
                      },
                    ),
                    _menuActionBtn(
                      icon: Icons.tune_rounded,
                      label: 'Equalizer',
                      accent: widget.accent,
                      active: PlayitVideoEqualizerController.enabled,
                      onTap: () {
                        Navigator.pop(ctx);
                        PlayitVideoEqualizerController.showSheet(context, widget.accent, _player);
                      },
                    ),
                    _menuActionBtn(
                      icon: isFav ? Icons.star_rounded : Icons.star_border_rounded,
                      label: 'Favorite',
                      accent: widget.accent,
                      active: isFav,
                      onTap: () async {
                        setModal(() {
                          isFav = !isFav;
                          if (isFav) {
                            _localFavIds.add(currentId);
                          } else {
                            _localFavIds.remove(currentId);
                          }
                        });
                        widget.onToggleFav?.call(currentId);
                        final p = await SharedPreferences.getInstance();
                        await p.setStringList('fav_ids', _localFavIds.toList());
                        _showToast(isFav ? 'Added to Favorites' : 'Removed from Favorites');
                      },
                    ),
                    _menuActionBtn(
                      icon: Icons.timer_outlined,
                      label: 'Timer',
                      accent: widget.accent,
                      active: _vidSleepMode != 0,
                      onTap: () {
                        Navigator.pop(ctx);
                        _openVideoTimerSheet();
                      },
                    ),
                  ],
                ),
                const SizedBox(height: 18),
                const Text('Loop', style: TextStyle(color: Colors.white70, fontSize: 13, fontWeight: FontWeight.w600)),
                const SizedBox(height: 10),
                Row(
                  children: [
                    _loopPill(
                      icon: Icons.shuffle_rounded,
                      selected: _loopMode == 0,
                      accent: widget.accent,
                      onTap: () {
                        setModal(() => _loopMode = 0);
                        setState(() => _loopMode = 0);
                        _showToast('Shuffle');
                      },
                    ),
                    const SizedBox(width: 10),
                    _loopPill(
                      icon: Icons.repeat_one_rounded,
                      selected: _loopMode == 1,
                      accent: widget.accent,
                      onTap: () {
                        setModal(() => _loopMode = 1);
                        setState(() => _loopMode = 1);
                        _showToast('Loop one');
                      },
                    ),
                    const SizedBox(width: 10),
                    _loopPill(
                      icon: Icons.playlist_play_rounded,
                      selected: _loopMode == 2,
                      accent: widget.accent,
                      onTap: () {
                        setModal(() => _loopMode = 2);
                        setState(() => _loopMode = 2);
                        _showToast('Play next');
                      },
                    ),
                    const SizedBox(width: 10),
                    _loopPill(
                      icon: Icons.all_inclusive_rounded,
                      selected: _loopMode == 3,
                      accent: widget.accent,
                      onTap: () {
                        setModal(() => _loopMode = 3);
                        setState(() => _loopMode = 3);
                        _showToast('Random play');
                      },
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                Row(
                  children: [
                    const Icon(Icons.brightness_6_rounded, color: Colors.white70, size: 20),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Slider(
                        min: 0.0,
                        max: 1.0,
                        value: _brightness.clamp(0.0, 1.0),
                        activeColor: widget.accent,
                        inactiveColor: Colors.white24,
                        onChanged: (v) async {
                          setModal(() {
                            _brightness = v;
                            if (_nightMode) _brightnessBeforeNightMode = v;
                          });
                          setState(() {
                            _brightness = v;
                            if (_nightMode) _brightnessBeforeNightMode = v;
                          });
                          try {
                            await ScreenBrightness().setApplicationScreenBrightness(_nightMode ? min(v, 0.25).toDouble() : v);
                          } catch (_) {}
                        },
                      ),
                    ),
                    SizedBox(
                      width: 42,
                      child: Text(
                        '${(_brightness * 100).round()}%',
                        textAlign: TextAlign.end,
                        style: const TextStyle(color: Colors.white70, fontSize: 12),
                      ),
                    ),
                  ],
                ),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Row(
                      children: [
                        Icon(
                          Icons.nightlight_round,
                          color: _nightMode ? widget.accent : Colors.white70,
                          size: 20,
                        ),
                        const SizedBox(width: 10),
                        const Text('Night mode', style: TextStyle(color: Colors.white, fontSize: 15)),
                      ],
                    ),
                    Switch(
                      value: _nightMode,
                      activeColor: widget.accent,
                      onChanged: (val) async {
                        if (val) {
                          _brightnessBeforeNightMode = _brightness;
                        }
                        setModal(() => _nightMode = val);
                        setState(() => _nightMode = val);
                        final targetBrightness = val
                            ? min(_brightness, 0.25).toDouble()
                            : _brightnessBeforeNightMode;
                        try {
                          await ScreenBrightness().setApplicationScreenBrightness(targetBrightness);
                        } catch (_) {}
                        _showToast(val ? 'Night mode ON' : 'Night mode OFF');
                      },
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _menuActionBtn({
    required IconData icon,
    required String label,
    required Color accent,
    required bool active,
    required VoidCallback onTap,
  }) {
    return InkWell(
      borderRadius: BorderRadius.circular(14),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 46,
              height: 46,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: active ? accent.withValues(alpha: 0.22) : Colors.white10,
                border: Border.all(color: active ? accent : Colors.white24),
              ),
              child: Icon(icon, color: active ? accent : Colors.white, size: 22),
            ),
            const SizedBox(height: 6),
            Text(label, style: const TextStyle(fontSize: 11, color: Colors.white70)),
          ],
        ),
      ),
    );
  }

  Widget _loopPill({
    required IconData icon,
    required bool selected,
    required Color accent,
    required VoidCallback onTap,
  }) {
    return Expanded(
      child: InkWell(
        borderRadius: BorderRadius.circular(20),
        onTap: onTap,
        child: Container(
          height: 38,
          decoration: BoxDecoration(
            color: selected ? accent : Colors.white10,
            borderRadius: BorderRadius.circular(20),
          ),
          child: Icon(icon, color: selected ? Colors.black : Colors.white70, size: 20),
        ),
      ),
    );
  }

  void _openSpeedSheet() {
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xE6000000),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => Padding(
        padding: const EdgeInsets.all(20),
        child: Wrap(
          spacing: 10,
          children: [0.5, 0.75, 1.0, 1.25, 1.5, 2.0].map((sp) {
            final sel = _speed == sp;
            return ChoiceChip(
              label: Text('${sp}x'),
              selected: sel,
              selectedColor: widget.accent,
              onSelected: (_) {
                setState(() => _speed = sp);
                _player.setRate(sp);
                Navigator.pop(context);
              },
            );
          }).toList(),
        ),
      ),
    );
  }

  @override
  void dispose() {
    _hinglishDisposing = true;
    WidgetsBinding.instance.removeObserver(this);
    unawaited(ScreenBrightness().resetApplicationScreenBrightness().catchError((_) {}));
    _hideTimer?.cancel();
    _toastTimer?.cancel();
    _vidSleepTimer?.cancel();
    _zoomIndicatorTimer?.cancel();
    final translator = _hinglishTranslator;
    _hinglishTranslator = null;
    if (translator != null) unawaited(_closeHinglishTranslator(translator));
    for (final s in _subsList) {
      s.cancel();
    }
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    GlobalAudio.videoPlaybackActive.value = false;
    _player.dispose();
    _zoomController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final maxMs = max(1, _dur.inMilliseconds).toDouble();
    final valMs = _pos.inMilliseconds.clamp(0, maxMs.toInt()).toDouble();

    return Scaffold(
      backgroundColor: Colors.black,
      body: Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: _onZoomPointerDown,
        onPointerMove: _onZoomPointerMove,
        onPointerUp: _onZoomPointerEnd,
        onPointerCancel: _onZoomPointerEnd,
        child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () {
          // In lock mode, taps only reveal/hide the separate unlock button.
          // Normal playback controls remain disabled until the lock button is tapped.
          _setControlsVisible(!_showControls);
        },
        onHorizontalDragStart: (d) {
          if (_isLocked || _pinchGestureInProgress || _dur <= Duration.zero) return;
          _hideTimer?.cancel();
          _isSwipeSeeking = true;
          _isSeeking = true;
          _swipeStartX = d.localPosition.dx;
          _swipeBasePosition = _pos;
          _swipePreviewPosition = _pos;
          setState(() {});
        },
        onHorizontalDragUpdate: (d) {
          if (!_isSwipeSeeking || _isLocked || _pinchGestureInProgress) return;
          final deltaMs = ((d.localPosition.dx - _swipeStartX) * 250).round();
          final target = _swipeBasePosition + Duration(milliseconds: deltaMs);
          _swipePreviewPosition = target < Duration.zero
              ? Duration.zero
              : (target > _dur ? _dur : target);
          setState(() {});
        },
        onHorizontalDragEnd: (_) {
          if (!_isSwipeSeeking) return;
          final target = _swipePreviewPosition;
          _isSwipeSeeking = false;
          _isSeeking = false;
          _player.seek(target);
          setState(() => _pos = target);
          _setControlsVisible(true);
        },
        onHorizontalDragCancel: () {
          if (!_isSwipeSeeking) return;
          _isSwipeSeeking = false;
          _isSeeking = false;
          _setControlsVisible(true);
        },
        onDoubleTapDown: (d) {
          if (_isLocked) return;
          final w = MediaQuery.of(context).size.width;
          if (d.localPosition.dx < w * 0.4) {
            final target = _pos - const Duration(seconds: 10);
            _player.seek(target < Duration.zero ? Duration.zero : target);
            _showToast('-10s');
          } else if (d.localPosition.dx > w * 0.6) {
            final target = _pos + const Duration(seconds: 10);
            _player.seek(target > _dur ? _dur : target);
            _showToast('+10s');
          } else {
            _playing ? _player.pause() : _player.play();
          }
        },
        onVerticalDragUpdate: (d) async {
          if (_isLocked || _pinchGestureInProgress) return;
          final w = MediaQuery.of(context).size.width;
          final delta = -d.delta.dy / 220;
          if (d.localPosition.dx < w * 0.5) {
            _brightness = (_brightness + delta).clamp(0.0, 1.0).toDouble();
            if (_nightMode) _brightnessBeforeNightMode = _brightness;
            try {
              await ScreenBrightness().setApplicationScreenBrightness(_nightMode ? min(_brightness, 0.25).toDouble() : _brightness);
            } catch (_) {}
            setState(() {
              _gestureIcon = Icons.brightness_6_rounded;
              _gestureText = '${(_brightness * 100).round()}%';
            });
          } else {
            _volume = (_volume + delta).clamp(0.0, 1.0).toDouble();
            try {
              VolumeController.instance.setVolume(_volume);
            } catch (_) {}
            setState(() {
              _gestureIcon = Icons.volume_up_rounded;
              _gestureText = '${(_volume * 100).round()}%';
            });
          }
        },
        onVerticalDragEnd: (_) => setState(() => _gestureText = null),
        child: Stack(
          alignment: Alignment.center,
          children: [
            Center(
              child: Stack(
                fit: StackFit.passthrough,
                children: [
                  AnimatedBuilder(
                    animation: _zoomController,
                    builder: (_, child) => Transform(
                      alignment: Alignment.center,
                      transform: _zoomController.value,
                      child: child,
                    ),
                    child: Video(
                      controller: _videoCtrl,
                      fit: _fit,
                      controls: NoVideoControls,
                      subtitleViewConfiguration: SubtitleViewConfiguration(
                        visible: !_hinglishSubtitleEnabled,
                      ),
                    ),
                  ),
                  if (_nightMode)
                    const Positioned.fill(
                      child: IgnorePointer(
                        child: ColoredBox(color: Color(0x66000000)),
                      ),
                    ),
                ],
              ),
            ),
            if (_showZoomIndicator)
              Positioned(
                top: 28,
                left: 24,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                  decoration: BoxDecoration(
                    color: Colors.transparent,
                    border: Border.all(color: widget.accent, width: 2),
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Text('Resizing', style: TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.bold)),
                      const SizedBox(height: 8),
                      Text('$_zoomPercent%', style: const TextStyle(color: Colors.white, fontSize: 25, fontWeight: FontWeight.bold)),
                      const SizedBox(height: 6),
                      TextButton(
                        style: TextButton.styleFrom(
                          foregroundColor: widget.accent,
                          minimumSize: const Size(0, 30),
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                        ),
                        onPressed: () {
                          _zoomController.value = Matrix4.identity();
                          _zoomScale = 1.0;
                          setState(() { _zoomPercent = 100; _showZoomIndicator = false; });
                          _zoomIndicatorTimer?.cancel();
                        },
                        child: const Text('Restore'),
                      ),
                    ],
                  ),
                ),
              ),
            if (_subtitleText.isNotEmpty)
              Positioned(
                bottom: _showControls ? 95 : 28,
                left: 20,
                right: 20,
                child: Text(
                  _subtitleText,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    fontSize: 16,
                    color: Colors.white,
                    backgroundColor: const Color(0xE6000000),
                  ),
                ),
              ),
            if (_isSwipeSeeking)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
                decoration: BoxDecoration(color: const Color(0xE6000000), borderRadius: BorderRadius.circular(14)),
                child: Text(
                  '${_fmt(_swipePreviewPosition)}  [${_swipePreviewPosition >= _swipeBasePosition ? '+' : '-'}${_fmt((_swipePreviewPosition - _swipeBasePosition).abs())}]',
                  style: const TextStyle(color: Colors.white, fontSize: 17, fontWeight: FontWeight.bold),
                ),
              ),
            if (_gestureText != null)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                decoration: BoxDecoration(color: const Color(0xE6000000), borderRadius: BorderRadius.circular(14)),
                child: Text(
                  _gestureText!,
                  style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Colors.white),
                ),
              ),
            if (_toastMsg != null)
              Positioned(
                top: 72,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                  decoration: BoxDecoration(color: const Color(0xE6000000), borderRadius: BorderRadius.circular(20)),
                  child: Text(_toastMsg!, style: TextStyle(color: widget.accent, fontWeight: FontWeight.bold)),
                ),
              ),
            if (_isLocked && _showControls) ...[
              // Keep Unlock on the left and Screen Capture on the right,
              // matching the normal video-control layout.
              Positioned(
                left: 12,
                top: 0,
                bottom: 0,
                child: Center(
                  child: Material(
                    color: Colors.transparent,
                    borderRadius: BorderRadius.circular(30),
                    child: IconButton(
                      tooltip: 'Unlock',
                      icon: Icon(Icons.lock_rounded, color: widget.accent, size: 28),
                      onPressed: () {
                        setState(() {
                          _isLocked = false;
                          _showControls = true;
                        });
                        _setControlsVisible(true);
                      },
                    ),
                  ),
                ),
              ),
              Positioned(
                right: 12,
                top: 0,
                bottom: 0,
                child: Center(
                  child: Material(
                    color: Colors.transparent,
                    borderRadius: BorderRadius.circular(30),
                    child: IconButton(
                      tooltip: 'Screen Capture',
                      icon: const Icon(Icons.content_cut_rounded, color: Colors.white, size: 26),
                      onPressed: _captureFrame,
                    ),
                  ),
                ),
              ),
            ],
            if (_showControls && !_isLocked) ...[
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: Container(
                  padding: const EdgeInsets.fromLTRB(8, 28, 8, 8),
                  decoration: const BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [const Color(0xE6000000), Colors.transparent],
                    ),
                  ),
                  child: Row(
                    children: [
                      IconButton(
                        icon: const Icon(Icons.arrow_back_rounded, color: Colors.white),
                        onPressed: () => Navigator.pop(context),
                      ),
                      Expanded(
                        child: Text(
                          _title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
                        ),
                      ),
                      if (widget.videos.isNotEmpty)
                        IconButton(
                          tooltip: 'Video List',
                          icon: const Icon(Icons.list_alt_rounded, color: Colors.white),
                          onPressed: _openVideoListSheet,
                        ),
                      IconButton(
                        icon: const Icon(Icons.subtitles_rounded, color: Colors.white),
                        onPressed: _openSubtitleSheet,
                      ),
                      IconButton(
                        icon: const Icon(Icons.more_vert_rounded, color: Colors.white),
                        onPressed: _openMoreMenuSheet,
                      ),
                    ],
                  ),
                ),
              ),
              Positioned(
                left: 12,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      icon: const Icon(Icons.lock_open_rounded, color: Colors.white),
                      tooltip: 'Lock Mode',
                      onPressed: () {
                        _hideTimer?.cancel();
                        setState(() {
                          _isLocked = true;
                          _showControls = false;
                        });
                        SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
                      },
                    ),
                    IconButton(
                      icon: const Icon(Icons.screen_rotation_rounded, color: Colors.white),
                      onPressed: () {
                        setState(() => _isLandscape = !_isLandscape);
                        SystemChrome.setPreferredOrientations(
                          _isLandscape
                              ? [DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight]
                              : [DeviceOrientation.portraitUp],
                        );
                        _setControlsVisible(true);
                      },
                    ),
                  ],
                ),
              ),
              Positioned(
                right: 12,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      icon: const Icon(Icons.content_cut_rounded, color: Colors.white),
                      onPressed: _captureFrame,
                    ),
                    IconButton(
                      icon: const Icon(Icons.aspect_ratio_rounded, color: Colors.white),
                      onPressed: () {
                        setState(() {
                          if (_fit == BoxFit.contain) {
                            _fit = BoxFit.cover;
                          } else if (_fit == BoxFit.cover) {
                            _fit = BoxFit.fill;
                          } else {
                            _fit = BoxFit.contain;
                          }
                        });
                        _showToast(_fit == BoxFit.cover
                            ? 'Zoom Fill'
                            : (_fit == BoxFit.fill ? 'Stretch' : 'Fit Screen'));
                        _setControlsVisible(true);
                      },
                    ),
                  ],
                ),
              ),
              Positioned(
                bottom: 0,
                left: 0,
                right: 0,
                child: Container(
                  padding: const EdgeInsets.fromLTRB(12, 8, 12, 16),
                  decoration: const BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.bottomCenter,
                      end: Alignment.topCenter,
                      colors: [const Color(0xE6000000), Colors.transparent],
                    ),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        children: [
                          Text(_fmt(_pos), style: const TextStyle(fontSize: 12)),
                          Expanded(
                            child: Slider(
                              activeColor: widget.accent,
                              inactiveColor: Colors.white24,
                              min: 0,
                              max: maxMs,
                              value: valMs,
                              onChangeStart: (_) => setState(() => _isSeeking = true),
                              onChanged: (v) => setState(() => _pos = Duration(milliseconds: v.toInt())),
                              onChangeEnd: (v) {
                                _player.seek(Duration(milliseconds: v.toInt()));
                                setState(() => _isSeeking = false);
                                _setControlsVisible(true);
                              },
                            ),
                          ),
                          Text(_fmt(_dur), style: const TextStyle(fontSize: 12)),
                        ],
                      ),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Row(
                            children: [
                              IconButton(
                                icon: const Icon(Icons.skip_previous_rounded, color: Colors.white),
                                onPressed: _idx > 0 ? () => _loadVideo(_idx - 1) : null,
                              ),
                              IconButton(
                                icon: Icon(_playing ? Icons.pause_rounded : Icons.play_arrow_rounded, size: 32, color: Colors.white),
                                onPressed: () {
                                  _playing ? _player.pause() : _player.play();
                                  _setControlsVisible(true);
                                },
                              ),
                              IconButton(
                                icon: const Icon(Icons.skip_next_rounded, color: Colors.white),
                                onPressed: _idx + 1 < widget.videos.length ? () => _loadVideo(_idx + 1) : null,
                              ),
                            ],
                          ),
                          TextButton(
                            onPressed: _openSpeedSheet,
                            child: Text('${_speed}x', style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ],
        ),
        ),
      ),
    );
  }
}

class LiveSongVideoCover extends StatefulWidget {
  final String path;
  final double size;
  const LiveSongVideoCover({super.key, required this.path, this.size = 132});

  @override
  State<LiveSongVideoCover> createState() => _LiveSongVideoCoverState();
}

class _LiveSongVideoCoverState extends State<LiveSongVideoCover> {
  late final Player _player;
  late final VideoController _controller;
  bool _disposed = false;

  @override
  void initState() {
    super.initState();
    _player = Player();
    _controller = VideoController(_player);
    _start();
  }

  Future<void> _start() async {
    try {
      await _player.setVolume(0);
      await _player.setPlaylistMode(PlaylistMode.loop);
      if (!_disposed) await _player.open(Media(widget.path), play: true);
    } catch (error) {
      debugPrint('PLAYit Pro song video cover failed: $error');
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _player.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => SizedBox(
        width: widget.size,
        height: widget.size,
        child: Video(controller: _controller, fit: BoxFit.cover, controls: NoVideoControls),
      );
}

class VinylAudioPlayer extends StatefulWidget {
  final Color accent;
  final String? wall;
  final double opacity;
  final double blur;
  final VoidCallback? onFavChanged;
  final Set<String> favIds;
  final Function(String)? onToggleFav;
  final Map<String, String> songArts;

  const VinylAudioPlayer({
    super.key,
    required this.accent,
    this.wall,
    required this.opacity,
    required this.blur,
    this.onFavChanged,
    this.favIds = const {},
    this.onToggleFav,
    this.songArts = const {},
  });

  @override
  State<VinylAudioPlayer> createState() => _VinylAudioPlayerState();
}

class _VinylAudioPlayerState extends State<VinylAudioPlayer> with TickerProviderStateMixin {
  late AnimationController _spin;
  late AnimationController _vizCtrl;
  Set<String> _favs = {};
  Map<String, String> _songArts = {};
  String? _toastMsg;
  Timer? _toastTimer;

  @override
  void initState() {
    super.initState();
    _spin = AnimationController(vsync: this, duration: const Duration(seconds: 14))..repeat();
    _vizCtrl = AnimationController(vsync: this, duration: const Duration(milliseconds: 900))..repeat();
    _loadPrefs();
  }

  Future<void> _loadPrefs() async {
    final p = await SharedPreferences.getInstance();
    final f = p.getStringList('fav_ids') ?? [];
    final keys = p.getStringList('art_keys') ?? [];
    final m = <String, String>{};
    for (final k in keys) {
      final path = p.getString('art_$k');
      if (path != null) m[k] = path;
    }
    if (mounted) {
      setState(() {
        _favs = f.toSet();
        _songArts = m;
      });
    }
  }

  void _showToast(String msg) {
    _toastTimer?.cancel();
    setState(() => _toastMsg = msg);
    _toastTimer = Timer(const Duration(seconds: 1), () {
      if (mounted) setState(() => _toastMsg = null);
    });
  }

  String _fmt(Duration d) {
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  void _openEqualizer() {
    PlayitEqualizerController.showSheet(
      context,
      widget.accent,
      audioSessionId: GlobalAudio.player.androidAudioSessionId,
    );
  }

  void _openSleepTimer() {
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xE6000000),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Wrap(
              spacing: 10,
              children: [0, 15, 30, 45, 60].map((m) {
                return ChoiceChip(
                  label: Text(m == 0 ? 'Off' : '$m min'),
                  selected: GlobalAudio.sleepMode == m,
                  selectedColor: widget.accent,
                  onSelected: (_) {
                    GlobalAudio.setSleepTimer(m);
                    Navigator.pop(context);
                    _showToast(m == 0 ? 'Sleep Timer Off' : 'Sleep Timer: $m min');
                  },
                );
              }).toList(),
            ),
            const SizedBox(height: 12),
            Align(
              alignment: Alignment.centerLeft,
              child: OutlinedButton.icon(
                icon: const Icon(Icons.edit_outlined),
                label: const Text('Custom minutes'),
                onPressed: () {
                  final controller = TextEditingController();
                  showDialog<void>(
                    context: context,
                    builder: (dialogCtx) => AlertDialog(
                      title: const Text('Set custom sleep timer'),
                      content: TextField(
                        controller: controller,
                        autofocus: true,
                        keyboardType: TextInputType.number,
                        decoration: const InputDecoration(labelText: 'Minutes (1–1440)'),
                      ),
                      actions: [
                        TextButton(
                          onPressed: () => Navigator.pop(dialogCtx),
                          child: const Text('Cancel'),
                        ),
                        TextButton(
                          onPressed: () {
                            final mins = int.tryParse(controller.text.trim());
                            if (mins == null || mins < 1 || mins > 1440) return;
                            GlobalAudio.setSleepTimer(mins);
                            Navigator.pop(dialogCtx);
                            Navigator.pop(context);
                            _showToast('Sleep Timer: $mins min');
                          },
                          child: const Text('Set'),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  void dispose() {
    _spin.dispose();
    _vizCtrl.dispose();
    _toastTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<AssetEntity?>(
      valueListenable: GlobalAudio.currentSong,
      builder: (_, song, __) {
        if (song == null) return const Scaffold(backgroundColor: Colors.black);
        final isFav = _favs.contains(song.id);

        return AppWallpaperBackground(wall: widget.wall, opacity: 0.0, blur: 0.0, child: Container(
          decoration: BoxDecoration(
            color: GlobalAudio.appWallpaperVideoPath.value != null ? Colors.transparent : const Color(0xE6000000),
            image: widget.wall != null && GlobalAudio.appWallpaperVideoPath.value == null ? DecorationImage(image: FileImage(File(widget.wall!)), fit: BoxFit.cover) : null,
          ),
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: widget.blur, sigmaY: widget.blur),
            child: Scaffold(
              backgroundColor: Colors.black.withValues(alpha: (widget.wall != null || GlobalAudio.appWallpaperVideoPath.value != null) ? widget.opacity : 0.0),
              appBar: AppBar(
                backgroundColor: Colors.transparent,
                title: Text(song.title ?? 'Unknown Track', maxLines: 1, overflow: TextOverflow.ellipsis),
              ),
              body: Stack(
                alignment: Alignment.center,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 8, 12, 24),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        const Spacer(flex: 2),
                        SizedBox(
                          width: 290,
                          height: 290,
                          child: Stack(
                            alignment: Alignment.center,
                            children: [
                              RepaintBoundary(
                                child: AnimatedBuilder(
                                  animation: _vizCtrl,
                                  builder: (_, __) => CustomPaint(
                                    size: const Size(290, 290),
                                    painter: _CircleVisualizerPainter(
                                      phase: _vizCtrl.value,
                                      isPlaying: GlobalAudio.player.playing,
                                      color: widget.accent,
                                    ),
                                  ),
                                ),
                              ),
                              RotationTransition(
                                turns: _spin,
                                child: Container(
                                  width: 205,
                                  height: 205,
                                  decoration: BoxDecoration(
                                    shape: BoxShape.circle,
                                    color: Colors.black,
                                    border: Border.all(color: Colors.white12, width: 3),
                                    boxShadow: [BoxShadow(color: widget.accent.withValues(alpha: 0.25), blurRadius: 20)],
                                  ),
                                  child: Center(
                                    child: ClipOval(
                                      child: ValueListenableBuilder<int>(
                                        valueListenable: GlobalAudio.songVideoCoverRevision,
                                        builder: (_, __, ___) {
                                          final videoPath = GlobalAudio.songVideoCovers[song.id];
                                          if (videoPath != null && File(videoPath).existsSync()) {
                                            return LiveSongVideoCover(
                                              key: ValueKey('song-video-cover-${song.id}-$videoPath'),
                                              path: videoPath,
                                            );
                                          }
                                          return (_songArts[song.id] != null && File(_songArts[song.id]!).existsSync())
                                              ? Image(
                                                  image: ResizeImage(FileImage(File(_songArts[song.id]!)), width: 400),
                                                  width: 132, height: 132, fit: BoxFit.cover,
                                                )
                                              : Container(
                                                  width: 132, height: 132,
                                                  decoration: const BoxDecoration(shape: BoxShape.circle, color: Colors.black),
                                                  child: Icon(Icons.music_note_rounded, color: widget.accent, size: 42),
                                                );
                                        },
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                        const Spacer(flex: 2),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                          children: [
                            IconButton(
                              icon: Icon(isFav ? Icons.star_rounded : Icons.star_border_rounded, color: isFav ? widget.accent : Colors.white70, size: 28),
                              onPressed: () async {
                                final p = await SharedPreferences.getInstance();
                                setState(() {
                                  if (isFav) {
                                    _favs.remove(song.id);
                                  } else {
                                    _favs.add(song.id);
                                  }
                                });
                                await p.setStringList('fav_ids', _favs.toList());
                                widget.onFavChanged?.call();
                                widget.onToggleFav?.call(song.id);
                              },
                            ),
                            IconButton(
                              icon: Icon(
                                Icons.tune_rounded,
                                color: PlayitEqualizerController.enabled ? widget.accent : Colors.white70,
                                size: 26,
                              ),
                              onPressed: _openEqualizer,
                            ),
                            Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                IconButton(
                                  visualDensity: VisualDensity.compact,
                                  icon: Icon(Icons.timer_outlined, color: GlobalAudio.sleepMode > 0 ? widget.accent : Colors.white70, size: 26),
                                  onPressed: _openSleepTimer,
                                ),
                                ValueListenableBuilder<int>(
                                  valueListenable: GlobalAudio.sleepRemainingSec,
                                  builder: (_, seconds, __) {
                                    if (seconds <= 0) return const SizedBox.shrink();
                                    final h = seconds ~/ 3600;
                                    final m = (seconds % 3600) ~/ 60;
                                    final sec = seconds % 60;
                                    final label = h > 0
                                        ? '${h.toString().padLeft(2, '0')}:${m.toString().padLeft(2, '0')}:${sec.toString().padLeft(2, '0')}'
                                        : '${m.toString().padLeft(2, '0')}:${sec.toString().padLeft(2, '0')}';
                                    return Text(label, style: TextStyle(color: widget.accent, fontSize: 10, fontWeight: FontWeight.w600));
                                  },
                                ),
                              ],
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        StreamBuilder<Duration>(
                          stream: GlobalAudio.player.positionStream,
                          builder: (_, snap) {
                            final pos = snap.data ?? Duration.zero;
                            final rawDur = GlobalAudio.player.duration;
                            final fallbackDur = Duration(seconds: song.duration > 0 ? song.duration : 1);
                            final dur = (rawDur != null && rawDur.inSeconds > 1) ? rawDur : fallbackDur;
                            final maxMs = max(1, dur.inMilliseconds).toDouble();
                            final valMs = pos.inMilliseconds.clamp(0, maxMs.toInt()).toDouble();
                            return Column(
                              children: [
                                Slider(
                                  activeColor: widget.accent,
                                  inactiveColor: Colors.white24,
                                  min: 0,
                                  max: maxMs,
                                  value: valMs,
                                  onChanged: (v) => GlobalAudio.player.seek(Duration(milliseconds: v.toInt())),
                                ),
                                Padding(
                                  padding: const EdgeInsets.symmetric(horizontal: 20),
                                  child: Row(
                                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                    children: [
                                      Text(_fmt(pos), style: const TextStyle(fontSize: 12, color: Colors.white70)),
                                      Text(_fmt(dur), style: const TextStyle(fontSize: 12, color: Colors.white70)),
                                    ],
                                  ),
                                ),
                              ],
                            );
                          },
                        ),
                        const SizedBox(height: 8),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                          children: [
                            IconButton(
                              icon: Icon(Icons.shuffle_rounded, color: GlobalAudio.playMode == 2 ? widget.accent : Colors.white54),
                              onPressed: () async {
                                GlobalAudio.playMode = GlobalAudio.playMode == 2 ? 0 : 2;
                                await GlobalAudio.player.setShuffleModeEnabled(GlobalAudio.playMode == 2);
                                await GlobalAudio.savePlayMode();
                                if (mounted) setState(() {});
                              },
                            ),
                            IconButton(
                              icon: const Icon(Icons.skip_previous_rounded, size: 36, color: Colors.white),
                              onPressed: GlobalAudio.prev,
                            ),
                            StreamBuilder<ja.PlayerState>(
                              stream: GlobalAudio.player.playerStateStream,
                              builder: (_, snap) {
                                final playing = snap.data?.playing ?? false;
                                return GestureDetector(
                                  onTap: () => playing ? GlobalAudio.player.pause() : GlobalAudio.player.play(),
                                  child: CircleAvatar(
                                    radius: 30,
                                    backgroundColor: widget.accent,
                                    child: Icon(
                                      playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                                      size: 36,
                                      color: Colors.black,
                                    ),
                                  ),
                                );
                              },
                            ),
                            IconButton(
                              icon: const Icon(Icons.skip_next_rounded, size: 36, color: Colors.white),
                              onPressed: GlobalAudio.next,
                            ),
                            IconButton(
                              icon: Icon(
                                GlobalAudio.playMode == 1 ? Icons.repeat_one_rounded : Icons.repeat_rounded,
                                color: GlobalAudio.playMode == 1 ? widget.accent : Colors.white54,
                              ),
                              onPressed: () async {
                                GlobalAudio.playMode = GlobalAudio.playMode == 1 ? 0 : 1;
                                await GlobalAudio.player.setLoopMode(
                                  GlobalAudio.playMode == 1 ? ja.LoopMode.one : ja.LoopMode.all,
                                );
                                await GlobalAudio.savePlayMode();
                                if (mounted) setState(() {});
                              },
                            ),
                          ],
                        ),
                        const Spacer(),
                      ],
                    ),
                  ),
                  if (_toastMsg != null)
                    Positioned(
                      top: 20,
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                        decoration: BoxDecoration(color: const Color(0xE6000000), borderRadius: BorderRadius.circular(20)),
                        child: Text(_toastMsg!, style: TextStyle(color: widget.accent, fontWeight: FontWeight.bold)),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ));
      },
    );
  }
}

class _CircleVisualizerPainter extends CustomPainter {
  final double phase;
  final bool isPlaying;
  final Color color;

    const _CircleVisualizerPainter({
    required this.phase,
    required this.isPlaying,
    required this.color,
  });

  @override
  void paint(Canvas canvas, Size size) {
    
    final center = Offset(size.width / 2, size.height / 2);
    const innerR = 110.0;
    const bars = 72;
    final paint = Paint()
      ..color = color.withValues(alpha: 0.85)
      ..strokeWidth = 2.4
      ..strokeCap = StrokeCap.round;

    for (int i = 0; i < bars; i++) {
      final angle = (i / bars) * 2 * pi;
      final wave = isPlaying
          ? (sin(angle * 4 + phase * 2 * pi).abs() * 14.0) +
              (cos(angle * 7 - phase * 4 * pi).abs() * 8.0) +
              3.0
          : 3.0;
      final p1 = Offset(center.dx + cos(angle) * innerR, center.dy + sin(angle) * innerR);
      final p2 = Offset(center.dx + cos(angle) * (innerR + wave), center.dy + sin(angle) * (innerR + wave));
      canvas.drawLine(p1, p2, paint);
    }
  }

  @override
  bool shouldRepaint(covariant _CircleVisualizerPainter old) =>
      old.phase != phase || old.isPlaying != isPlaying || old.color != color;
}


