import '../services/review_prompt.dart';
import '../utils/app_language.dart';
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:screen_brightness/screen_brightness.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../services/app_analytics.dart';
import '../services/native_bridge.dart';
import '../theme.dart';
import '../utils/ab_loop.dart';
import '../utils/audio_lang.dart';
import '../utils/gesture_ticks.dart';
import '../utils/app_volume.dart';
import '../utils/ai_subtitles.dart';
import '../utils/crash_log.dart';
import '../utils/fit.dart';
import '../utils/format.dart';
import '../utils/karaoke.dart';
import '../utils/local_store.dart';
import '../utils/network_headers.dart'
    show kMaxPlayerUserAgent, kVlcFallbackUserAgent;
import '../utils/mpv_errors.dart';
import '../utils/tmdb.dart' show TrailerStreams, TrailerVariant;
import '../utils/mpv_filters.dart';
import '../utils/player_settings.dart';
import '../utils/queue_math.dart';
import '../utils/resume.dart';
import '../utils/srt.dart';
import '../utils/video_zoom.dart';
import '../utils/watch_stats.dart';
import 'player_settings_screen.dart';

class PlayerScreen extends StatefulWidget {
  const PlayerScreen({
    super.key,
    required this.path,
    required this.title,
    this.queueIds = const [],
    this.queueStart = 0,
    this.isStream = false,
    this.meta = const {},
    this.isLiveTv = false,
    this.trailerVariants,
    this.trailerCurrentKey,
    this.trailerResolver,
    this.trailerAudioUrl,
    this.trailerFallbackUrl,
    this.trailerThumbUrl,
  });

  const PlayerScreen.stream({
    super.key,
    required this.path,
    required this.title,
    this.isLiveTv = false,
    this.trailerVariants,
    this.trailerCurrentKey,
    this.trailerResolver,
    this.trailerAudioUrl,
    this.trailerFallbackUrl,
    this.trailerThumbUrl,
  }) : queueIds = const [],
       queueStart = 0,
       isStream = true,
       meta = const {};

  final String path;
  final String title;
  final List<String> queueIds;
  final int queueStart;
  final bool isStream;
  final Map<String, String> meta;

  /// v1.0.1+63: true when this stream came from the built-in LIVE TV
  /// screen — shows a buffer PERCENTAGE instead of the plain loading
  /// circle (live IPTV can take a while to open) and counts as an
  /// iptv_play in the activity stats instead of a generic stream open.
  final bool isLiveTv;

  /// v1.0.1+19 — TRAILER-ONLY language switcher. These three are set
  /// ONLY when the screen plays a YouTube trailer (never for device
  /// videos): the available dub variants straight from TMDB (Hindi
  /// first), the currently playing variant's key, and the resolver that
  /// turns a YouTube key into a direct stream URL. When [trailerVariants]
  /// has 2+ entries a translate button appears in the player's top bar.
  final List<TrailerVariant>? trailerVariants;
  final String? trailerCurrentKey;
  final Future<TrailerStreams?> Function(String youtubeKey)? trailerResolver;

  /// v1.0.1+20: non-null when the current trailer stream is video-only
  /// (a >=720p DASH stream) so its audio arrives as a separate track
  /// that mpv attaches via the `audio-file` property.
  final String? trailerAudioUrl;

  /// v1.0.1+24: muxed (<=360p) safety-net URL for the same trailer —
  /// opened once when the engine rejects the video-only + separate-audio
  /// pair, so a trailer degrades instead of ending in "can't be played".
  final String? trailerFallbackUrl;

  /// v1.0.1+23: YouTube thumbnail shown as a poster while the trailer
  /// stream opens/buffers (TRAILER-ONLY — never set for device videos).
  final String? trailerThumbUrl;

  /// v30: true while any player screen is open — the "Continue watching"
  /// deep link uses it to never stack a second player over a running one.
  static bool isOpen = false;

  @override
  State<PlayerScreen> createState() => _PlayerScreenState();
}

enum _DragMode { undecided, brightness, volume, seek, pan, zoom, cant }

enum _PlayerMenuAction { info, eq, screenshot, cast, pip, sleep }

enum _SleepChoiceKind { off, minutes, untilEnd }

class _SleepChoice {
  const _SleepChoice._(this.kind, [this.minutes]);
  const _SleepChoice.off() : this._(_SleepChoiceKind.off);
  const _SleepChoice.untilEnd() : this._(_SleepChoiceKind.untilEnd);
  const _SleepChoice.minutes(int value)
    : this._(_SleepChoiceKind.minutes, value);

  final _SleepChoiceKind kind;
  final int? minutes;
}

