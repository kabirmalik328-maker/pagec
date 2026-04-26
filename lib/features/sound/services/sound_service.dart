import 'dart:async';
import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/services.dart';

class SoundService {
  SoundService();

  final AudioPlayer _player = AudioPlayer();
  final AudioPlayer _sfxPlayer = AudioPlayer();
  bool _musicEnabled = true;
  bool _soundEnabled = true;
  bool _hapticsEnabled = true;
  bool _backgroundStarted = false;

  bool get musicEnabled => _musicEnabled;
  bool get soundEnabled => _soundEnabled;
  bool get hapticsEnabled => _hapticsEnabled;

  Future<void> setMusicEnabled(bool value) async {
    _musicEnabled = value;
    if (value) {
      unawaited(startBackgroundMusic());
    } else {
      unawaited(stopBackgroundMusic());
    }
  }

  void setSoundEnabled(bool value) {
    _soundEnabled = value;
    if (!value) {
      _sfxPlayer.stop();
    }
  }

  void setHapticsEnabled(bool value) {
    _hapticsEnabled = value;
  }

  Future<void> startBackgroundMusic() async {
    if (!_musicEnabled) return;
    if (_backgroundStarted) return; // Don't start if already playing

    try {
      if (_player.state == PlayerState.playing) return;
      await _player.setReleaseMode(ReleaseMode.loop);
      await _player.setVolume(0.55);
      await _player.play(AssetSource('audio/piano_bg.mp3'));
      _backgroundStarted = true;
    } catch (_) {
      _backgroundStarted = false;
    }
  }

  Future<void> stopBackgroundMusic() async {
    try {
      _backgroundStarted = false;
      await _player.stop(); 
      await _player.release(); // Fully release resources to ensure it stops
    } catch (_) {}
  }

  Future<void> playBrushFeedback() async {
    if (_hapticsEnabled) await HapticFeedback.selectionClick();
    // Optional: play a very quiet brush sound if sound is enabled
  }

  Future<void> playFillFeedback() async {
    if (_hapticsEnabled) await HapticFeedback.lightImpact();
    if (_soundEnabled) {
      try {
        await _sfxPlayer.play(AssetSource('audio/piano_tap.mp3'));
      } catch (_) {}
    }
  }

  Future<void> playCompletionFeedback() async {
    if (_hapticsEnabled) await HapticFeedback.mediumImpact();
    if (_soundEnabled) {
      try {
        // Only play a short tap sound for completion feedback to avoid 
        // overlapping with background music or playing it when music is off.
        await _sfxPlayer.play(AssetSource('audio/piano_tap.mp3'));
      } catch (_) {}
    }
  }
}