class _PlayerScreenState extends State<PlayerScreen>
    with WidgetsBindingObserver {
  static const _native = MethodChannel('maxplayer/native');

  late final Player _player;
  late final VideoController _controller;
  final ResumeStore _resume = ResumeStore();
  final PlayerSettings _settings = PlayerSettings.instance;

  int _reviewPlaybackSeconds = 0;
  StreamSubscription<bool>? _playingSub;
  StreamSubscription<bool>? _bufferingSub;
  StreamSubscription<double>? _bufferPctSub;
  StreamSubscription<bool>? _completedSub;
  StreamSubscription<String>? _errorSub;
  StreamSubscription<Tracks>? _tracksSub;

  /// v1.0.1+19 trailer language switching state (null for device videos).
  String? _trailerKey;
  String? _trailerAudioUrl;
  String? _trailerFallbackUrl;
  String? _trailerThumbUrl;
  bool _trailerMuxedFallbackTried = false;
  bool _appliedTrailerAudio = false;

  /// v1.0.1+25: engine error lines collected during a TRAILER playback,
  /// surfaced verbatim in the failure dialog (COPY REPORT) so bug
  /// reports carry the REAL mpv error instead of a generic snack.
  final List<String> _trailerEngineErrors = [];
  bool _trailerSwitching = false;
  Timer? _hideTimer;
  Timer? _saveTimer;
  Timer? _indicatorTimer;
  Timer? _sleepTimer;
  VoidCallback? _settingsListener;

  late String _title;
  String _currentPath = '';
  int _queueIndex = 0;
  // v1.0.1 fix 3: queue transport modes (same buttons as the audio player).
  bool _shuffleQueue = false;
  AudioRepeatMode _queueRepeat = AudioRepeatMode.off;
  bool _ready = false;
  bool _failed = false;

  /// v1.0.20: one-shot hedge for the volume boost — see _playingSub below.
  /// Guards _open against superseded async completions (queue-next
  /// racing a normal open): only the newest generation may touch
  /// the engine after an await. (Replaces the old one-shot
  /// _volumeMaxArmed flag: the ceiling is now re-asserted on every
  /// play transition, so no latch is needed.)
  int _openGen = 0;
  bool _buffering = false;
  // v1.0.1+63: live TV buffer percentage (0-100) shown during fills.
  double _bufferPct = 0;
  bool _controlsVisible = true;
  bool _boost = false;
  bool _locked = false;
  FitMode _fitMode = FitMode.fit;

  _DragMode _drag = _DragMode.undecided;
  Offset _dragStart = Offset.zero;
  Offset _focalBase = Offset.zero;
  double _zoom = 1;
  double _zoomBase = 1;
  double _levelValue = 0;
  double _brightnessStart = 0;
  double _volumeStart = 0;
  int _lastBrightnessPct = -1;
  int _lastVolumePct = -1;
  Offset _pan = Offset.zero;
  Offset _panBase = Offset.zero;
  int _ladderBaseIndex = 0;
  int _scaleStartMs = 0;
  double _pinchTravelPx = 0;
  bool _pinchScaled = false;
  double _lastDoubleTapDx = 0;
  bool _rotationLocked = false;

  // Old-player transient "sign": one pill that pops in (scale + fade) for
  // every gesture/fit/lock message and fades back out after 900ms.
  String? _indicatorText;
  IconData? _indicatorIcon;
  String? _indicatorKey;
  Duration? _seekPreview;
  Duration _scrubStart = Duration.zero;
  int _lastSeekSecond = -1;

  AbState _ab = AbState.off;
  final List<double> _bands = List<double>.from(
    equalizerPresets['Flat'] ?? const [0, 0, 0, 0, 0],
  );
  bool _dialogueBoost = false;
  bool _enhance = false;

  bool _karaoke = false;

  // Karaoke subtitle state (old app's live sub-text observer port).
  // media_kit already observes mpv's `sub-text` and publishes it on
  // `stream.subtitle`, so we listen there and fetch `sub-start`/`sub-end` on
  // demand instead of double-observing (which would throw).
  SrtCue? _karaokeLiveCue;
  List<SrtCue> _karaokeSidecar = const [];
  bool _karaokeObserverStarted = false;
  StreamSubscription<List<String>>? _karaokeSubTextSub;

  String _toneMapping = 'auto';
  bool _sleepUntilEnd = false;

  /// v1.0.21: wall-clock arm moment + 1s ticker drive the live countdown
  /// chip (`Sleep 29:58`) — the primary timer still does the pausing.
  DateTime? _sleepEndsAt;
  Timer? _sleepTick;
  bool _softwareDecodeRetried = false;
  bool _uaRetried = false;
  bool _resumePromptOpen = false;

  // Scrub thumbnail strip (native MediaMetadataRetriever frames).
  String? _thumbStripFor;
  String? _thumbStripDir;

  @override
  void initState() {
    super.initState();
    PlayerScreen.isOpen = true;
    WidgetsBinding.instance.addObserver(this);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    // MX/VLC-style rotation: the player rotates by accelerometer even when
    // the phone's system auto-rotate switch is OFF.
    unawaited(_native.invokeMethod('enableSensorRotate'));
    _title = widget.title;
    _trailerKey = widget.trailerCurrentKey;
    _trailerAudioUrl = widget.trailerAudioUrl;
    _trailerFallbackUrl = widget.trailerFallbackUrl;
    _trailerThumbUrl = widget.trailerThumbUrl;
    _currentPath = widget.path;
    _queueIndex = widget.queueStart;
    _player = Player();
    _controller = VideoController(_player);
    // v1.0.1+62: HLS/IPTV friendliness — longer timeout + cache for streams.
    unawaited(_applyStreamTuning());
    // v1.0.1+63: anonymous activity counters (no names/URLs ever leave).
    if (widget.isStream && widget.isLiveTv) {
      AppAnalytics.instance.bumpDaily(iptvPlayed: 1);
      AppAnalytics.instance.log('iptv_play');
    } else if (widget.isStream) {
      AppAnalytics.instance.bumpDaily(streamsOpened: 1);
      AppAnalytics.instance.log('stream_open');
    } else {
      AppAnalytics.instance.bumpDaily(videosPlayed: 1);
      AppAnalytics.instance.log('video_play');
    }
    _settingsListener = () {
      if (!mounted) return;
      setState(() {});
      // v1.0.11: mirror the boost toggle into the volume store.
      unawaited(AppVolume.instance.setBoostEnabled(_settings.volumeBoost));
      if (_settings.autoHide && _player.state.playing) {
        _scheduleHide();
      } else if (!_settings.autoHide) {
        _hideTimer?.cancel();
      }
    };
    _settings.addListener(_settingsListener!);
    // `maxplayer/native` now has exactly ONE incoming-event handler,
    // registered by NativeBridge.ensureNativeHandler in main() — a second
    // setMethodCallHandler here would silently replace it and break the
    // AI-subtitle and voice events — so PiP routes through the shared
    // dispatcher instead.
    NativeBridge.pipToggleListener = () {
      unawaited(_player.playOrPause());
    };
    // v1.0.10 device-independent volume: the store owns the level; the
    // player mirrors it into mpv, and hardware keys are handed to us by
    // the native side for as long as this screen is alive.
    AppVolume.instance.addListener(_applyVolume);
    // v1.0.13 STABILITY: no engine touch before open() resolves — mpv
    // property writes during/before open() take the whole process down on
    // some devices (crash-on-second-launch regression of v1.0.10). Load
    // the store here but do NOT mirror into mpv from initState anymore.
    unawaited(AppVolume.instance.load());
    NativeBridge.volumeKeyListener = (dir) {
      unawaited(_onVolumeKey(dir));
    };
    unawaited(NativeBridge.setVolumeKeyIntercept(true));
    // v1.0.1+16: raise the Android media stream to max ONCE per player
    // session — before this, an in-app volume of 100% was capped by the
    // untouched system stream ("100% feels like 50%").
    unawaited(NativeBridge.maxOutMediaVolume());
    // mpv caps `volume` at 100 unless told otherwise — the boost ceiling is
    // (re)applied AFTER open() in _open(); never call _mpvSet from here.
    unawaited(
      _settings.load().then((_) {
        if (!mounted) return;
        // Start the session in the fit mode chosen in Settings (default: Fit).
        setState(() {
          _fitMode = FitMode
              .values[_settings.defaultFit.clamp(0, FitMode.values.length - 1)];
        });
        // Re-apply the remembered playback speed (it races _open() below, so
        // _open() re-applies it again once the file is actually loaded).
        unawaited(_player.setRate(_settings.playbackRate));
      }),
    );
    _open(_currentPath, offerResume: true);
    _playingSub = _player.stream.playing.listen((playing) {
      if (playing) {
        WakelockPlus.enable();
        if (_settings.autoHide) _scheduleHide();
        // v1.0.20 boost hedge: mpv can silently reset options written
        // during open() once the playback core finishes loading the file.
        // The engine is fully warm at the first playing event — this is
        // the one spot where a 'volume-max' write is guaranteed to stick;
        // re-applying the gain afterwards re-covers a level that was
        // already clamped by a lost/ignored ceiling.
        unawaited(
          _mpvSet('volume-max', '200').then((_) {
            _applyVolume();
            // Re-assert the device stream at max on every play: the
            // user may have lowered it via the shade/Bluetooth panel
            // since the player opened, which silently re-caps the
            // in-app scale at the system level (the +90 regression).
            unawaited(NativeBridge.maxOutMediaVolume());
          }),
        );
      } else {
        WakelockPlus.disable();
        unawaited(_savePosition());
      }
      unawaited(_native.invokeMethod('updatePipPlaying', {'playing': playing}));
      if (mounted) setState(() {});
    });
    _bufferPctSub = _player.stream.bufferingPercentage.listen((pct) {
      if (mounted) setState(() => _bufferPct = pct);
    });
    _bufferingSub = _player.stream.buffering.listen((b) {
      if (mounted) setState(() => _buffering = b);
    });
    _completedSub = _player.stream.completed.listen((done) {
      if (done) {
        if (_sleepUntilEnd) {
          _sleepUntilEnd = false;
          if (mounted) setState(() {});
          _emitSnack('Sleep timer — video ended');
        }
        unawaited(_playNext(fromCompletion: true));
      }
    });
    _errorSub = _player.stream.error.listen((e) {
      _onError(e);
    });
    // Refresh track pickers whenever mpv reports a new track list.
    _tracksSub = _player.stream.tracks.listen((t) {
      if (mounted) setState(() {});
    });
    _saveTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      unawaited(_savePosition());
      if (_player.state.playing &&
          !_player.state.buffering &&
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
        _reviewPlaybackSeconds += 5;
      }
      // Watch-time statistics (same 5s tick as the old player): count a
      // bucket whenever a local video is actually playing.
      if (_player.state.playing && !widget.isStream) {
        unawaited(
          WatchStatsStore.instance.recordPlay(
            5,
            path: _currentPath,
            title: _title,
          ),
        );
      }
    });
  }

  /// v1.0.1+12: network URLs get a browser-style User-Agent — many IPTV
  /// endpoints 403 (or hang, then mpv errors "can't be played") the default
  /// libmpv agent. Resolved once per Media cache-entry.
  Media _mediaFor(String path, {String? userAgent}) {
    final u = Uri.tryParse(path);
    if (u != null && (u.isScheme('http') || u.isScheme('https'))) {
      return Media(
        path,
        httpHeaders: {
          'User-Agent': userAgent ?? kMaxPlayerUserAgent,
          'Accept': '*/*',
          'Connection': 'keep-alive',
          // Same-origin Referer — a lot of IPTV CDNs fingerprint on it.
          // v1.0.1+24: EXCEPT googlevideo — a self-Referer there trips its
          // hotlink/throttle heuristics on some networks.
          if (!u.host.endsWith('googlevideo.com'))
            'Referer': '${u.scheme}://${u.host}/',
        },
      );
    }
    return Media(path);
  }

  Future<void> _open(String path, {required bool offerResume}) async {
    CrashLog.crumb('player.open', {'path': path});
    final gen = ++_openGen;
    try {
      await _player.open(_mediaFor(path), play: true);
      if (!mounted || gen != _openGen) return; // superseded/disposed mid-open
      // v1.0.1+20: trailer-only — attach (or clear) the separate audio
      // track that 720p+ video-only DASH streams arrive with. Device
      // videos never take this branch.
      // v1.0.1+24: never send an EMPTY 'audio-file' set — it adds no
      // reliability and produced junk error lines from mpv. Apply only a
      // real audio track; clear ONCE when returning to a muxed stream.
      final trailerAudio = _trailerAudioUrl;
      if (trailerAudio != null && trailerAudio.isNotEmpty) {
        await _mpvSet('audio-file', trailerAudio);
        _appliedTrailerAudio = true;
      } else if (_appliedTrailerAudio) {
        await _mpvSet('audio-file', '');
        _appliedTrailerAudio = false;
      }
      // Keep the remembered playback speed across videos (v29): mpv can
      // reset the rate while a new file loads, so re-apply it here too.
      unawaited(_player.setRate(_settings.playbackRate));
      await _mpvSet('volume-max', '200');
      if (mounted) setState(() => _ready = true);
      // v1.0.13: mirror the store only once the file is loaded —
      // the single safe point (pre-159 ordering).
      _applyVolume();
      // v1.0.20 boost forensics: read the property BACK and log what we
      // asked for vs what the engine actually has — if a device's mpv
      // ever clamps the boost region to 100/130, the evidence lands in
      // events.jsonl ('set' vs 'read' mismatch) instead of silence.
      final gainNow = AppVolume.instance.mpvGain;
      unawaited(
        _mpvGet('volume').then(
          (read) => CrashLog.crumb('player.volume_verify', {
            'gain': gainNow.round(),
            'mode': gainNow > 100.5 ? 'boost_af' : 'softvol',
            'volume_prop_read': read,
            'path': path,
          }),
        ),
      );
      unawaited(_ensureThumbStrip(path));
      unawaited(_applyPerformanceMode());
      if (offerResume && !widget.isStream) {
        unawaited(_offerResume());
      }
    } catch (e) {
      _onError(e);
    }
  }

  Future<void> _mpvSet(String key, String value) async {
    try {
      final platform = _player.platform;
      if (platform != null) {
        await (platform as dynamic).setProperty(key, value);
      }
    } catch (e) {
      // Never swallow silently: a dead property path is exactly what made
      // volume feel stuck with no trace.
      CrashLog.error('player.mpv_set_failed', e, {'key': key, 'value': value});
    }
  }

  Future<String?> _mpvGet(String key) async {
    try {
      final platform = _player.platform;
      if (platform == null) return null;
      final v = await (platform as dynamic).getProperty(key) as String?;
      return (v != null && v.isNotEmpty) ? v : null;
    } catch (_) {
      return null;
    }
  }

  // VLC-style low-end profile (old-player "Performance mode"): drop late
  // frames instead of letting A/V drift, and lighten software decode.
  static const Map<String, String> _kLowPerfProps = {
    'framedrop': 'decoder+vo',
    'vd-lavc-skiploopfilter': 'all',
    'vd-lavc-skipframe': 'nonref',
    'vd-lavc-skipidct': 'nonref',
  };
  static const Map<String, String> _kLowPerfRestore = {
    'framedrop': 'no',
    'vd-lavc-skiploopfilter': 'nonref',
    'vd-lavc-skipframe': 'default',
    'vd-lavc-skipidct': 'default',
  };
  bool _lowPerfActive = false;

  /// Applies PlayerSettings.performanceMode ('on' forces the profile;
  /// 'auto'/'off' keep mpv defaults - the old app's 'auto' only enabled it
  /// on low-RAM devices). Safe to call repeatedly.
  Future<void> _applyPerformanceMode() async {
    final want = _settings.performanceMode == 'on';
    if (want == _lowPerfActive) return;
    _lowPerfActive = want;
    final map = want ? _kLowPerfProps : _kLowPerfRestore;
    for (final e in map.entries) {
      unawaited(_mpvSet(e.key, e.value));
    }
  }

  /// v1.0.1+62: live-stream friendliness — generous network timeout
  /// (iptv-org CDNs routinely take 10-20s to spin up) and cache so
  /// HLS segments pre-buffer. Phones + TV both.
  Future<void> _applyStreamTuning() async {
    if (!widget.isStream) return;
    unawaited(_mpvSet('network-timeout', '25'));
    unawaited(_mpvSet('stream-lavf-o', 'reconnect=1'));
    unawaited(_mpvSet('cache', 'yes'));
    unawaited(_mpvSet('demuxer-max-bytes', '96MiB'));
  }

  Future<void> _savePosition() async {
    if (widget.isStream ||
        !_settings.resume ||
        !_ready ||
        _failed ||
        _resumePromptOpen) {
      return;
    }
    try {
      final pos = _player.state.position;
      final dur = _player.state.duration;
      if (pos <= Duration.zero) return;
      if (isFinishedMs(pos.inMilliseconds, dur.inMilliseconds)) {
        await _resume.clear(_currentPath);
      } else {
        await _resume.writeMs(_currentPath, pos.inMilliseconds);
      }
    } catch (e) {
      CrashLog.error('resume.save_failed', e, {'path': _currentPath});
    }
  }

  Future<void> _offerResume() async {
    try {
      // A fresh open races the settings load — read the REAL resume
      // preference before deciding, never the in-memory default.
      await _settings.load();
      if (!_settings.resume || !mounted) return;
      final saved = await _resume.readMs(_currentPath);
      if (saved == null || !mounted) return;
      var duration = _player.state.duration;
      if (duration <= Duration.zero) {
        duration = await _player.stream.duration
            .firstWhere((d) => d > Duration.zero)
            .timeout(
              const Duration(seconds: 5),
              onTimeout: () => Duration.zero,
            );
      }
      final target = resumeTargetMs(saved, duration.inMilliseconds);
      if (target == null || !mounted) return;
      // While the prompt is up, the video is playing from 0 — pause the
      // periodic bookmark saver so it can't clobber the saved position
      // before the user decides.
      _resumePromptOpen = true;
      final resume = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          backgroundColor: AppColors.surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
            side: BorderSide(color: AppColors.border),
          ),
          title: LText(
            'Resume playback?',
            style: TextStyle(color: AppColors.textPrimary, fontSize: 17),
          ),
          content: Text(
            'Continue from ${formatDuration(Duration(milliseconds: target))}?',
            style: TextStyle(color: AppColors.textSecondary),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const LText('Start over'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const LText('Resume'),
            ),
          ],
        ),
      );
      _resumePromptOpen = false;
      if (!mounted) return;
      if (resume == true) {
        await _player.seek(Duration(milliseconds: target));
      } else if (resume == false) {
        await _resume.clear(_currentPath);
      }
    } catch (e) {
      _resumePromptOpen = false;
      CrashLog.error('resume.offer_failed', e, {'path': _currentPath});
    }
  }

  Future<void> _playPrevious() async {
    if (!mounted || widget.queueIds.isEmpty) return;
    final n = audioPrevIndex(
      current: _queueIndex,
      count: widget.queueIds.length,
      repeat: _queueRepeat,
    );
    if (n < 0 || n == _queueIndex) return; // at start, repeat off
    _queueIndex = n;
    await _openQueueIndex();
  }

  /// [fromCompletion] true = auto-advance when the video ENDS (repeat-one
  /// replays the same video then). The manual Next BUTTON always moves on.
  Future<void> _playNext({bool fromCompletion = false}) async {
    if (!mounted || widget.queueIds.isEmpty) return;
    if (fromCompletion && _queueRepeat == AudioRepeatMode.one) {
      await _player.seek(Duration.zero);
      await _player.play();
      return;
    }
    // Manual next treats repeat-one like repeat-all (standard players).
    final effectiveRepeat =
        (!fromCompletion && _queueRepeat == AudioRepeatMode.one)
        ? AudioRepeatMode.all
        : _queueRepeat;
    final n = audioNextIndex(
      current: _queueIndex,
      count: widget.queueIds.length,
      shuffle: _shuffleQueue,
      repeat: effectiveRepeat,
    );
    if (n < 0) {
      await _resume.clear(_currentPath);
      if (mounted) Navigator.of(context).maybePop();
      return;
    }
    _queueIndex = n;
    await _openQueueIndex();
  }

  Future<void> _openQueueIndex() async {
    final id = widget.queueIds[_queueIndex];
    try {
      final asset = await AssetEntity.fromId(id);
      final file = await asset?.file;
      if (file == null || !file.existsSync()) {
        throw StateError('queue item unavailable: $id');
      }
      await _resume.clear(_currentPath);
      _currentPath = file.path;
      _softwareDecodeRetried = false;
      _uaRetried = false;
      _trailerAudioUrl = null;
      _title = asset?.title ?? 'Video';
      if (mounted) setState(() {});
      // Route through _open (was a bare _player.open): queue-next now
      // gets the volume-max ceiling, gain re-apply, generation guard
      // and thumb-strip generation exactly like a normal open.
      await _open(file.path, offerResume: false);
    } catch (e) {
      CrashLog.error('queue.next_failed', e, {'id': id});
      _emitSnack('Could not play the selected video in queue');
    }
  }

  void _onError(Object e) {
    if (_failed) return;
    // v1.0.1+25: record every engine line for trailers (dialog report).
    if ((widget.trailerVariants != null || widget.trailerAudioUrl != null) &&
        _trailerEngineErrors.length < 6) {
      _trailerEngineErrors.add(e.toString());
    }
    // v1.0.1+18: media_kit forwards EVERY mpv error-level log line here,
    // including harmless command/property/filter noise (the v16 boost
    // bug). Only genuine open/decode failures earn the recovery ladder;
    // everything else is logged and ignored.
    if (!looksLikeFatalMpvError(e.toString())) {
      CrashLog.crumb('player.engine_error_ignored', {'msg': e.toString()});
      return;
    }
    unawaited(_recoverOrFail(e));
  }

  Future<void> _recoverOrFail(Object e) async {
    // v1.0.1+24: TRAILER SAFETY NET. When this playback is a trailer
    // whose 720p+ video-only stream (plus separate audio) was rejected
    // by googlevideo/mpv on this device+network, degrade ONCE straight to
    // the pre-resolved muxed <=360p URL before any retry ladder — lower
    // quality that ACTUALLY plays in-app beats an error dialog.
    final isTrailerPlayback =
        widget.trailerVariants != null || widget.trailerAudioUrl != null;
    final muxedFallback = _trailerFallbackUrl;
    if (isTrailerPlayback &&
        muxedFallback != null &&
        muxedFallback.isNotEmpty &&
        muxedFallback != _currentPath &&
        !_trailerMuxedFallbackTried) {
      _trailerMuxedFallbackTried = true;
      _trailerAudioUrl = null;
      _currentPath = muxedFallback;
      CrashLog.crumb('player.trailer_muxed_fallback', {'err': e.toString()});
      try {
        await _player.open(_mediaFor(muxedFallback), play: true);
        unawaited(_player.setRate(_settings.playbackRate));
        if (mounted) {
          setState(() => _ready = true);
          unawaited(_mpvSet('volume-max', '200').then((_) => _applyVolume()));
          _emitSnack('Trailer: switched to compatible quality');
        }
        return;
      } catch (e2) {
        CrashLog.error('player.trailer_muxed_fallback_failed', e2);
      }
    }
    if (!_softwareDecodeRetried) {
      _softwareDecodeRetried = true;
      try {
        await _mpvSet('hwdec', 'no');
        await _player.open(_mediaFor(_currentPath), play: true);
        unawaited(_player.setRate(_settings.playbackRate));
        if (mounted) setState(() => _ready = true);
        unawaited(_mpvSet('volume-max', '200').then((_) => _applyVolume()));
        return;
      } catch (e2) {
        CrashLog.error('player.sw_fallback_failed', e2);
      }
    }
    if (!_uaRetried) {
      // v1.0.1+14: some CDNs still 403 the branded UA — last resort is a
      // plain VLC agent, the most-whitelisted player agent on IPTV feeds.
      _uaRetried = true;
      try {
        await _player.open(
          _mediaFor(_currentPath, userAgent: kVlcFallbackUserAgent),
          play: true,
        );
        unawaited(_player.setRate(_settings.playbackRate));
        if (mounted) setState(() => _ready = true);
        unawaited(_mpvSet('volume-max', '200').then((_) => _applyVolume()));
        return;
      } catch (e3) {
        CrashLog.error('player.ua_fallback_failed', e3);
      }
    }
    _failed = true;
    CrashLog.error('player.open_failed', e, {'path': _currentPath});
    if (!mounted) return;
    // v1.0.1+25: trailers never end in a bare "can't be played" snack —
    // show the REAL engine errors with a COPY REPORT button so the exact
    // cause (HTTP 403, timeout, unsupported codec, ...) is visible and
    // shareable. Device videos keep the compact snack.
    // v1.0.1+62: EVERY failure (not just trailers) shows the real engine
    // errors with COPY REPORT — local files, IPTV streams, trailers alike.
    // A bare "can't be played" snack told us nothing actionable; the
    // dialog makes the actual cause (403, codec, timeout) copyable.
    unawaited(_showTrailerFailureDialog(e));
  }

  /// v1.0.1+25: trailer failure dialog — thumbnail, the real collected
  /// engine errors (selectable), and a COPY REPORT action.
  Future<void> _showTrailerFailureDialog(Object lastError) async {
    final errors = _trailerEngineErrors.toList();
    final le = lastError.toString();
    if (!errors.contains(le)) errors.add(le);
    // v1.0.1+63: count the failure anonymously (kind + HOST only).
    final kind = AppAnalytics.classifyError(errors.join(' '));
    AppAnalytics.instance.bumpDaily(playFailed: 1, failKind: kind);
    AppAnalytics.instance.log('playback_failed', {'kind': kind});
    final failHost = AppAnalytics.hostOf(_currentPath);
    if (failHost != null) AppAnalytics.instance.bumpFailHost(failHost, kind);
    final report = StringBuffer(
      'RunX Player v${AppAnalytics.kAppVersionTag} playback failure report\n',
    );
    final uri = Uri.tryParse(_currentPath);
    if (uri != null) report.writeln('host: ${uri.host}');
    for (final err in errors) {
      report.writeln('- ${err.length > 300 ? err.substring(0, 300) : err}');
    }
    final thumb = _trailerThumbUrl;
    await showDialog<void>(
      context: context,
      builder: (dlgCtx) => AlertDialog(
        backgroundColor: const Color(0xFF16161f),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
        title: const LText(
          'Video could not be played',
          style: TextStyle(color: Colors.white, fontWeight: FontWeight.w800),
        ),
        content: SizedBox(
          width: 360,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (thumb != null && thumb.isNotEmpty) ...[
                ClipRRect(
                  borderRadius: BorderRadius.circular(10),
                  child: AspectRatio(
                    aspectRatio: 16 / 9,
                    child: Image.network(
                      thumb,
                      fit: BoxFit.cover,
                      errorBuilder: (a, b, c) => const SizedBox.shrink(),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
              ],
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 160),
                child: SingleChildScrollView(
                  child: SelectableText(
                    report.toString(),
                    style: const TextStyle(
                      color: Colors.white70,
                      fontSize: 12,
                      fontFamily: 'monospace',
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton.icon(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: report.toString()));
              if (mounted) {
                _emitSnack('Report copied — paste it to me');
              }
            },
            icon: const Icon(Icons.copy, size: 16),
            label: const LText('COPY REPORT'),
          ),
          TextButton(
            onPressed: () => Navigator.of(dlgCtx).pop(),
            child: const LText('CLOSE'),
          ),
        ],
      ),
    );
    if (mounted) Navigator.of(context).maybePop();
  }

  void _toggleControls() {
    if (_locked) return;
    setState(() => _controlsVisible = !_controlsVisible);
    if (_controlsVisible && _settings.autoHide) _scheduleHide();
  }

  void _scheduleHide() {
    _hideTimer?.cancel();
    if (!_settings.autoHide) return;
    _hideTimer = Timer(Duration(seconds: _settings.autoHideDelay), () {
      final focusedContext = FocusManager.instance.primaryFocus?.context;
      final remoteControlFocused =
          focusedContext != null &&
          (focusedContext.findAncestorWidgetOfExactType<IconButton>() != null ||
              focusedContext.findAncestorWidgetOfExactType<Slider>() != null ||
              focusedContext.findAncestorWidgetOfExactType<InkWell>() != null);
      if (remoteControlFocused) {
        _scheduleHide();
        return;
      }
      if (mounted && _player.state.playing && !_boost && !_locked) {
        setState(() => _controlsVisible = false);
      }
    });
  }

  /// While the seek bar is dragged the auto-hide countdown pauses — the
  /// controls must never fade away mid-scrub (old-player behavior).
  void _onScrubChanged(bool scrubbing) {
    if (scrubbing) {
      _hideTimer?.cancel();
    } else if (_controlsVisible) {
      _scheduleHide();
    }
  }

  /// Whether the tracks (tune) button should show its "active" chip:
  /// subtitles on, more than one audio track, or an A-B loop in use.
  bool get _tracksActive =>
      _ab != AbState.off ||
      _player.state.track.subtitle.id != 'no' ||
      _player.state.tracks.audio.length > 1;

  void _onTap() {
    if (_locked) {
      _showLockHint();
      return;
    }
    _toggleControls();
  }

  void _lockScreen() {
    _hideTimer?.cancel();
    setState(() {
      _locked = true;
      _controlsVisible = false;
    });
    _showIndicator('Screen locked', Icons.lock);
  }

  void _unlockScreen() {
    setState(() {
      _locked = false;
      _controlsVisible = true;
    });
    _scheduleHide();
    _showIndicator('Unlocked', Icons.lock_open);
  }

  /// "Locked - double-tap the lock to unlock" (the old kids-mode hint).
  void _showLockHint() {
    _showIndicator('Locked - double-tap the lock to unlock', Icons.lock);
  }

  void _onDoubleTap() {
    final width = MediaQuery.of(context).size.width;
    final third = width / 3;
    final x = _lastDoubleTapDx;
    if (x < third) {
      if (!_settings.doubleTapSides) return;
      _seekRelative(-_settings.seekStep);
    } else if (x > width - third) {
      if (!_settings.doubleTapSides) return;
      _seekRelative(_settings.seekStep);
    } else {
      if (!_settings.doubleTapMiddle) return;
      final wasPlaying = _player.state.playing;
      unawaited(_player.playOrPause());
      _showIndicator(
        wasPlaying ? 'Paused' : 'Playing',
        wasPlaying ? Icons.pause_circle_outline : Icons.play_circle_outline,
      );
    }
  }

  void _seekRelative(int seconds) {
    var target = _player.state.position + Duration(seconds: seconds);
    final duration = _player.state.duration;
    if (target < Duration.zero) target = Duration.zero;
    if (duration > Duration.zero && target > duration) target = duration;
    unawaited(_player.seek(target));
    _flash(seconds);
  }

  void _flash(int seconds) {
    setState(() => _controlsVisible = true);
    if (_settings.autoHide) _scheduleHide();
    _showIndicator(
      '${seconds < 0 ? '' : '+'}${seconds}s',
      seconds < 0 ? Icons.replay_10 : Icons.forward_10,
    );
  }

  /// v1.0.10: apply the AppVolume store to the engine. Everything that
  /// moves the volume (swipe, hardware keys, settings slider, mute button)
  /// writes to the store; the listener registered in initState lands here.
  // ------------------------------------------------------ volume boost ---

  /// v1.0.1+18: the >100% boost went BACK to the plain mpv `volume`
  /// property (0..200 with `volume-max=200`). v16 tried boosting through
  /// the mpv audio FILTER chain — every tiny af-command hiccup surfaced
  /// as an mpv error-level log, which media_kit forwards as "player
  /// error" → bogus recovery ladder → "This video can't be played by MPV"
  /// the moment volume crossed 100%. Loudness stays absolute thanks to
  /// the system-stream raise at open; extreme boost can clip like VLC's
  /// own 200% (acceptable and error-free).
  void _applyVolume() {
    // v1.0.13: hard no-op until open() has completed.
    if (!_ready || _failed) return;
    try {
      unawaited(
        _mpvSet('volume', AppVolume.instance.mpvGain.round().toString()),
      );
      if (mounted) setState(() {});
    } catch (e) {
      CrashLog.error('player.volume_apply_failed', e);
    }
  }

  Future<void> _onVolumeKey(String dir) async {
    final av = AppVolume.instance;
    await av.step(dir == 'up' ? 1 : -1);
    final v = av.level.round();
    final icon = switch (appVolumeIconName(av.level, av.muted)) {
      'off' => Icons.volume_off,
      'down' => Icons.volume_down,
      _ => Icons.volume_up,
    };
    _showIndicatorThrottled(v <= 0 || av.muted ? 'Muted' : 'Volume $v%', icon);
  }

  /// Tap-to-mute: a store-level flag so unmuting restores the exact level.
  Future<void> _toggleMute() async {
    await AppVolume.instance.setMuted(!AppVolume.instance.muted);
    final v = AppVolume.instance.level.round();
    _showIndicator(
      AppVolume.instance.muted ? 'Muted' : 'Volume $v%',
      AppVolume.instance.muted ? Icons.volume_off : Icons.volume_up,
    );
  }

  bool get _muted => AppVolume.instance.muted;
  void _setBoost(bool on) {
    if (!_settings.longPressSpeed || _locked) return;
    // No boost (and no badge) while the video is paused - old-player rule.
    if (on && !_player.state.playing) return;
    _boost = on;
    unawaited(
      _player.setRate(on ? _settings.longPressRate : _settings.playbackRate),
    );
    if (mounted) setState(() {});
  }

  /// The old player's fit button: one tap steps to the NEXT fit in the
  /// six-mode loop (Fit -> Crop -> Stretch -> 16:9 -> 4:3 -> Original -> Fit).
  /// No sheet — cycling is the only selection UI, exactly like the old app.
  void _cycleFit() {
    setState(() {
      _fitMode = nextFitMode(_fitMode);
      _zoom = 1;
    });
    _emitGesture(_fitMode.icon, 'Fit: ${_fitMode.label}');
  }

  /// 16:9 / 4:3 force the FRAME inside the screen (Center + AspectRatio,
  /// engine-independent, identical in landscape and portrait — the old
  /// player's VLC-style resize). Other fit modes pass straight through.
  Widget _fitFrame({required Widget child}) {
    final asp = _fitMode.aspectRatio;
    if (asp == null) return child;
    return Center(
      child: AspectRatio(aspectRatio: asp, child: child),
    );
  }

  /// Asks the native side for a strip of small JPEG frames (idempotent;
  /// cached per file). Once ready, [_scrubThumbPath] serves the scrub
  /// preview bubble.
  Future<void> _ensureThumbStrip(String path) async {
    if (widget.isStream || path.startsWith('http')) return;
    if (_thumbStripFor == path) return;
    _thumbStripFor = path;
    _thumbStripDir = null;
    try {
      final dir = await _native.invokeMethod<String>('thumbStripEnsure', {
        'path': path,
      });
      if (dir != null && _thumbStripFor == path && mounted) {
        setState(() => _thumbStripDir = dir);
      }
    } catch (_) {
      // Best effort - the bubble just shows the timestamp without a frame.
    }
  }

  /// Maps a 0..1 scrub fraction to a strip frame path (old-player style),
  /// or null until the strip is ready.
  String? _scrubThumbPath(double fraction) {
    final dir = _thumbStripDir;
    if (dir == null) {
      // Strip not ready yet (still generating, or this file arrived
      // via queue-next): kick generation now so frames appear
      // mid-drag instead of the bubble staying blank all scrub.
      if (!widget.isStream) unawaited(_ensureThumbStrip(_currentPath));
      return null;
    }
    const count = 36;
    final i = (fraction.clamp(0.0, 1.0) * (count - 1)).round();
    return '$dir/f_${i.toString().padLeft(3, '0')}.jpg';
  }

  /// Two-finger tap: back to the user's default fit with any pinch
  /// zoom/pan undone.
  void _resetToFitScreen() {
    final fit = FitMode
        .values[_settings.defaultFit.clamp(0, FitMode.values.length - 1)];
    if (_zoom != 1.0 || _pan != Offset.zero || _fitMode != fit) {
      setState(() {
        _zoom = 1.0;
        _pan = Offset.zero;
        _fitMode = fit;
      });
    }
    _emitGesture(fit.icon, 'Fit: ${fit.label}');
  }

  /// Keep the scaled video covering the viewport (no drifting past edges).
  /// Math lives in video_zoom.dart as [clampPanFor] (unit-tested).
  Offset _clampPan(Offset pan, double z) =>
      clampPanFor(pan: pan, zoom: z, size: MediaQuery.of(context).size);

  void _onScaleStart(ScaleStartDetails d) {
    if (_locked) return;
    _drag = _DragMode.undecided;
    _dragStart = d.focalPoint;
    // Local space: every consumer in _onScaleUpdate uses localFocalPoint.
    _focalBase = d.localFocalPoint;
    _zoomBase = _zoom;
    _panBase = _pan;
    _brightnessStart = _levelValue;
    _lastBrightnessPct = -1;
    _lastVolumePct = -1;
    _scaleStartMs = DateTime.now().millisecondsSinceEpoch;
    _pinchTravelPx = 0;
    _pinchScaled = false;
    _ladderBaseIndex = _fitMode.index;
    _seekPreview = null;
  }

  Future<void> _onScaleUpdate(ScaleUpdateDetails d) async {
    if (_locked) return;
    final screenSize = MediaQuery.of(context).size;

    // Two+ fingers -> the two-finger gesture: EITHER the six-fit loop
    // (pinch-to-zoom OFF) OR focal pinch-zoom + pan (pinch-to-zoom ON).
    // Exactly the old app's split - never both at once.
    if (d.pointerCount >= 2) {
      _drag = _DragMode.zoom;
      _pinchTravelPx += d.focalPointDelta.distance;
      if ((d.scale - 1.0).abs() > 0.05) _pinchScaled = true;

      if (!_settings.pinchZoom) {
        final pos = fitLadderPosFor(
          basePos: _ladderBaseIndex.toDouble(),
          scale: d.scale,
        );
        final nextIndex = wrapFitLadderPos(pos, FitMode.values.length);
        if (nextIndex != _fitMode.index) {
          setState(() {
            _fitMode = FitMode.values[nextIndex];
            _zoom = kMinVideoZoom;
            _pan = Offset.zero;
          });
          _emitGesture(_fitMode.icon, 'Fit: ${_fitMode.label}');
        }
        return;
      }

      final z = freeZoomFor(baseZoom: _zoomBase, scale: d.scale);
      // v1.0.15: anchor the pinch exactly under the fingers — the scale
      // pivot is the child CENTER, not the origin (old formula drifted).
      final pan = _clampPan(
        pinchPanFor(
          startFocal: _focalBase,
          liveFocal: d.localFocalPoint,
          startPan: _panBase,
          startZoom: _zoomBase,
          zoom: z,
          size: screenSize,
        ),
        z,
      );
      if (z == _zoom && pan == _pan) return;
      setState(() {
        _zoom = z;
        _pan = pan;
      });
      if (d.scale != 1.0) {
        _emitGesture(Icons.pinch_outlined, 'Zoom ${z.toStringAsFixed(1)}x');
      }
      return;
    }

    // One finger drag.
    if (_drag == _DragMode.zoom || _drag == _DragMode.cant) return;

    if (_drag == _DragMode.pan) {
      if (_zoom <= 1.0) return;
      final pan = _clampPan(_panBase + (d.localFocalPoint - _focalBase), _zoom);
      if (pan != _pan) setState(() => _pan = pan);
      return;
    }

    final delta = d.focalPoint - _dragStart;
    if (_drag == _DragMode.undecided && delta.distance >= 14) {
      final width = screenSize.width;
      if (delta.dx.abs() > delta.dy.abs() * 1.3) {
        if (_zoom > 1.0) {
          _drag = _DragMode.pan;
          _panBase = _pan;
          _focalBase = d.focalPoint;
        } else if (_settings.horizontalSeek &&
            _player.state.duration > Duration.zero) {
          _drag = _DragMode.seek;
          _scrubStart = _player.state.position;
          _lastSeekSecond = -1;
          _seekPreview = null;
        } else {
          _drag = _DragMode.cant;
        }
      } else if (delta.dy.abs() >= delta.dx.abs()) {
        if (_dragStart.dx < width / 2 && _settings.swipeBrightness) {
          _drag = _DragMode.brightness;
          // Some devices throw/kill the app-brightness read — fall back to
          // the last known value so the gesture never dies silently.
          try {
            _brightnessStart = await ScreenBrightness.instance.application;
          } catch (e) {
            CrashLog.error('player.brightness_read_failed', e);
            _brightnessStart = _levelValue.clamp(0.0, 1.0);
          }
          _levelValue = _brightnessStart;
          _dragStart = d.focalPoint;
        } else if (_settings.swipeVolume) {
          // v1.0.10: right-half vertical drag = in-app volume (MX/VLC).
          _drag = _DragMode.volume;
          _volumeStart = AppVolume.instance.level;
          _dragStart = d.focalPoint;
        } else {
          _drag = _DragMode.cant;
        }
      }
      return;
    }

    final width = screenSize.width;
    if (_drag == _DragMode.brightness) {
      // Old player: a 300px sweep covers the full brightness range.
      final v = (_brightnessStart - (d.focalPoint.dy - _dragStart.dy) / 300.0)
          .clamp(0.0, 1.0)
          .toDouble();
      try {
        await ScreenBrightness.instance.setApplicationScreenBrightness(v);
      } catch (e) {
        CrashLog.error('player.brightness_write_failed', e);
      }
      _levelValue = v;
      // Tick at the brightness bounds (0 / 100) + soft tick per percent.
      final pct = (v * 100).round();
      if (pct != _lastBrightnessPct) {
        _gestureHaptic(
          gestureTickFor(
            _lastBrightnessPct < 0 ? null : _lastBrightnessPct,
            pct,
            0,
            100,
          ),
        );
        _lastBrightnessPct = pct;
      }
      _showIndicatorThrottled('Brightness $pct%', Icons.brightness_6_outlined);
    } else if (_drag == _DragMode.volume) {
      final v = swipeAppVolume(_volumeStart, d.focalPoint.dy - _dragStart.dy);
      unawaited(AppVolume.instance.setLevel(v));
      // Stored level is the truth (setLevel clamps at the boost ceiling);
      // the ceiling also changes where the edge tap lands.
      final pct = AppVolume.instance.level.round();
      final ceil =
          (AppVolume.instance.boostEnabled ? kAppVolumeMax : kBoostStart)
              .round();
      _gestureHaptic(
        gestureTickFor(
          _lastVolumePct < 0 ? null : _lastVolumePct,
          pct,
          0,
          ceil,
        ),
      );
      _lastVolumePct = pct;
      final icon = switch (appVolumeIconName(v, AppVolume.instance.muted)) {
        'off' => Icons.volume_off,
        'down' => Icons.volume_down,
        _ => Icons.volume_up,
      };
      _levelValue = v;
      _showIndicatorThrottled(pct <= 0 ? 'Muted' : 'Volume $pct%', icon);
    } else if (_drag == _DragMode.seek) {
      final duration = _player.state.duration;
      if (duration <= Duration.zero) return;
      // Seek relative to the exact point where the finger touched.
      // One screen width corresponds to +/-90 seconds.
      const secondsPerScreen = 90.0;
      final offsetSeconds =
          (d.focalPoint.dx - _dragStart.dx) / width * secondsPerScreen;
      var targetMs =
          _scrubStart.inMilliseconds + (offsetSeconds * 1000).round();
      targetMs = targetMs.clamp(0, duration.inMilliseconds);
      final target = Duration(milliseconds: targetMs);
      setState(() => _seekPreview = target);
      final diffMs = targetMs - _scrubStart.inMilliseconds;
      final sign = diffMs >= 0 ? '+' : '-';
      _showIndicatorThrottled(
        '$sign${(diffMs.abs() / 1000).round()}s · ${formatDuration(target)}',
        diffMs >= 0 ? Icons.fast_forward : Icons.fast_rewind,
      );
      // Live-seek in 1s steps while the finger moves (mpv is fine with it).
      final s = target.inSeconds;
      if ((s - _lastSeekSecond).abs() >= 1) {
        _lastSeekSecond = s;
        unawaited(_player.seek(Duration(seconds: s)));
      }
    }
  }

  void _emitGesture(IconData icon, String label) => _showIndicator(label, icon);

  /// Old-player transient indicator: shows the message for ~900ms with the
  /// pill's scale+fade entrance/exit animation.
  void _showIndicator(String text, [IconData? icon]) {
    if (!mounted) return;
    _indicatorTimer?.cancel();
    _indicatorKey = '$text|${icon?.codePoint ?? 0}';
    setState(() {
      _indicatorText = text;
      _indicatorIcon = icon;
    });
    _indicatorTimer = Timer(const Duration(milliseconds: 900), () {
      if (mounted) setState(() => _indicatorText = null);
    });
  }

  /// Same as [_showIndicator] but an unchanged message only refreshes the
  /// hide timer (no setState flood while a drag keeps reporting the same
  /// percentage).

  /// v1.0.17: soft haptics for the swipe gestures — one micro-tick per
  /// percent crossed, one edge tap at either bound. Uses Flutter's
  /// built-in HapticFeedback (view-level haptics => no VIBRATE permission
  /// needed, and Android drops NO calls at this rate).
  void _gestureHaptic(GestureTick t) {
    if (t == GestureTick.none) return;
    final f = t == GestureTick.tick
        ? HapticFeedback.selectionClick
        : HapticFeedback.lightImpact;
    unawaited(f());
  }

  void _showIndicatorThrottled(String text, [IconData? icon]) {
    if (!mounted) return;
    final key = '$text|${icon?.codePoint ?? 0}';
    if (key == _indicatorKey) {
      _indicatorTimer?.cancel();
      _indicatorTimer = Timer(const Duration(milliseconds: 900), () {
        if (mounted) setState(() => _indicatorText = null);
      });
      return;
    }
    _showIndicator(text, icon);
  }

  void _onScaleEnd(ScaleEndDetails _) {
    if (_locked) return;

    final drag = _drag;
    final preview = _seekPreview;

    if (drag == _DragMode.seek && preview != null) {
      unawaited(_player.seek(preview));
    }

    // A quick two-finger tap (no real pinch, no travel) snaps back to the
    // default fit screen - the old player's "double finger tap" reset.
    if (drag == _DragMode.zoom &&
        isTwoFingerTapReset(
          durationMs: DateTime.now().millisecondsSinceEpoch - _scaleStartMs,
          travelPx: _pinchTravelPx,
          scaled: _pinchScaled,
        )) {
      _resetToFitScreen();
    }

    if (mounted) {
      setState(() {
        _drag = _DragMode.undecided;
        _seekPreview = null;
      });
    }
  }

  /// Remaining time for the countdown chip (null when no minute-timer).
  Duration? get _sleepRemaining {
    final end = _sleepEndsAt;
    if (end == null) return null;
    final r = end.difference(DateTime.now());
    return r.isNegative ? Duration.zero : r;
  }

  String? get _sleepLabel {
    if (_sleepUntilEnd) return 'Sleep: Until end';
    final r = _sleepRemaining;
    if (_sleepTimer != null && r != null) {
      return 'Sleep ${formatCountdown(r)}';
    }
    return null;
  }

  /// Short label for the three-dots menu, old-player style
  /// ('Sleep timer (12 min)' / 'Sleep timer (end of video)').
  String? get _sleepMenuLabel {
    if (_sleepUntilEnd) return 'Sleep timer (end of video)';
    final r = _sleepRemaining;
    if (_sleepTimer != null && r != null) {
      return 'Sleep timer (${formatCountdown(r)})';
    }
    return null;
  }

  Future<void> _showPlayerSettings() async {
    await PlayerSettingsSheet.show(context);
  }

  void _showTrackSheet() => _showExtrasSheet();

  Future<void> _showExtrasSheet() async {
    final tracks = _player.state.tracks;
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: AppColors.surface,
      isScrollControlled: false,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (context) => StatefulBuilder(
        builder: (context, setSheet) => SafeArea(
          child: ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.symmetric(vertical: 10),
            children: [
              _SheetHandle(),
              _extraAction(
                icon: Icons.subtitles_rounded,
                title:
                    'Subtitles ${tracks.subtitle.isEmpty ? '(none)' : '(on)'}',
                onTap: () async {
                  Navigator.of(context).pop();
                  await _showTrackPicker(subtitle: true);
                  if (mounted) setState(() {});
                },
              ),
              _extraAction(
                icon: Icons.music_note_rounded,
                title: 'Audio track (${tracks.audio.length} available)',
                onTap: () async {
                  Navigator.of(context).pop();
                  await _showTrackPicker(subtitle: false);
                  if (mounted) setState(() {});
                },
              ),
              _extraAction(
                icon: Icons.repeat_one_rounded,
                title: 'A-B loop',
                subtitle: _ab.describe(),
                onTap: () {
                  Navigator.of(context).pop();
                  _cycleAbLoop();
                },
                onLongPress: _cancelAb,
              ),
              _extraToggle(
                icon: Icons.closed_caption_outlined,
                title: 'Karaoke subtitles',
                subtitle: 'Words light up - other subtitles hide while on',
                value: _karaoke,
                onChanged: (v) {
                  setSheet(() {});
                  unawaited(_toggleKaraoke(v));
                },
              ),
              _extraToggle(
                icon: Icons.auto_fix_high_rounded,
                title: 'Enhance video',
                subtitle: 'GPU sharpen + contrast + colour boost',
                value: _enhance,
                onChanged: (v) {
                  setSheet(() {});
                  unawaited(_toggleEnhance(v));
                },
              ),
              ListTile(
                leading: SizedBox(
                  width: 30,
                  child: Center(
                    child: LText(
                      'HDR',
                      style: TextStyle(
                        color: AppColors.accent,
                        fontSize: 10,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                ),
                title: LText(
                  'HDR tone-mapping',
                  style: TextStyle(color: AppColors.textPrimary),
                ),
                subtitle: LText(
                  'How HDR10/Dolby sources fit your screen',
                  style: TextStyle(color: AppColors.textSecondary),
                ),
                trailing: DropdownButton<String>(
                  value: _toneMapping,
                  dropdownColor: AppColors.surfaceAlt,
                  underline: const SizedBox.shrink(),
                  style: TextStyle(color: AppColors.textPrimary),
                  items: const [
                    DropdownMenuItem(value: 'auto', child: LText('Auto')),
                    DropdownMenuItem(value: 'mobius', child: LText('Mobius')),
                    DropdownMenuItem(value: 'hable', child: LText('Hable')),
                    DropdownMenuItem(value: 'bt.2390', child: LText('BT.2390')),
                  ],
                  onChanged: (v) {
                    if (v != null) {
                      setSheet(() => _toneMapping = v);
                      unawaited(_setToneMapping(v));
                    }
                  },
                ),
              ),
              _extraToggle(
                icon: Icons.record_voice_over_rounded,
                title: 'Dialogue boost',
                subtitle: 'Lifts quiet speech (1-4 kHz). Off by default.',
                value: _dialogueBoost,
                onChanged: (v) {
                  setSheet(() {});
                  _dialogueBoost = v;
                  unawaited(_applyAudioFilters());
                },
              ),
              const SizedBox(height: 12),
            ],
          ),
        ),
      ),
    );
  }

  ListTile _extraAction({
    required IconData icon,
    required String title,
    String? subtitle,
    required VoidCallback onTap,
    VoidCallback? onLongPress,
  }) {
    final tile = ListTile(
      leading: Icon(icon, color: AppColors.accent, size: 24),
      title: Text(
        title,
        style: TextStyle(color: AppColors.textPrimary, fontSize: 16),
      ),
      subtitle: subtitle == null
          ? null
          : Text(subtitle, style: TextStyle(color: AppColors.textSecondary)),
      onTap: onTap,
      onLongPress: onLongPress,
    );
    return tile;
  }

  ListTile _extraToggle({
    required IconData icon,
    required String title,
    required String subtitle,
    required bool value,
    required ValueChanged<bool> onChanged,
  }) {
    return ListTile(
      leading: Icon(icon, color: AppColors.accent, size: 24),
      title: Text(
        title,
        style: TextStyle(color: AppColors.textPrimary, fontSize: 16),
      ),
      subtitle: Text(
        subtitle,
        style: TextStyle(color: AppColors.textSecondary),
      ),
      trailing: Switch(value: value, onChanged: onChanged),
      onTap: () => onChanged(!value),
    );
  }

  Future<void> _showTrackPicker({required bool subtitle}) async {
    final tracks = subtitle
        ? _player.state.tracks.subtitle
        : _player.state.tracks.audio;
    final selected = subtitle
        ? _player.state.track.subtitle
        : _player.state.track.audio;
    // The AI runner needs a context that outlives this sheet (the player
    // screen's own), so capture it before the sheet builder shadows it.
    final rootContext = context;
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: AppColors.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (context) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.symmetric(vertical: 10),
          children: [
            _SheetHandle(),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
              child: Text(
                subtitle ? 'Subtitles' : 'Audio track',
                style: TextStyle(
                  color: AppColors.textPrimary,
                  fontSize: 18,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            if (subtitle)
              _trackRow(
                name: 'Off',
                selected: (selected as dynamic).id == 'no',
                onTap: () async {
                  await _player.setSubtitleTrack(SubtitleTrack.no());
                  if (context.mounted) Navigator.of(context).pop();
                },
              ),
            for (final track in tracks)
              _trackRow(
                name: _trackLabel(track),
                selected: (selected as dynamic).id == (track as dynamic).id,
                onTap: () async {
                  if (subtitle) {
                    await _player.setSubtitleTrack(track as SubtitleTrack);
                  } else {
                    await _player.setAudioTrack(track as AudioTrack);
                  }
                  if (context.mounted) Navigator.of(context).pop();
                },
              ),
            if (subtitle) ...[
              const Divider(height: 16, color: Colors.white12),
              ListTile(
                leading: Icon(
                  Icons.auto_awesome,
                  size: 20,
                  color: AppColors.accent,
                ),
                title: LText(
                  'Generate with AI ✨',
                  style: TextStyle(
                    color: AppColors.textPrimary,
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                subtitle: LText(
                  'On-device · free · works offline after a one-time setup',
                  style: TextStyle(
                    color: AppColors.textSecondary,
                    fontSize: 12,
                  ),
                ),
                onTap: () {
                  Navigator.of(context).pop();
                  AiSubtitleRunner.start(
                    context: rootContext,
                    path: _currentPath,
                    title: _title,
                    isStream: widget.isStream,
                    player: _player,
                  );
                },
              ),
            ],
          ],
        ),
      ),
    );
  }

  // ------------------------------------------------- trailer language ---

  String _trailerLangLabelFor(String lang) {
    final opt = audioLangOptionFor(lang);
    return opt.code == 'auto' ? lang.toUpperCase() : opt.label;
  }

  String? get _trailerLangLabel {
    final key = _trailerKey;
    if (key == null || widget.trailerVariants == null) return null;
    for (final v in widget.trailerVariants!) {
      if (v.key == key) return _trailerLangLabelFor(v.lang);
    }
    return null;
  }

  /// v1.0.1+19: TRAILERS ONLY — never shown for device videos. Resolves
  /// the selected dub's direct URL and restarts playback on it.
  Future<void> _switchTrailerLanguage(TrailerVariant v) async {
    final resolver = widget.trailerResolver;
    if (resolver == null || _trailerSwitching) return;
    if (v.key == _trailerKey) return;
    setState(() => _trailerSwitching = true);
    final streams = await resolver(v.key);
    if (!mounted) return;
    setState(() => _trailerSwitching = false);
    if (streams == null || streams.videoUrl.isEmpty) {
      _emitSnack('Trailer not available in ${_trailerLangLabelFor(v.lang)}');
      return;
    }
    _trailerAudioUrl = streams.audioUrl;
    _trailerFallbackUrl = streams.fallbackUrl;
    _trailerMuxedFallbackTried = false;
    _trailerKey = v.key;
    _trailerThumbUrl = 'https://i.ytimg.com/vi/${v.key}/maxresdefault.jpg';
    _currentPath = streams.videoUrl;
    CrashLog.crumb('player.trailer_lang_switch', {
      'key': v.key,
      'lang': v.lang,
      'title': _title,
      'separate_audio': streams.audioUrl != null,
    });
    await _open(_currentPath, offerResume: false);
    _emitSnack('Trailer: ${_trailerLangLabelFor(v.lang)}');
  }

  /// Bottom sheet listing ONLY the languages this trailer exists in on
  /// YouTube (list came from TMDB — Hindi default is first).
  Future<void> _showTrailerLanguagePicker() async {
    final variants = widget.trailerVariants;
    if (variants == null || variants.length < 2) return;
    _scheduleHide();
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: AppColors.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (context) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.symmetric(vertical: 10),
          children: [
            _SheetHandle(),
            Padding(
              padding: EdgeInsets.fromLTRB(20, 0, 20, 8),
              child: LText(
                'Trailer language',
                style: TextStyle(
                  color: AppColors.textPrimary,
                  fontSize: 18,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            for (final v in variants)
              _trackRow(
                name: '${_trailerLangLabelFor(v.lang)}  •  ${v.name}',
                selected: v.key == _trailerKey,
                onTap: () async {
                  Navigator.of(context).pop();
                  await _switchTrailerLanguage(v);
                },
              ),
          ],
        ),
      ),
    );
  }

  String _trackLabel(dynamic track) {
    final parts = <String>[];
    final title = '${track.title}';
    final language = '${track.language}';
    final codec = '${track.codec}';
    if (title != 'null' && title.isNotEmpty) parts.add(title);
    if (language != 'null' && language.isNotEmpty) {
      parts.add(language.toUpperCase());
    }
    if (codec != 'null' && codec.isNotEmpty) parts.add(codec);
    return parts.isEmpty ? 'Track ${track.id}' : parts.join(' • ');
  }

  ListTile _trackRow({
    required String name,
    required bool selected,
    required Future<void> Function() onTap,
  }) {
    return ListTile(
      title: Text(
        name,
        style: TextStyle(color: AppColors.textPrimary, fontSize: 16),
      ),
      trailing: selected
          ? Icon(Icons.check_circle_rounded, color: AppColors.accent)
          : Icon(
              Icons.radio_button_off_rounded,
              color: AppColors.textSecondary,
            ),
      onTap: () => unawaited(onTap()),
    );
  }

  void _cycleAbLoop() {
    _ab = _ab.advance(_player.state.position.inMilliseconds);
    switch (_ab.phase) {
      case AbPhase.off:
        unawaited(_mpvSet('ab-loop-a', 'no'));
        unawaited(_mpvSet('ab-loop-b', 'no'));
        break;
      case AbPhase.aSet:
        unawaited(_mpvSet('ab-loop-a', '${_ab.aMs! / 1000}'));
        unawaited(_mpvSet('ab-loop-b', 'no'));
        break;
      case AbPhase.abSet:
        unawaited(_mpvSet('ab-loop-a', '${_ab.aMs! / 1000}'));
        unawaited(_mpvSet('ab-loop-b', '${_ab.bMs! / 1000}'));
        break;
    }
    setState(() {});
    _emitSnack(_ab.describe());
  }

  void _cancelAb() {
    _ab = AbState.off;
    unawaited(_mpvSet('ab-loop-a', 'no'));
    unawaited(_mpvSet('ab-loop-b', 'no'));
    setState(() {});
  }

  Future<void> _toggleKaraoke(bool value) async {
    setState(() => _karaoke = value);
    if (value) {
      _startKaraokeSubObserver();
      // A subtitle source must be active for mpv's sub-text to have content.
      // Prefer an already-selected track; otherwise enable the first
      // embedded track; otherwise fall back to a same-name sidecar .srt.
      final st = _player.state.track.subtitle;
      final hasTrack = st.id.isNotEmpty && st.id != 'no';
      if (!hasTrack) {
        final tracks = _player.state.tracks.subtitle;
        if (tracks.isNotEmpty) {
          await _player.setSubtitleTrack(tracks.first);
        } else {
          await _loadKaraokeSidecar();
        }
      }
      _emitSnack(
        _karaokeHasSource
            ? 'Karaoke subtitles on'
            : 'Karaoke on — no subtitles found in this video',
      );
    } else {
      _emitSnack('Karaoke subtitles off');
    }
  }

  bool get _karaokeHasSource {
    if (_karaokeLiveCue != null) return true;
    if (_karaokeSidecar.isNotEmpty) return true;
    final st = _player.state.track.subtitle;
    return st.id.isNotEmpty && st.id != 'no';
  }

  /// Live subtitle observer: media_kit already observes mpv's `sub-text` and
  /// publishes it on `stream.subtitle` ([primary, secondary]) — re-observing
  /// would throw — so we listen there and read `sub-start` / `sub-end` on
  /// demand to rebuild a real SrtCue (the old app's exact approach).
  void _startKaraokeSubObserver() {
    if (_karaokeObserverStarted) return;
    _karaokeObserverStarted = true;
    _karaokeSubTextSub = _player.stream.subtitle.listen((parts) async {
      final text = parts.isNotEmpty ? parts[0].trim() : '';
      if (text.isEmpty || isMusicOnlyText(text)) {
        if (_karaokeLiveCue != null && mounted) {
          setState(() => _karaokeLiveCue = null);
        }
        return;
      }
      final clean = text.replaceAll(RegExp(r'\s+'), ' ').trim();
      var startMs = 0;
      var endMs = 0;
      try {
        startMs =
            ((double.tryParse(await _mpvGet('sub-start') ?? '') ?? 0) * 1000)
                .round();
        endMs = ((double.tryParse(await _mpvGet('sub-end') ?? '') ?? 0) * 1000)
            .round();
      } catch (_) {}
      if (endMs <= startMs) endMs = startMs + 2000; // sane fallback
      if (mounted) {
        setState(() => _karaokeLiveCue = SrtCue(startMs, endMs, clean));
      }
    });
  }

  /// Parses a same-name `.srt` / `.maxai.srt` sitting next to the video so
  /// karaoke still has cues when there is no embedded track (old app's
  /// sidecar fallback).
  Future<void> _loadKaraokeSidecar() async {
    if (widget.isStream) return;
    try {
      final base = widget.path.replaceAll(RegExp(r'\.[^.]+$'), '');
      for (final suffix in ['.srt', '.maxai.srt']) {
        final f = File('$base$suffix');
        if (await f.exists()) {
          final cues = parseSrt(await f.readAsString());
          if (cues.isNotEmpty) {
            if (mounted) setState(() => _karaokeSidecar = cues);
            return;
          }
        }
      }
    } catch (_) {}
  }

  /// Subtitle rendering in this app is media_kit's own overlay (mpv libass is
  /// off — `sub-visibility` stays `no`), so "hiding mpv's subtitles" during
  /// karaoke is done by flipping the Video widget's
  /// `SubtitleViewConfiguration(visible: !_karaoke)` — no mpv property needs
  /// to change here (the old app's `sub-visibility=no` dance was for its
  /// libass pipeline, and would cause DOUBLE subtitles here).

  Future<void> _toggleEnhance(bool value) async {
    _enhance = value;
    setState(() {});
    if (value) {
      await _setVideoFilters(true);
      _emitSnack('Enhance on — GPU sharpen + contrast boost');
    } else {
      await _setVideoFilters(false);
    }
  }

  Future<void> _setVideoFilters(bool enabled) async {
    if (enabled) {
      await _mpvSet('contrast', '14');
      await _mpvSet('saturation', '12');
      await _mpvSet('gamma', '2');
      await _mpvSet('vf', buildEnhanceFilter());
    } else {
      await _mpvSet('contrast', '0');
      await _mpvSet('saturation', '0');
      await _mpvSet('gamma', '0');
      await _mpvSet('vf', '');
    }
  }

  Future<void> _setToneMapping(String value) async {
    _toneMapping = value;
    setState(() {});
    await _mpvSet('tone-mapping', value);
  }

  Future<void> _applyAudioFilters() async {
    final base = combineAudioFilters(_bands, dialogueBoost: _dialogueBoost);
    await _mpvSet('af', base);
    if (mounted) setState(() {});
  }

  void _showEqualizerSheet() {
    const labels = ['60 Hz', '230 Hz', '910 Hz', '3.6 kHz', '14 kHz'];
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: AppColors.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      isScrollControlled: true,
      builder: (context) => StatefulBuilder(
        builder: (context, setSheet) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(18, 10, 18, 18),
            child: ListView(
              shrinkWrap: true,
              children: [
                _SheetHandle(),
                LText(
                  'Equalizer & Audio FX',
                  style: TextStyle(
                    color: AppColors.textPrimary,
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final name in equalizerPresets.keys)
                      ChoiceChip(
                        label: Text(name),
                        selected: listEquals(_bands, equalizerPresets[name]!),
                        onSelected: (_) {
                          for (var i = 0; i < _bands.length; i++) {
                            _bands[i] = equalizerPresets[name]![i];
                          }
                          unawaited(_applyAudioFilters());
                          setSheet(() {});
                        },
                      ),
                  ],
                ),
                const SizedBox(height: 10),
                for (var i = 0; i < labels.length; i++)
                  Row(
                    children: [
                      SizedBox(
                        width: 56,
                        child: Text(
                          labels[i],
                          style: TextStyle(
                            color: AppColors.textSecondary,
                            fontSize: 12,
                          ),
                        ),
                      ),
                      Expanded(
                        child: Slider(
                          value: _bands[i],
                          min: -12,
                          max: 12,
                          divisions: 24,
                          onChanged: (value) {
                            _bands[i] = value;
                            unawaited(_applyAudioFilters());
                            setSheet(() {});
                          },
                        ),
                      ),
                      SizedBox(
                        width: 44,
                        child: Text(
                          '${_bands[i] >= 0 ? '+' : ''}${_bands[i].toStringAsFixed(0)} dB',
                          textAlign: TextAlign.right,
                          style: TextStyle(
                            color: AppColors.textSecondary,
                            fontSize: 12,
                          ),
                        ),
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

  void _showVideoInfo() {
    final state = _player.state;
    final rows = <MapEntry<String, String>>[
      ...widget.meta.entries,
      MapEntry('Source', widget.isStream ? 'Network stream' : _currentPath),
      MapEntry(
        'Position',
        '${formatDuration(state.position)} / ${formatDuration(state.duration)}',
      ),
      MapEntry('Remaining', formatDuration(state.duration - state.position)),
      MapEntry('Playback speed', '${state.rate}x'),
      if (state.videoParams.w != null && state.videoParams.h != null)
        MapEntry(
          'Resolution',
          '${state.videoParams.w} × ${state.videoParams.h}',
        ),
      if (state.audioBitrate != null)
        MapEntry('Audio bitrate', '${state.audioBitrate} bit/s'),
    ];

    showModalBottomSheet<void>(
      context: context,
      backgroundColor: AppColors.surface,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (context) => SafeArea(
        child: DraggableScrollableSheet(
          expand: false,
          initialChildSize: .62,
          minChildSize: .35,
          maxChildSize: .92,
          builder: (context, controller) => Column(
            children: [
              _SheetHandle(),
              Padding(
                padding: EdgeInsets.fromLTRB(20, 4, 20, 10),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: LText(
                    'Video info',
                    style: TextStyle(
                      color: AppColors.textPrimary,
                      fontSize: 18,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ),
              Expanded(
                child: ListView(
                  controller: controller,
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
                  children: [
                    Text(
                      _title,
                      style: TextStyle(
                        color: AppColors.textPrimary,
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 12),
                    for (final row in rows)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 10),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              row.key,
                              style: TextStyle(
                                color: AppColors.textSecondary,
                                fontSize: 11.5,
                              ),
                            ),
                            const SizedBox(height: 2),
                            SelectableText(
                              row.value,
                              style: TextStyle(
                                color: AppColors.textPrimary,
                                fontSize: 12.5,
                              ),
                            ),
                          ],
                        ),
                      ),
                    Divider(color: AppColors.border),
                    if (state.tracks.video.isNotEmpty)
                      LText(
                        'Video tracks',
                        style: TextStyle(
                          color: AppColors.textPrimary,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    for (final track in state.tracks.video)
                      Padding(
                        padding: const EdgeInsets.only(top: 5),
                        child: Text(
                          _trackLabel(track),
                          style: TextStyle(
                            color: AppColors.textSecondary,
                            fontSize: 12,
                          ),
                        ),
                      ),
                    if (state.tracks.audio.isNotEmpty) ...[
                      const SizedBox(height: 12),
                      LText(
                        'Audio tracks',
                        style: TextStyle(
                          color: AppColors.textPrimary,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ],
                    for (final track in state.tracks.audio)
                      Padding(
                        padding: const EdgeInsets.only(top: 5),
                        child: Text(
                          _trackLabel(track),
                          style: TextStyle(
                            color: AppColors.textSecondary,
                            fontSize: 12,
                          ),
                        ),
                      ),
                    if (state.tracks.subtitle.isNotEmpty) ...[
                      const SizedBox(height: 12),
                      LText(
                        'Subtitle tracks',
                        style: TextStyle(
                          color: AppColors.textPrimary,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ],
                    for (final track in state.tracks.subtitle)
                      Padding(
                        padding: const EdgeInsets.only(top: 5),
                        child: Text(
                          _trackLabel(track),
                          style: TextStyle(
                            color: AppColors.textSecondary,
                            fontSize: 12,
                          ),
                        ),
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

  Future<void> _captureScreenshot() async {
    try {
      final bytes = await _player.screenshot();
      if (bytes == null || bytes.isEmpty) {
        _emitSnack('Screenshot failed — video not ready yet');
        return;
      }
      await PhotoManager.editor.saveImage(
        bytes,
        filename: 'runx_${DateTime.now().millisecondsSinceEpoch}.jpg',
        relativePath: 'Pictures/RunX',
        title: 'RunX Player',
      );
      _emitSnack('Saved to Gallery (Pictures/RunX album)');
    } catch (e) {
      CrashLog.error('screenshot.failed', e);
      _emitSnack('Screenshot failed');
    }
  }

  Future<void> _enterPip() async {
    if (!_ready || _failed) {
      _emitSnack('Start the video before using Picture-in-Picture');
      return;
    }
    try {
      final video = _player.state.videoParams;
      setState(() => _controlsVisible = false);
      final ok = await _native.invokeMethod<bool>('enterPip', {
        'w': video.dw ?? 16,
        'h': video.dh ?? 9,
      });
      if (ok != true && mounted) {
        setState(() => _controlsVisible = true);
        _emitSnack('Picture-in-Picture is not available on this device');
      }
    } catch (e) {
      CrashLog.error('pip.failed', e);
      if (mounted) setState(() => _controlsVisible = true);
      _emitSnack('Picture-in-Picture could not be started');
    }
  }

  Future<void> _openCastSettings() async {
    try {
      await _native.invokeMethod<bool>('openCastSettings');
      _emitSnack('Pick your TV on the system screen-mirroring page');
    } catch (_) {
      _emitSnack('Open Android Settings → Connected devices → Cast');
    }
  }

  Future<void> _showSleepTimerSheet() async {
    const mins = [10, 15, 30, 45, 60];
    // v1.0.21 landscape fix: Material 3's default modal sheet is capped
    // (max width 640, half-height) which looks like a cramped floating
    // column in landscape. Expand it fully there + scroll for safety.
    final landscape =
        MediaQuery.of(context).orientation == Orientation.landscape;
    final picked = await showModalBottomSheet<_SleepChoice>(
      context: context,
      isScrollControlled: true,
      backgroundColor: AppColors.surface,
      constraints: landscape
          ? const BoxConstraints.expand()
          : const BoxConstraints(maxWidth: double.infinity),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (context) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              _SheetHandle(),
              Padding(
                padding: EdgeInsets.fromLTRB(20, 6, 20, 8),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: LText(
                    'Sleep timer',
                    style: TextStyle(
                      color: AppColors.textPrimary,
                      fontSize: 18,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ),
              if (_sleepTimer != null || _sleepUntilEnd)
                ListTile(
                  title: LText(
                    'Turn off timer',
                    style: TextStyle(color: AppColors.textPrimary),
                  ),
                  onTap: () => Navigator.of(context).pop(_SleepChoice.off()),
                ),
              for (final min in mins)
                ListTile(
                  title: Text(
                    '$min minutes',
                    style: TextStyle(color: AppColors.textPrimary),
                  ),
                  onTap: () =>
                      Navigator.of(context).pop(_SleepChoice.minutes(min)),
                ),
              ListTile(
                title: LText(
                  'Until end',
                  style: TextStyle(color: AppColors.textPrimary),
                ),
                subtitle: LText(
                  'Pause when this video reaches the end',
                  style: TextStyle(color: AppColors.textSecondary),
                ),
                onTap: () => Navigator.of(context).pop(_SleepChoice.untilEnd()),
              ),
            ],
          ),
        ),
      ),
    );
    if (picked == null) return;

    _sleepTimer?.cancel();
    _sleepTimer = null;
    _sleepTick?.cancel();
    _sleepTick = null;
    _sleepEndsAt = null;
    _sleepUntilEnd = false;

    switch (picked.kind) {
      case _SleepChoiceKind.off:
        _emitSnack('Sleep timer off');
        break;
      case _SleepChoiceKind.minutes:
        final minutes = picked.minutes!;
        // v1.0.21: live countdown — the chip next to the title now ticks
        // every second (Sleep 29:59) instead of a static minute number.
        _sleepEndsAt = DateTime.now().add(Duration(minutes: minutes));
        _sleepTick = Timer.periodic(const Duration(seconds: 1), (_) {
          if (!mounted || _sleepEndsAt == null) return;
          setState(() {});
        });
        _sleepTimer = Timer(Duration(minutes: minutes), () {
          _player.pause();
          _sleepTick?.cancel();
          _sleepTick = null;
          _sleepEndsAt = null;
          if (mounted) {
            setState(() {
              _sleepTimer = null;
            });
          }
          _emitSnack('Sleep timer — playback paused');
        });
        _emitSnack('Sleeping in $minutes minutes');
        break;
      case _SleepChoiceKind.untilEnd:
        _sleepUntilEnd = true;
        _emitSnack('Sleep timer set until end');
        break;
    }
    if (mounted) setState(() {});
  }

  Future<void> _onMenuAction(_PlayerMenuAction action) async {
    switch (action) {
      case _PlayerMenuAction.info:
        _showVideoInfo();
        break;
      case _PlayerMenuAction.eq:
        _showEqualizerSheet();
        break;
      case _PlayerMenuAction.screenshot:
        await _captureScreenshot();
        break;
      case _PlayerMenuAction.cast:
        await _openCastSettings();
        break;
      case _PlayerMenuAction.pip:
        await _enterPip();
        break;
      case _PlayerMenuAction.sleep:
        await _showSleepTimerSheet();
        break;
    }
  }

  Future<void> _showPlaylistSheet() async {
    final store = LocalStore();
    final playlists = await store.playlists();
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: AppColors.surface,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => _PlaylistsSheetView(
        store: store,
        playlists: playlists,
        onPlay: _playPlaylistVideo,
      ),
    );
  }

  /// Plays [asset] (from a playlist) with that playlist as the new queue.
  Future<void> _playPlaylistVideo(
    AssetEntity asset,
    List<AssetEntity> queue,
  ) async {
    final file = await asset.file;
    if (!mounted) return;
    if (file == null || !file.existsSync()) {
      _emitSnack('Could not open this video');
      return;
    }
    unawaited(
      LocalStore().addRecent(
        RecentItem(
          id: asset.id,
          title: asset.title ?? 'Video',
          path: file.path,
          ts: DateTime.now().millisecondsSinceEpoch,
        ),
      ),
    );
    final ids = queue.map((e) => e.id).toList();
    var start = ids.indexOf(asset.id);
    if (start < 0) start = 0;
    if (!mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => PlayerScreen(
          path: file.path,
          title: asset.title ?? 'Video',
          queueIds: ids,
          queueStart: start,
          meta: {'File': file.path, 'Size': formatBytes(file.lengthSync())},
        ),
      ),
    );
  }

  /// Old-player rotation button: LOCK pins the current landscape/portrait;
  /// UNLOCK hands back the accelerometer sensor rotation. Sensor rotation
  /// is already enabled while the player is open (see initState), exactly
  /// like the old app - the system auto-rotate switch is ignored.
  Future<void> _toggleRotationLock() async {
    try {
      if (_rotationLocked) {
        await _native.invokeMethod<bool>('enableSensorRotate');
        if (!mounted) return;
        setState(() => _rotationLocked = false);
        _showIndicator('Auto-rotate on', Icons.screen_rotation);
      } else {
        final landscape =
            MediaQuery.of(context).orientation == Orientation.landscape;
        await _native.invokeMethod<bool>('lockRotation', {
          'landscape': landscape,
        });
        if (!mounted) return;
        setState(() => _rotationLocked = true);
        _showIndicator('Rotation locked', Icons.screen_lock_rotation);
      }
    } catch (e) {
      CrashLog.error('rotation.lock_failed', e);
      _emitSnack('Rotation lock is not available');
    }
  }

  void _emitSnack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  void dispose() {
    PlayerScreen.isOpen = false;
    unawaited(
      ReviewPrompt.instance.afterPlayback(
        _reviewPlaybackSeconds,
        canPresent: () => !PlayerScreen.isOpen,
      ),
    );
    _sleepTimer?.cancel();
    _sleepTick?.cancel();
    _hideTimer?.cancel();
    _indicatorTimer?.cancel();
    _saveTimer?.cancel();
    _playingSub?.cancel();
    _bufferingSub?.cancel();
    _bufferPctSub?.cancel();
    _completedSub?.cancel();
    _errorSub?.cancel();
    _tracksSub?.cancel();
    _karaokeSubTextSub?.cancel();
    if (NativeBridge.pipToggleListener != null) {
      NativeBridge.pipToggleListener = null;
    }
    AppVolume.instance.removeListener(_applyVolume);
    NativeBridge.volumeKeyListener = null;
    unawaited(NativeBridge.setVolumeKeyIntercept(false));
    if (_settingsListener != null) _settings.removeListener(_settingsListener!);
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_native.invokeMethod('disableSensorRotate'));
    WakelockPlus.disable();
    ScreenBrightness.instance.resetApplicationScreenBrightness();
    unawaited(_savePosition());
    unawaited(_player.dispose());
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive) {
      unawaited(_savePosition());
      // No background audio: app going away ends playback loudly (mpv
      // keeps decoding the last frame; pause so nothing blares).
      if (_player.state.playing) unawaited(_player.pause());
    }
    if (state == AppLifecycleState.resumed && _player.state.playing) {
      unawaited(WakelockPlus.enable());
    }
  }

  /// v1.0.1+12 — Android TV / remote & external keyboard support.
  /// DPAD CENTER / space = play-pause, DPAD LEFT/RIGHT = seek ±step,
  /// DPAD UP/DOWN or OK toggles the control bar, MEDIA buttons honored.
  /// Back button is retained by the framework (pops the player).
  KeyEventResult _handleRemoteKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final k = event.logicalKey;
    final navigatingControl = FocusManager.instance.primaryFocus != node;
    final directional =
        k == LogicalKeyboardKey.arrowLeft ||
        k == LogicalKeyboardKey.arrowRight ||
        k == LogicalKeyboardKey.arrowUp ||
        k == LogicalKeyboardKey.arrowDown;
    final activate =
        k == LogicalKeyboardKey.select ||
        k == LogicalKeyboardKey.enter ||
        k == LogicalKeyboardKey.numpadEnter ||
        k == LogicalKeyboardKey.space;
    if (navigatingControl && (directional || activate)) {
      return KeyEventResult.ignored;
    }
    if (directional && _controlsVisible) {
      if (FocusScope.of(context).focusInDirection(
        k == LogicalKeyboardKey.arrowLeft
            ? TraversalDirection.left
            : k == LogicalKeyboardKey.arrowRight
            ? TraversalDirection.right
            : k == LogicalKeyboardKey.arrowUp
            ? TraversalDirection.up
            : TraversalDirection.down,
      )) {
        return KeyEventResult.handled;
      }
    }
    if (k == LogicalKeyboardKey.select ||
        k == LogicalKeyboardKey.enter ||
        k == LogicalKeyboardKey.numpadEnter ||
        k == LogicalKeyboardKey.space ||
        k == LogicalKeyboardKey.mediaPlayPause) {
      final wasPlaying = _player.state.playing;
      unawaited(_player.playOrPause());
      _showIndicator(
        wasPlaying ? 'Paused' : 'Playing',
        wasPlaying ? Icons.pause_circle_outline : Icons.play_circle_outline,
      );
      setState(() => _controlsVisible = true);
      if (_settings.autoHide) _scheduleHide();
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.arrowLeft ||
        k == LogicalKeyboardKey.mediaRewind) {
      _seekRelative(-_settings.seekStep);
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.arrowRight ||
        k == LogicalKeyboardKey.mediaFastForward) {
      _seekRelative(_settings.seekStep);
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.arrowUp || k == LogicalKeyboardKey.arrowDown) {
      setState(() => _controlsVisible = true);
      if (_settings.autoHide) _scheduleHide();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    Theme.of(context);
    return Focus(
      autofocus: true,
      onKeyEvent: _locked ? null : _handleRemoteKey,
      child: Scaffold(
        backgroundColor: Colors.black,
        body: GestureDetector(
          behavior: HitTestBehavior.opaque,
          // While locked every gesture collapses to a lock hint (old player).
          onTap: _onTap,
          onDoubleTapDown: _locked
              ? null
              : (d) => _lastDoubleTapDx = d.localPosition.dx,
          onDoubleTap: _locked ? null : _onDoubleTap,
          onLongPressStart: _locked ? null : (_) => _setBoost(true),
          onLongPressEnd: _locked ? null : (_) => _setBoost(false),
          onLongPressCancel: _locked ? null : () => _setBoost(false),
          onScaleStart: _locked ? (_) => _showLockHint() : _onScaleStart,
          onScaleUpdate: _locked
              ? null
              : (details) => unawaited(_onScaleUpdate(details)),
          onScaleEnd: _locked ? null : _onScaleEnd,
          child: Stack(
            fit: StackFit.expand,
            children: [
              if (_ready && !_failed)
                ClipRect(
                  child: Transform.translate(
                    offset: _pan,
                    child: Transform.scale(
                      scale: _zoom,
                      child: _fitFrame(
                        child: Video(
                          controller: _controller,
                          fit: _fitMode.boxFit,
                          aspectRatio: null,
                          controls: NoVideoControls,
                          // Karaoke hides media_kit's own subtitle overlay (the
                          // word-level overlay below takes over) — same idea as
                          // the old app's sub-visibility=no.
                          subtitleViewConfiguration: SubtitleViewConfiguration(
                            visible: !_karaoke,
                          ),
                        ),
                      ),
                    ),
                  ),
                )
              else if (widget.isLiveTv)
                // v1.0.1+63: live TV shows the buffer PERCENTAGE while
                // the stream opens instead of a bare circle.
                Center(child: _LiveTvBufferBadge(pct: _bufferPct))
              else
                const Center(
                  child: CircularProgressIndicator(color: Colors.white),
                ),
              // v1.0.1+23: trailer thumbnail poster while the YouTube
              // stream loads / buffers (TRAILER-ONLY).
              if (_trailerThumbUrl != null && (!_ready || _buffering))
                Positioned.fill(
                  child: Container(
                    color: Colors.black,
                    child: Image.network(
                      _trailerThumbUrl!,
                      fit: BoxFit.contain,
                      errorBuilder: (_, _, _) => Image.network(
                        _trailerThumbUrl!.replaceAll(
                          'maxresdefault',
                          'hqdefault',
                        ),
                        fit: BoxFit.contain,
                        errorBuilder: (_, _, _) => const SizedBox.shrink(),
                      ),
                    ),
                  ),
                ),
              if (_buffering && _ready)
                widget.isLiveTv
                    ? Center(child: _LiveTvBufferBadge(pct: _bufferPct))
                    : const Center(
                        child: SizedBox(
                          width: 44,
                          height: 44,
                          child: CircularProgressIndicator(color: Colors.white),
                        ),
                      ),
              // Transient indicator (seek / brightness / zoom /
              // resume / fit / play-pause / lock) - the old player's
              // full-width centred pill at top: 64, popping in with
              // scale+fade.
              Positioned(
                top: 64,
                left: 0,
                right: 0,
                child: IgnorePointer(
                  child: Center(
                    child: AnimatedScale(
                      scale: _indicatorText != null ? 1.0 : 0.85,
                      duration: const Duration(milliseconds: 200),
                      curve: Curves.easeOutBack,
                      child: AnimatedOpacity(
                        duration: const Duration(milliseconds: 200),
                        curve: Curves.easeOutCubic,
                        opacity: _indicatorText != null ? 1.0 : 0.0,
                        child: _IndicatorPill(
                          icon: _indicatorIcon,
                          label: _indicatorText ?? '',
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              // v20: BIG centred speed sign for the WHOLE long-press boost
              // (old look: accent pill + fast-forward icon, scale+fade in/out).
              Positioned.fill(
                child: IgnorePointer(
                  child: Center(
                    child: AnimatedSwitcher(
                      duration: const Duration(milliseconds: 160),
                      transitionBuilder: (child, anim) => FadeTransition(
                        opacity: anim,
                        child: ScaleTransition(scale: anim, child: child),
                      ),
                      child: _boost
                          ? _BoostBadge(
                              key: const ValueKey('speedBadge'),
                              label: '${_settings.longPressRate}x',
                            )
                          : const SizedBox.shrink(
                              key: ValueKey('noSpeedBadge'),
                            ),
                    ),
                  ),
                ),
              ),
              // Screen-lock ENTER chip (left edge, shown with the controls,
              // MX-Player style).
              Positioned(
                left: 4,
                top: 0,
                bottom: 0,
                child: IgnorePointer(
                  ignoring:
                      !(_controlsVisible && !_locked && _settings.screenLock),
                  child: AnimatedOpacity(
                    opacity:
                        (_controlsVisible && !_locked && _settings.screenLock)
                        ? 1.0
                        : 0.0,
                    duration: const Duration(milliseconds: 180),
                    child: Center(
                      child: _LockChip(
                        icon: Icons.lock_open_outlined,
                        onTap: _lockScreen,
                      ),
                    ),
                  ),
                ),
              ),
              // Screen-lock EXIT chip (right edge, always visible while locked).
              if (_locked)
                Positioned(
                  right: 4,
                  top: 0,
                  bottom: 0,
                  child: Center(
                    child: _LockChip(
                      icon: Icons.lock,
                      onTap: _showLockHint,
                      onDoubleTap: _unlockScreen,
                      onLongPress: _unlockScreen,
                    ),
                  ),
                ),
              // Top bar: slides down + fades in/out with the controls.
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: IgnorePointer(
                  ignoring: !_controlsVisible,
                  child: AnimatedSlide(
                    offset: (_controlsVisible && !_locked)
                        ? Offset.zero
                        : const Offset(0, -0.5),
                    duration: const Duration(milliseconds: 220),
                    curve: Curves.easeOutCubic,
                    child: AnimatedOpacity(
                      opacity: (_controlsVisible && !_locked) ? 1.0 : 0.0,
                      duration: const Duration(milliseconds: 180),
                      child: _TopBar(
                        title: _title,
                        sleepLabel: _sleepLabel,
                        sleepMenuLabel: _sleepMenuLabel,
                        onSettings: _showPlayerSettings,
                        onMenu: (action) => unawaited(_onMenuAction(action)),
                        // v1.0.1+19: trailer-only language button.
                        trailerLangLabel: _trailerLangLabel,
                        trailerSwitching: _trailerSwitching,
                        onTrailerLang:
                            (widget.trailerVariants != null &&
                                widget.trailerVariants!.length >= 2)
                            ? _showTrailerLanguagePicker
                            : null,
                      ),
                    ),
                  ),
                ),
              ),
              // Karaoke word-level subtitle overlay (old player parity): words
              // light up one by one as they're spoken. Rendered only while
              // karaoke mode is on; media_kit's own subtitle view is hidden.
              if (_karaoke && !_locked)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 24,
                  child: IgnorePointer(
                    child: _KaraokeOverlay(
                      player: _player,
                      liveCue: _karaokeLiveCue,
                      sidecarCues: _karaokeSidecar,
                    ),
                  ),
                ),
              // Bottom controls: slide up + fade in/out with the controls.
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: IgnorePointer(
                  ignoring: !_controlsVisible,
                  child: AnimatedSlide(
                    offset: (_controlsVisible && !_locked)
                        ? Offset.zero
                        : const Offset(0, 0.45),
                    duration: const Duration(milliseconds: 220),
                    curve: Curves.easeOutCubic,
                    child: AnimatedOpacity(
                      opacity: (_controlsVisible && !_locked) ? 1.0 : 0.0,
                      duration: const Duration(milliseconds: 180),
                      child: _BottomBar(
                        player: _player,
                        isMuted: _muted,
                        tracksActive: _tracksActive,
                        onTrackSheet: _showTrackSheet,
                        onQueue: _showPlaylistSheet,
                        onRotate: _toggleRotationLock,
                        rotationLocked: _rotationLocked,
                        onFit: _cycleFit,
                        onMute: _toggleMute,
                        onScrubbing: _onScrubChanged,
                        previewThumb: _scrubThumbPath,
                        canSkip: widget.queueIds.length > 1,
                        onPrevious: _playPrevious,
                        onNext: () => _playNext(),
                        shuffleQueue: _shuffleQueue,
                        queueRepeat: _queueRepeat,
                        onToggleShuffle: () =>
                            setState(() => _shuffleQueue = !_shuffleQueue),
                        onCycleRepeat: () => setState(() {
                          _queueRepeat =
                              AudioRepeatMode.values[(_queueRepeat.index + 1) %
                                  AudioRepeatMode.values.length];
                        }),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _TopBar extends StatelessWidget {
  const _TopBar({
    required this.title,
    required this.sleepLabel,
    required this.sleepMenuLabel,
    required this.onSettings,
    required this.onMenu,
    this.trailerLangLabel,
    this.trailerSwitching = false,
    this.onTrailerLang,
  });

  final String title;
  final String? sleepLabel;
  final String? sleepMenuLabel;
  final VoidCallback onSettings;
  final ValueChanged<_PlayerMenuAction> onMenu;

  /// v1.0.1+19: shown ONLY while playing a YouTube trailer with 2+
  /// language variants — null for device videos, so the button never
  /// appears there (explicit request).
  final String? trailerLangLabel;
  final bool trailerSwitching;
  final VoidCallback? onTrailerLang;

  @override
  Widget build(BuildContext context) {
    Theme.of(context);
    return Container(
      padding: EdgeInsets.only(
        top: MediaQuery.of(context).padding.top + 2,
        left: 2,
        right: 2,
        bottom: 14,
      ),
      child: Row(
        children: [
          IconButton(
            tooltip: 'Back',
            icon: Icon(
              Icons.arrow_back,
              size: 22,
              color: AppColors.playerForeground,
            ),
            onPressed: () => Navigator.of(context).maybePop(),
          ),
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _LoopingTitle(title: title),
                if (sleepLabel != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.bedtime_outlined,
                          size: 11,
                          color: AppColors.playerForeground,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          sleepLabel!,
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w600,
                            color: AppColors.playerForeground,
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
          if (onTrailerLang != null)
            trailerSwitching
                ? Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    child: SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: AppColors.playerMuted,
                      ),
                    ),
                  )
                : IconButton(
                    tooltip:
                        'Trailer language (${trailerLangLabel ?? 'switch'})',
                    icon: Icon(
                      Icons.translate_rounded,
                      size: 21,
                      color: AppColors.playerForeground,
                    ),
                    onPressed: onTrailerLang,
                  ),
          PopupMenuButton<_PlayerMenuAction>(
            tooltip: 'More actions',
            icon: Icon(
              Icons.more_vert,
              size: 22,
              color: AppColors.playerForeground,
            ),
            color: AppColors.surface,
            elevation: 8,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(14),
            ),
            onSelected: onMenu,
            itemBuilder: (context) => [
              _topMenuItem(
                _PlayerMenuAction.info,
                Icons.info_outline,
                'Video info',
              ),
              _topMenuItem(
                _PlayerMenuAction.eq,
                Icons.graphic_eq,
                'Equalizer & Audio FX',
              ),
              _topMenuItem(
                _PlayerMenuAction.screenshot,
                Icons.camera_alt_outlined,
                'Screenshot',
              ),
              _topMenuItem(
                _PlayerMenuAction.cast,
                Icons.cast_outlined,
                'Cast to TV',
              ),
              _topMenuItem(
                _PlayerMenuAction.pip,
                Icons.picture_in_picture_alt_outlined,
                'Picture-in-Picture',
              ),
              _topMenuItem(
                _PlayerMenuAction.sleep,
                Icons.bedtime_outlined,
                sleepMenuLabel ?? 'Sleep timer',
              ),
            ],
          ),
          IconButton(
            tooltip: 'Player settings',
            icon: Icon(
              Icons.settings_outlined,
              size: 22,
              color: AppColors.playerForeground,
            ),
            onPressed: onSettings,
          ),
        ],
      ),
    );
  }

  PopupMenuItem<_PlayerMenuAction> _topMenuItem(
    _PlayerMenuAction value,
    IconData icon,
    String label,
  ) {
    return PopupMenuItem(
      value: value,
      height: 44,
      child: Row(
        children: [
          Icon(icon, size: 19, color: AppColors.accent),
          const SizedBox(width: 12),
          Text(
            label,
            style: TextStyle(
              color: AppColors.textPrimary,
              fontSize: 13.5,
              fontWeight: FontWeight.w500,
            ),
          ),
        ],
      ),
    );
  }
}

class _LoopingTitle extends StatefulWidget {
  const _LoopingTitle({required this.title});

  final String title;

  @override
  State<_LoopingTitle> createState() => _LoopingTitleState();
}

class _LoopingTitleState extends State<_LoopingTitle>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  double _textWidth = 0;
  bool _scrolling = false;

  static TextStyle get _style => TextStyle(
    color: AppColors.playerForeground,
    fontSize: 15.5,
    fontWeight: FontWeight.w600,
    shadows: const [Shadow(color: Colors.black87, blurRadius: 3)],
  );
  static const _gap = 42.0;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 8),
    );
  }

  @override
  void didUpdateWidget(covariant _LoopingTitle oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.title != widget.title) {
      _controller.stop();
      _controller.reset();
      _scrolling = false;
      _textWidth = 0;
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    Theme.of(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final painter = TextPainter(
          text: TextSpan(text: widget.title, style: _style),
          textDirection: TextDirection.ltr,
          maxLines: 1,
        )..layout();

        final shouldScroll = painter.width > constraints.maxWidth;
        if (shouldScroll != _scrolling || painter.width != _textWidth) {
          _textWidth = painter.width;
          _scrolling = shouldScroll;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            if (_scrolling) {
              final distance = _textWidth + _gap;
              _controller.duration = Duration(
                milliseconds: (distance / 34 * 1000).round().clamp(5000, 16000),
              );
              if (!_controller.isAnimating) _controller.repeat();
            } else {
              _controller.stop();
              _controller.reset();
            }
          });
        }

        if (!shouldScroll) {
          return Text(
            widget.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: _style,
          );
        }

        final distance = _textWidth + _gap;
        return ClipRect(
          child: AnimatedBuilder(
            animation: _controller,
            builder: (context, _) {
              final offset = -(_controller.value * distance);
              return Transform.translate(
                offset: Offset(offset, 0),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(widget.title, style: _style, maxLines: 1),
                    const SizedBox(width: _gap),
                    Text(widget.title, style: _style, maxLines: 1),
                  ],
                ),
              );
            },
          ),
        );
      },
    );
  }
}

class _BottomBar extends StatefulWidget {
  const _BottomBar({
    required this.player,
    required this.isMuted,
    required this.tracksActive,
    required this.onTrackSheet,
    required this.onQueue,
    required this.onRotate,
    required this.rotationLocked,
    required this.onFit,
    required this.onMute,
    required this.onScrubbing,
    required this.previewThumb,
    required this.canSkip,
    required this.onPrevious,
    required this.onNext,
    required this.shuffleQueue,
    required this.queueRepeat,
    required this.onToggleShuffle,
    required this.onCycleRepeat,
  });

  final Player player;
  final bool isMuted;
  final bool tracksActive;
  final VoidCallback onTrackSheet;
  final VoidCallback onQueue;
  final VoidCallback onRotate;
  final bool rotationLocked;
  final VoidCallback onFit;
  final VoidCallback onMute;
  final ValueChanged<bool> onScrubbing;

  /// Maps a 0..1 scrub fraction to a thumbnail-frame path (old 36-frame
  /// strip), or null while the strip isn't ready.
  final String? Function(double fraction)? previewThumb;
  final bool canSkip;
  final VoidCallback onPrevious;
  final VoidCallback onNext;

  /// v1.0.1 fix 3: queue transport modes for the shuffle/repeat buttons
  /// (identical semantics and pure math as the audio player).
  final bool shuffleQueue;
  final AudioRepeatMode queueRepeat;
  final VoidCallback onToggleShuffle;
  final VoidCallback onCycleRepeat;

  @override
  State<_BottomBar> createState() => _BottomBarState();
}

class _BottomBarState extends State<_BottomBar> {
  double? _dragValue; // 0..1 while the user scrubs the seek bar

  @override
  Widget build(BuildContext context) {
    Theme.of(context);
    return Container(
      padding: const EdgeInsets.fromLTRB(4, 8, 4, 4),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          _progressBar(),
          // Row 1: previous / play-pause / next — the transport trio. These
          // three stay white; the theme accent shows only as the press flash
          // behind them (old-player look).
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              _iconBtn(
                icon: Icons.shuffle,
                size: 22,
                compact: true,
                active: widget.shuffleQueue,
                tooltip: widget.shuffleQueue ? 'Shuffle: on' : 'Shuffle: off',
                onTap: widget.canSkip ? widget.onToggleShuffle : null,
              ),
              const SizedBox(width: 8),
              _iconBtn(
                icon: Icons.skip_previous,
                size: 30,
                accentPress: true,
                tooltip: 'Previous video',
                onTap: widget.canSkip ? widget.onPrevious : null,
              ),
              const SizedBox(width: 22),
              _playPause(),
              const SizedBox(width: 22),
              _iconBtn(
                icon: Icons.skip_next,
                size: 30,
                accentPress: true,
                tooltip: 'Next video',
                onTap: widget.canSkip ? widget.onNext : null,
              ),
              const SizedBox(width: 8),
              _iconBtn(
                icon: widget.queueRepeat == AudioRepeatMode.one
                    ? Icons.repeat_one
                    : Icons.repeat,
                size: 22,
                compact: true,
                active: widget.queueRepeat != AudioRepeatMode.off,
                tooltip: 'Repeat: ${widget.queueRepeat.name} — tap to cycle',
                onTap: widget.canSkip ? widget.onCycleRepeat : null,
              ),
            ],
          ),
          // Row 2 (compact): mute speed tracks | queue fit rotate.
          Row(
            children: [
              _iconBtn(
                icon: widget.isMuted ? Icons.volume_off : Icons.volume_up,
                active: widget.isMuted,
                tooltip: 'Mute',
                onTap: widget.onMute,
                compact: true,
              ),
              _speedMenu(),
              _iconBtn(
                tooltip: 'Subtitles, audio tracks, A-B loop, karaoke',
                icon: Icons.tune,
                active: widget.tracksActive,
                onTap: widget.onTrackSheet,
                compact: true,
              ),
              const Spacer(),
              _iconBtn(
                icon: Icons.playlist_play,
                tooltip: 'Playlists',
                onTap: widget.onQueue,
                compact: true,
              ),
              _iconBtn(
                tooltip: 'Fit: Fit / Crop / Stretch / 16:9 / 4:3 / Original',
                icon: Icons.aspect_ratio,
                onTap: widget.onFit,
                compact: true,
              ),
              _iconBtn(
                tooltip: widget.rotationLocked
                    ? 'Rotation locked - tap for auto'
                    : 'Auto-rotate - tap to lock',
                icon: widget.rotationLocked
                    ? Icons.screen_lock_rotation
                    : Icons.screen_rotation,
                active: widget.rotationLocked,
                onTap: widget.onRotate,
                compact: true,
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _playPause() {
    return StreamBuilder<bool>(
      stream: widget.player.stream.playing,
      initialData: widget.player.state.playing,
      builder: (context, snapshot) {
        final playing = snapshot.data ?? false;
        return _iconBtn(
          icon: playing ? Icons.pause_circle_filled : Icons.play_circle_filled,
          size: 46,
          accentPress: true,
          onTap: widget.player.playOrPause,
        );
      },
    );
  }

  /// Modern speed screen: a draggable bottom sheet with a 0.5×–4.0× slider
  /// (0.25× steps) and quick preset chips. The bottom-bar label stays
  /// accent-coloured like the old player's "1.0×".
  Widget _speedMenu() {
    return StreamBuilder<double>(
      stream: widget.player.stream.rate,
      initialData: widget.player.state.rate,
      builder: (context, snapshot) {
        final rate = nearestPlaybackRate(snapshot.data ?? 1.0);
        return InkWell(
          borderRadius: BorderRadius.circular(6),
          onTap: _showSpeedSheet,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 12),
            child: Text(
              '${rate}x',
              style: TextStyle(color: AppColors.playerForeground, fontSize: 11),
            ),
          ),
        );
      },
    );
  }

  void _showSpeedSheet() {
    // The live value is declared ONCE here, in the method frame, so the
    // builder and the drag/chip callbacks all capture the SAME variable.
    // (Previously `var current = initial` sat inside the builder and was
    // re-initialised on every rebuild, so the slider thumb and the "x"
    // readout snapped back to the start value while only the rate itself
    // changed — the sheet "looked broken".)
    var current = nearestPlaybackRate(widget.player.state.rate);
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: AppColors.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetContext) => StatefulBuilder(
        builder: (context, setSheetState) {
          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 10, 20, 18),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _SheetHandle(),
                  Padding(
                    padding: EdgeInsets.fromLTRB(4, 0, 4, 2),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: LText(
                        'Playback speed',
                        style: TextStyle(
                          color: AppColors.textPrimary,
                          fontSize: 18,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ),
                  Text(
                    '${current}x',
                    style: TextStyle(
                      color: AppColors.accent,
                      fontSize: 30,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  Slider(
                    value: current,
                    min: 0.5,
                    max: 4.0,
                    divisions: 14, // 0.25× steps
                    activeColor: AppColors.accent,
                    inactiveColor: AppColors.border,
                    onChanged: (v) {
                      final snapped = nearestPlaybackRate(v);
                      setSheetState(() => current = snapped);
                      // Apply live so the change is audible while dragging
                      // and never lost when the gesture ends abruptly.
                      unawaited(widget.player.setRate(snapped));
                      // v29: remember the choice so it survives this video.
                      unawaited(
                        PlayerSettings.instance.setPlaybackRate(snapped),
                      );
                    },
                    onChangeEnd: (v) {
                      final snapped = nearestPlaybackRate(v);
                      widget.player.setRate(snapped);
                      PlayerSettings.instance.setPlaybackRate(snapped);
                    },
                  ),
                  Padding(
                    padding: EdgeInsets.only(top: 2, bottom: 10),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        LText(
                          '0.5×',
                          style: TextStyle(
                            color: AppColors.textSecondary,
                            fontSize: 11.5,
                          ),
                        ),
                        LText(
                          '4.0×',
                          style: TextStyle(
                            color: AppColors.textSecondary,
                            fontSize: 11.5,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    alignment: WrapAlignment.center,
                    children: [
                      // The old app's exact preset list (0.5× .. 3.0×).
                      for (final r in const [
                        0.5,
                        0.75,
                        1.0,
                        1.25,
                        1.5,
                        1.75,
                        2.0,
                        2.5,
                        3.0,
                      ])
                        _speedChip(
                          rate: r,
                          active: r == nearestPlaybackRate(current),
                          onTap: () {
                            setSheetState(() => current = r);
                            widget.player.setRate(r);
                            PlayerSettings.instance.setPlaybackRate(r);
                          },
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

  Widget _speedChip({
    required double rate,
    required bool active,
    required VoidCallback onTap,
  }) {
    return InkWell(
      borderRadius: BorderRadius.circular(18),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        decoration: BoxDecoration(
          color: active
              ? AppColors.accent
              : AppColors.surfaceAlt.withValues(alpha: 0.7),
          borderRadius: BorderRadius.circular(18),
          border: Border.all(
            color: active ? AppColors.accent : AppColors.border,
            width: 1,
          ),
        ),
        child: Text(
          '${rate}x',
          style: TextStyle(
            color: active ? AppColors.onAccent : AppColors.textPrimary,
            fontSize: 13,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }

  /// The seek slider + time labels. While the user DRAGS, a bubble floats
  /// above the thumb with the exact timestamp (the old player also showed a
  /// video-frame thumbnail here; that needs the background thumbnailer,
  /// which lands in a later drop).
  Widget _progressBar() {
    return StreamBuilder<Duration>(
      stream: widget.player.stream.position,
      initialData: widget.player.state.position,
      builder: (context, posSnapshot) {
        return StreamBuilder<Duration>(
          stream: widget.player.stream.duration,
          initialData: widget.player.state.duration,
          builder: (context, durSnapshot) {
            final position = posSnapshot.data ?? Duration.zero;
            final duration = durSnapshot.data ?? Duration.zero;
            final totalMs = duration.inMilliseconds.clamp(1, 1 << 62);
            final value =
                _dragValue ??
                (position.inMilliseconds / totalMs).clamp(0.0, 1.0);
            final shownMs =
                (_dragValue != null
                        ? _dragValue! * totalMs
                        : position.inMilliseconds)
                    .round();
            return Row(
              children: [
                Text(
                  formatDuration(Duration(milliseconds: shownMs)),
                  style: _timeStyle,
                ),
                const SizedBox(width: 4),
                Expanded(
                  child: LayoutBuilder(
                    builder: (context, c) {
                      final w = c.maxWidth;
                      const bubbleW = 132.0;
                      final dragging = _dragValue != null;
                      final rawLeft = dragging
                          ? _dragValue! * (w - 28) + 14 - bubbleW / 2
                          : 0.0;
                      final left = rawLeft
                          .clamp(0.0, (w - bubbleW).clamp(0.0, w))
                          .toDouble();
                      return Stack(
                        clipBehavior: Clip.none,
                        alignment: Alignment.center,
                        children: [
                          SliderTheme(
                            data: SliderTheme.of(context).copyWith(
                              trackHeight: 3,
                              thumbShape: const RoundSliderThumbShape(
                                enabledThumbRadius: 6,
                              ),
                              overlayShape: const RoundSliderOverlayShape(
                                overlayRadius: 14,
                              ),
                              activeTrackColor: AppColors.playerForeground,
                              inactiveTrackColor: AppColors.playerForeground
                                  .withValues(alpha: 0.15),
                              thumbColor: AppColors.playerForeground,
                            ),
                            child: Slider(
                              value: value,
                              onChangeStart: (v) {
                                widget.onScrubbing(true);
                                setState(() => _dragValue = v);
                              },
                              onChanged: (v) => setState(() => _dragValue = v),
                              onChangeEnd: (v) {
                                widget.player.seek(
                                  Duration(milliseconds: (v * totalMs).round()),
                                );
                                setState(() => _dragValue = null);
                                widget.onScrubbing(false);
                              },
                            ),
                          ),
                          if (dragging)
                            Positioned(
                              bottom: 30,
                              left: left,
                              child: IgnorePointer(
                                child: _ScrubBubble(
                                  time: Duration(milliseconds: shownMs),
                                  thumbPath: widget.previewThumb?.call(
                                    _dragValue!,
                                  ),
                                ),
                              ),
                            ),
                        ],
                      );
                    },
                  ),
                ),
                const SizedBox(width: 4),
                Text(formatDuration(duration), style: _timeStyle),
              ],
            );
          },
        );
      },
    );
  }

  /// Enabled overlay glyphs stay fully white in both themes. Actual disabled
  /// actions remain distinguishable. Accent is only interaction/state feedback.
  Widget _iconBtn({
    required IconData icon,
    VoidCallback? onTap,
    bool active = false,
    double size = 24,
    bool compact = false,
    String? tooltip,
    bool accentPress = false,
  }) {
    final accent = AppColors.accent;
    final enabled = onTap != null;
    final IconData shownIcon = icon;
    final Color color = enabled ? AppColors.playerForeground : Colors.white38;
    return IconButton(
      tooltip: tooltip,
      icon: Icon(
        shownIcon,
        size: compact ? 20 : size,
        color: color,
        shadows: const [Shadow(color: Colors.black87, blurRadius: 3)],
      ),
      splashColor: accentPress ? accent.withValues(alpha: 0.45) : null,
      highlightColor: accentPress ? accent.withValues(alpha: 0.28) : null,
      style: active
          ? ButtonStyle(
              backgroundColor: WidgetStateProperty.all(
                accent.withValues(alpha: 0.22),
              ),
            )
          : null,
      constraints: compact
          ? const BoxConstraints.tightFor(width: 34, height: 40)
          : null,
      padding: compact ? EdgeInsets.zero : null,
      visualDensity: compact ? VisualDensity.compact : null,
      onPressed: enabled ? onTap : null,
    );
  }

  /// Elapsed/remaining clock keeps a neutral white so the accent is carried
  /// by the control glyphs and the progress track, not by every label.
  static TextStyle get _timeStyle =>
      const TextStyle(fontSize: 12, color: Colors.white70);
}

class _LockChip extends StatelessWidget {
  const _LockChip({
    required this.icon,
    required this.onTap,
    this.onDoubleTap,
    this.onLongPress,
  });

  final IconData icon;
  final VoidCallback onTap;
  final VoidCallback? onDoubleTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    Theme.of(context);
    return Material(
      color: Colors.black.withValues(alpha: .3),
      shape: const CircleBorder(side: BorderSide(color: Colors.white30)),
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: onTap,
        onDoubleTap: onDoubleTap,
        onLongPress: onLongPress,
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Icon(icon, color: Colors.white, size: 20),
        ),
      ),
    );
  }
}

/// The old player's seek bubble: a video-frame thumbnail from the 36-frame
/// strip above the exact timestamp. Falls back to a dark placeholder until
/// the native strip is ready.
class _ScrubBubble extends StatelessWidget {
  const _ScrubBubble({required this.time, this.thumbPath});

  final Duration time;
  final String? thumbPath;

  @override
  Widget build(BuildContext context) {
    Theme.of(context);
    const bubbleW = 132.0;
    return Container(
      width: bubbleW,
      padding: const EdgeInsets.fromLTRB(5, 5, 5, 6),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.88),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: Colors.white24),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(6),
            child: SizedBox(
              width: bubbleW - 10,
              height: (bubbleW - 10) * 9 / 16,
              child: thumbPath != null
                  ? Image.file(
                      File(thumbPath!),
                      fit: BoxFit.cover,
                      gaplessPlayback: true,
                      cacheWidth: 260,
                      // Frames can arrive mid-drag.
                      errorBuilder: (_, _, _) => const _NoThumb(),
                    )
                  : const _NoThumb(),
            ),
          ),
          const SizedBox(height: 4),
          Text(
            formatDuration(time),
            style: const TextStyle(
              color: Colors.white,
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }
}

class _NoThumb extends StatelessWidget {
  const _NoThumb();

  @override
  Widget build(BuildContext context) {
    Theme.of(context);
    return Container(
      color: const Color(0xFF1e1e2a),
      alignment: Alignment.center,
      child: const Icon(Icons.movie_outlined, color: Colors.white24, size: 18),
    );
  }
}

/// The old player's transient indicator: a pill that pops with scale+fade,
/// accent icon + accent border, values swap instantly.
class _IndicatorPill extends StatelessWidget {
  const _IndicatorPill({this.icon, required this.label});

  final IconData? icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
      decoration: BoxDecoration(
        color: const Color(0xFF161622).withValues(alpha: 0.88),
        borderRadius: BorderRadius.circular(24),
        border: Border.all(
          color: AppColors.mediaAccent.withValues(alpha: 0.35),
          width: 1.2,
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.45),
            blurRadius: 16,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, color: AppColors.mediaAccent, size: 20),
            const SizedBox(width: 8),
          ],
          Text(
            label,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 14.5,
              fontWeight: FontWeight.bold,
              letterSpacing: 0.2,
            ),
          ),
        ],
      ),
    );
  }
}

/// Big centred speed badge shown for the whole long-press boost (old look).
class _BoostBadge extends StatelessWidget {
  const _BoostBadge({super.key, required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
      decoration: BoxDecoration(
        color: AppColors.mediaAccent.withValues(alpha: 0.9),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.fast_forward, color: AppColors.mediaOnAccent, size: 19),
          const SizedBox(width: 5),
          Text(
            label,
            style: TextStyle(
              color: AppColors.mediaOnAccent,
              fontSize: 15,
              fontWeight: FontWeight.bold,
            ),
          ),
        ],
      ),
    );
  }
}

class _SheetHandle extends StatelessWidget {
  const _SheetHandle();

  @override
  Widget build(BuildContext context) {
    Theme.of(context);
    return Center(
      child: Container(
        width: 38,
        height: 4,
        margin: const EdgeInsets.only(bottom: 10),
        decoration: BoxDecoration(
          color: AppColors.textSecondary.withValues(alpha: .5),
          borderRadius: BorderRadius.circular(8),
        ),
      ),
    );
  }
}

/// The player's playlist sheet: lists ONLY the user's created playlists
/// (never the raw all-videos queue). Tap a playlist to see its videos;
/// tap a video to play it from there (the playlist becomes the queue).
class _PlaylistsSheetView extends StatefulWidget {
  const _PlaylistsSheetView({
    required this.store,
    required this.playlists,
    required this.onPlay,
  });

  final LocalStore store;
  final Map<String, List<String>> playlists;
  final Future<void> Function(AssetEntity asset, List<AssetEntity> queue)
  onPlay;

  @override
  State<_PlaylistsSheetView> createState() => _PlaylistsSheetViewState();
}

class _PlaylistsSheetViewState extends State<_PlaylistsSheetView> {
  String? _open;
  List<AssetEntity> _videos = const [];
  bool _resolving = false;

  Future<void> _openPlaylist(String name) async {
    setState(() {
      _open = name;
      _resolving = true;
      _videos = const [];
    });
    final ids = widget.playlists[name] ?? const [];
    final list = <AssetEntity>[];
    for (final id in ids) {
      final a = await AssetEntity.fromId(id);
      if (a != null) list.add(a);
    }
    if (!mounted || _open != name) return;
    setState(() {
      _videos = list;
      _resolving = false;
    });
  }

  Future<void> _play(AssetEntity asset) async {
    Navigator.of(context).pop();
    await widget.onPlay(asset, _videos);
  }

  @override
  Widget build(BuildContext context) {
    Theme.of(context);
    return SafeArea(
      child: SizedBox(
        height: MediaQuery.of(context).size.height * 0.75,
        child: Column(
          children: [
            _SheetHandle(),
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 0, 18, 10),
              child: Row(
                children: [
                  if (_open != null)
                    IconButton(
                      tooltip: 'All playlists',
                      icon: Icon(
                        Icons.arrow_back_rounded,
                        color: AppColors.textSecondary,
                      ),
                      onPressed: () => setState(() => _open = null),
                    ),
                  Expanded(
                    child: Text(
                      _open ?? 'Playlists',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: AppColors.textPrimary,
                        fontSize: 18,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Divider(height: 1, color: AppColors.border),
            Expanded(child: _open == null ? _list() : _detail()),
          ],
        ),
      ),
    );
  }

  Widget _list() {
    final names = widget.playlists.keys.toList();
    if (names.isEmpty) {
      return Center(
        child: Padding(
          padding: EdgeInsets.all(28),
          child: LText(
            'No playlists yet.\nCreate one from the home screen '
            '(Playlists tile), then long-press a video → "Add to playlist".',
            textAlign: TextAlign.center,
            style: TextStyle(color: AppColors.textSecondary, height: 1.4),
          ),
        ),
      );
    }
    return ListView.builder(
      itemCount: names.length,
      itemBuilder: (context, i) {
        final name = names[i];
        final count = widget.playlists[name]?.length ?? 0;
        return ListTile(
          leading: Icon(Icons.playlist_play_rounded, color: AppColors.accent),
          title: Text(
            name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: AppColors.textPrimary,
              fontWeight: FontWeight.w600,
            ),
          ),
          subtitle: Text(
            '$count video${count == 1 ? '' : 's'}',
            style: TextStyle(color: AppColors.textSecondary, fontSize: 12),
          ),
          trailing: Icon(
            Icons.chevron_right_rounded,
            color: AppColors.textSecondary,
          ),
          onTap: () => _openPlaylist(name),
        );
      },
    );
  }

  Widget _detail() {
    if (_resolving) {
      return Center(child: CircularProgressIndicator(color: AppColors.accent));
    }
    if (_videos.isEmpty) {
      return Center(
        child: Padding(
          padding: EdgeInsets.all(28),
          child: LText(
            'No playable videos in this playlist.',
            textAlign: TextAlign.center,
            style: TextStyle(color: AppColors.textSecondary),
          ),
        ),
      );
    }
    return ListView.builder(
      itemCount: _videos.length,
      itemBuilder: (context, i) {
        final a = _videos[i];
        return ListTile(
          leading: Icon(
            Icons.play_circle_outline_rounded,
            color: AppColors.textSecondary,
          ),
          title: Text(
            a.title ?? 'Video',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(color: AppColors.textPrimary),
          ),
          onTap: () => _play(a),
        );
      },
    );
  }
}

/// Karaoke word-level subtitle overlay, ported from the old app's
/// `KaraokeSubtitle`. Words light up (accent + bold) one by one as they're
/// spoken; unlit words stay dim. Repaints on the player's position stream.
class _KaraokeOverlay extends StatelessWidget {
  const _KaraokeOverlay({
    required this.player,
    required this.liveCue,
    required this.sidecarCues,
  });

  final Player player;
  final SrtCue? liveCue;
  final List<SrtCue> sidecarCues;

  @override
  Widget build(BuildContext context) {
    Theme.of(context);
    return StreamBuilder<Duration>(
      stream: player.stream.position,
      builder: (context, snap) {
        final posMs = (snap.data ?? Duration.zero).inMilliseconds;
        final cue = karaokeCueAt(liveCue, sidecarCues, posMs);
        if (cue == null) return const SizedBox.shrink();
        final activeIdx = karaokeWordIndex(cue, posMs);
        final words = cue.text
            .split(RegExp(r'\s+'))
            .where((w) => w.isNotEmpty)
            .toList();
        const baseColor = Colors.white54;
        const shadow = [
          Shadow(color: Colors.black, blurRadius: 6),
          Shadow(color: Colors.black, offset: Offset(0, 1)),
        ];
        final spans = <InlineSpan>[
          for (var i = 0; i < words.length; i++)
            TextSpan(
              text: i == 0 ? words[i] : ' ${words[i]}',
              style: TextStyle(
                color: i <= activeIdx ? AppColors.mediaAccent : baseColor,
                fontSize: 17,
                fontWeight: i == activeIdx ? FontWeight.w800 : FontWeight.w500,
                shadows: shadow,
                height: 1.35,
              ),
            ),
        ];
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Text.rich(
            TextSpan(children: spans),
            textAlign: TextAlign.center,
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
          ),
        );
      },
    );
  }
}

/// v1.0.1+63: LIVE TV buffer progress — big percentage with a thin ring,
/// replacing the bare loading circle for IPTV streams. 0% while the
/// engine is still connecting; climbs as the demuxer cache fills.
class _LiveTvBufferBadge extends StatelessWidget {
  const _LiveTvBufferBadge({required this.pct});

  final double pct;

  @override
  Widget build(BuildContext context) {
    Theme.of(context);
    final shown = pct.clamp(0, 100).round();
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(
          width: 64,
          height: 64,
          child: Stack(
            alignment: Alignment.center,
            children: [
              SizedBox(
                width: 64,
                height: 64,
                child: CircularProgressIndicator(
                  value: shown > 0 ? shown / 100 : null,
                  strokeWidth: 3,
                  color: Colors.white,
                  backgroundColor: Colors.white24,
                ),
              ),
              Text(
                '$shown%',
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 16,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 8),
        Text(
          pct <= 0 ? 'CONNECTING…' : 'BUFFERING',
          style: const TextStyle(
            color: Colors.white70,
            fontSize: 10,
            letterSpacing: 2,
            fontWeight: FontWeight.w600,
          ),
        ),
      ],
    );
  }
}
