import 'dart:async';
import 'dart:io' show Platform, HttpClient;
import 'dart:ui' show ImageFilter;
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../models/anime.dart';
import '../services/api_service.dart';
import '../services/app_player.dart';
import '../services/download_service.dart';
import '../services/hls_proxy.dart';
import '../widgets/download_sheet.dart';
import '../widgets/error_dialog.dart';
import '../widgets/webview_player.dart';
import '../widgets/tv_focusable.dart';
import '../services/tv_service.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:window_manager/window_manager.dart';
import '../ui/tokens.dart';

bool get _isDesktop =>
    !kIsWeb && (Platform.isLinux || Platform.isWindows || Platform.isMacOS);

class EpisodePage extends StatefulWidget {
  final String animeSlug;
  final int episodeNumber;
  final String animeTitle;

  /// Filtra la grilla para mostrar únicamente capítulos disponibles localmente.
  final bool offlineLibrary;

  const EpisodePage({
    super.key,
    required this.animeSlug,
    required this.episodeNumber,
    required this.animeTitle,
    this.offlineLibrary = false,
  });

  @override
  State<EpisodePage> createState() => _EpisodePageState();
}

class _ServerQualityCandidate {
  final ServerMirror server;
  final String videoUrl;
  final String videoType;
  final Map<String, String>? headers;
  final int height;
  final int bandwidth;
  final int responseTimeMs;
  final double measuredMbps;

  _ServerQualityCandidate({
    required this.server,
    required this.videoUrl,
    required this.videoType,
    this.headers,
    required this.height,
    required this.bandwidth,
    required this.responseTimeMs,
    this.measuredMbps = 0.0,
  });
}

enum _PlayerTvFocus { none, backButton, playPause, fullscreen, pageContent }

class _EpisodePageState extends State<EpisodePage>
    with TickerProviderStateMixin {
  _PlayerTvFocus _tvFocus = _PlayerTvFocus.none;
  final FocusNode _playerFocusNode = FocusNode();
  final FocusNode _pageContentFocusNode = FocusNode();
  final FocusNode _prevBtnFocusNode = FocusNode(
    canRequestFocus: false,
    skipTraversal: true,
  );
  final FocusNode _nextBtnFocusNode = FocusNode(
    canRequestFocus: false,
    skipTraversal: true,
  );
  EpisodeDetail? _episode;
  AnimeDetail? _animeDetail;
  bool _loading = true;

  // ignore: unused_field
  String? _offlinePath;

  String? _activeServer;
  String? _currentVideoType;
  String _activeVariant = 'DUB';
  bool _isFullscreen = false;
  bool _autoPlayedNext = false;

  bool _controlsVisible = true;
  bool _isDragging = false;
  double? _dragValue;
  Timer? _hideTimer;
  AnimationController? _controlsAnim;
  AnimationController? _seekAnim;
  AnimationController? _seekFadeAnim;
  double? _seekDelta;
  bool _seekAnimating = false;

  int _seekAccumulatorMs = 0;
  DateTime? _lastSeekTapTime;
  int _seekBasePosition = 0;
  static const Duration _seekAccumulationWindow = Duration(milliseconds: 1500);
  Timer? _seekResetTimer;
  Timer? _seekDebounceTimer;
  int? _targetSeekPositionMs;

  static const _pipChannel = MethodChannel('com.mapleprojects.animaple/pip');
  bool _isPipMode = false;

  /// Puntero oculto por inactividad dentro del área de video.
  bool _cursorHidden = false;

  /// El puntero está sobre el reproductor (solo escritorio).
  bool _pointerInPlayer = false;

  Set<int> _watchedEpisodes = {};

  static const _mediaChannel = MethodChannel(
    'com.mapleprojects.animaple/media_session',
  );

  bool _showCountdown = false;
  int _countdownSeconds = 5;
  Timer? _countdownTimer;

  Timer? _positionTimer;

  int _lastPositionMs = 0;

  String? _lastVideoUrl;
  Map<String, String>? _lastVideoHeaders;

  bool _reconnecting = false;
  Timer? _reconnectTimer;
  Timer? _stallWatchdogTimer;
  int _stallTicks = 0;
  int _reconnectAttempts = 0;

  /// El usuario pausó a propósito.
  ///
  /// Sin esta bandera no se puede distinguir una pausa deliberada de una
  /// pausa que provoca el sistema (pérdida de foco de audio, el televisor
  /// suspendiendo la actividad, un cambio de app). El watchdog de stall solo
  /// miraba `isPlaying`, así que cuando el reproductor quedaba pausado por su
  /// cuenta nadie lo reanudaba: la pantalla se quedaba en negro con el botón
  /// de play y el episodio no continuaba.
  bool _userPaused = false;

  /// Ticks consecutivos con el reproductor pausado sin que el usuario lo haya
  /// pedido. Al llegar al umbral se intenta reanudar.
  int _unintendedPauseTicks = 0;

  /// Comprueba si el reproductor arrancó tras reanudarlo; si no, reabre.
  Timer? _reopenCheckTimer;

  /// Registra una pausa pedida por el usuario.
  ///
  /// Es el único punto que debe marcar la intención de pausa: además de la
  /// bandera, invalida cualquier recuperación automática en curso. El timer de
  /// reconexión es periódico (6 s) y su tick hace open()+play() sin mirar la
  /// intención del usuario, así que si sobrevive a la pausa reanuda la
  /// reproducción por su cuenta (evidencia en player.log: '[PLAYING] false' y
  /// 4 s después 'Reconnect intent: ... (resume 342375ms)').
  void _markUserPaused() {
    _userPaused = true;
    _unintendedPauseTicks = 0;
    _stallTicks = 0;
    _reopenCheckTimer?.cancel();
    _reopenCheckTimer = null;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _reconnecting = false;
    if (mounted) setState(() {});
  }

  /// Registra que el usuario quiere reproducir (reanudar o abrir una fuente).
  void _markUserPlaying() {
    _userPaused = false;
    _unintendedPauseTicks = 0;
    _stallTicks = 0;
  }

  bool _prewarming = false;

  bool _probing = false;
  final Map<String, double> _probeSpeeds = {};
  String? _probeChosen;
  bool _probeOverlayDismissed = false;

  int _pendingSeek = -1;

  final Set<String> _failedServers = {};

  bool _sourceStarted = false;

  late int _currentEp;

  late final AppPlayer _player;

  @override
  void initState() {
    super.initState();
    if (TvService.isTvMode) {
      _isFullscreen = true;
    }
    _currentEp = widget.episodeNumber;
    _player = AppPlayer.create();
    _controlsAnim = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 250),
      value: 1.0,
    );
    _seekAnim = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 600),
    );
    _seekFadeAnim = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 300),
      value: 1.0,
    );
    _player.isPlaying.addListener(_onStateChanged);
    _player.finishedCount.addListener(_onFinished);
    _player.error.addListener(_onError);
    _player.isLoading.addListener(_onLoading);
    _player.positionMs.addListener(_onPositionChanged);
    _player.durationMs.addListener(_onDurationChanged);
    _startPositionTimer();
    _startStallWatchdog();
    _load();
    _initPip();
    _initMediaSession();
  }

  void _initPip() {
    _pipChannel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'onPipModeChanged':
          final isInPip = call.arguments as bool;
          if (mounted) {
            setState(() {
              _isPipMode = isInPip;
              if (isInPip) {
                _controlsVisible = false;
                _controlsAnim!.value = 0;
                _hideTimer?.cancel();
              }
            });
            if (!isInPip) {
              // Exiting PiP — pause video so audio stops. Es una parada pedida
              // por el usuario, así que el watchdog no debe reanudarla.
              _markUserPaused();
              _player.pause();
              SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
            }
          }
          break;
        case 'pipTogglePlayPause':
          // User tapped play/pause in PiP controls
          _togglePlayPause();
          break;
        case 'mediaTogglePlayPause':
          _togglePlayPause();
          break;
        case 'mediaStop':
          _closePlayback();
          break;
        case 'onUserLeaveHint':
          break;
      }
    });
  }

  void _initMediaSession() {
    _mediaChannel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'mediaPlay':
          if (!_player.isPlaying.value) _togglePlayPause();
          break;
        case 'mediaPause':
          if (_player.isPlaying.value) _togglePlayPause();
          break;
        case 'mediaSeekTo':
          final ms = (call.arguments as num?)?.toInt() ?? 0;
          _player.seekTo(ms);
          break;
        case 'mediaStop':
          _markUserPaused();
          _player.pause();
          _dismissMediaNotification();
          break;
      }
    });
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    final isDown = event is KeyDownEvent;
    final isRepeat = event is KeyRepeatEvent;
    if (!isDown && !isRepeat) return KeyEventResult.ignored;
    final key = event.logicalKey;

    final isSeekKey =
        key == LogicalKeyboardKey.arrowLeft ||
        key == LogicalKeyboardKey.arrowRight ||
        key == LogicalKeyboardKey.mediaRewind ||
        key == LogicalKeyboardKey.mediaFastForward;

    if (isRepeat && !isSeekKey) {
      return KeyEventResult.ignored;
    }

    if (TvService.isTvMode) {
      if (key == LogicalKeyboardKey.escape ||
          key == LogicalKeyboardKey.backspace) {
        if (_controlsVisible) {
          _hideTimer?.cancel();
          setState(() {
            _controlsVisible = false;
            _tvFocus = _PlayerTvFocus.none;
          });
          _controlsAnim?.reverse();
          return KeyEventResult.handled;
        } else if (_isFullscreen) {
          _toggleFullscreen();
          return KeyEventResult.handled;
        } else {
          _closePlayback();
          return KeyEventResult.handled;
        }
      }

      if (_tvFocus == _PlayerTvFocus.pageContent) {
        if (key == LogicalKeyboardKey.arrowUp) {
          _pageContentFocusNode.unfocus();
          _playerFocusNode.requestFocus();
          _showControlsTemporarily();
          setState(() {
            _tvFocus = _PlayerTvFocus.fullscreen;
          });
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      }

      // Salto de 10s con izquierda o derecha de una pulsación o continuo por repetición.
      final isNavigatingButtons =
          _controlsVisible &&
          ((_tvFocus == _PlayerTvFocus.playPause &&
                  key == LogicalKeyboardKey.arrowRight) ||
              (_tvFocus == _PlayerTvFocus.fullscreen &&
                  key == LogicalKeyboardKey.arrowLeft));

      if (!isNavigatingButtons && isSeekKey) {
        final delta =
            (key == LogicalKeyboardKey.arrowLeft ||
                key == LogicalKeyboardKey.mediaRewind)
            ? -10000
            : 10000;
        _seekRelative(delta);
        if (_controlsVisible) _startHideTimer();
        return KeyEventResult.handled;
      }

      if (!_controlsVisible) {
        if (key == LogicalKeyboardKey.arrowDown) {
          if (!_isFullscreen) {
            _playerFocusNode.unfocus();
            _pageContentFocusNode.requestFocus();
            setState(() {
              _tvFocus = _PlayerTvFocus.pageContent;
            });
            return KeyEventResult.handled;
          }
          _showControlsTemporarily();
          setState(() {
            _tvFocus = _PlayerTvFocus.playPause;
          });
          return KeyEventResult.handled;
        }
        if (key == LogicalKeyboardKey.arrowUp) {
          _showControlsTemporarily();
          setState(() {
            _tvFocus = _PlayerTvFocus.playPause;
          });
          return KeyEventResult.handled;
        }
        if (key == LogicalKeyboardKey.space ||
            key == LogicalKeyboardKey.select ||
            key == LogicalKeyboardKey.enter ||
            key == LogicalKeyboardKey.numpadEnter ||
            key == LogicalKeyboardKey.gameButtonA ||
            key == LogicalKeyboardKey.mediaPlayPause) {
          _togglePlayPause();
          return KeyEventResult.handled;
        }
        if (key == LogicalKeyboardKey.mediaPlay) {
          _markUserPlaying();
          _player.play();
          return KeyEventResult.handled;
        }
        if (key == LogicalKeyboardKey.mediaPause) {
          _markUserPaused();
          _player.pause();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      }

      // ── Controles visibles en TV ──
      if (_tvFocus == _PlayerTvFocus.backButton) {
        if (key == LogicalKeyboardKey.arrowDown) {
          _startHideTimer();
          setState(() {
            _tvFocus = _PlayerTvFocus.playPause;
          });
          return KeyEventResult.handled;
        }
        if (key == LogicalKeyboardKey.space ||
            key == LogicalKeyboardKey.select ||
            key == LogicalKeyboardKey.enter ||
            key == LogicalKeyboardKey.numpadEnter ||
            key == LogicalKeyboardKey.gameButtonA) {
          _closePlayback();
          return KeyEventResult.handled;
        }
        return KeyEventResult.handled;
      } else if (_tvFocus == _PlayerTvFocus.playPause) {
        if (key == LogicalKeyboardKey.arrowRight) {
          _startHideTimer();
          setState(() {
            _tvFocus = _PlayerTvFocus.fullscreen;
          });
          return KeyEventResult.handled;
        }
        if (key == LogicalKeyboardKey.arrowUp) {
          if (!_isFullscreen) {
            _startHideTimer();
            setState(() {
              _tvFocus = _PlayerTvFocus.backButton;
            });
            return KeyEventResult.handled;
          }
          _hideTimer?.cancel();
          setState(() {
            _controlsVisible = false;
            _tvFocus = _PlayerTvFocus.none;
          });
          _controlsAnim?.reverse();
          return KeyEventResult.handled;
        }
        if (key == LogicalKeyboardKey.arrowDown) {
          if (!_isFullscreen) {
            _hideTimer?.cancel();
            _playerFocusNode.unfocus();
            _pageContentFocusNode.requestFocus();
            setState(() {
              _controlsVisible = false;
              _tvFocus = _PlayerTvFocus.pageContent;
            });
            _controlsAnim?.reverse();
            return KeyEventResult.handled;
          }
          _startHideTimer();
          return KeyEventResult.handled;
        }
        if (key == LogicalKeyboardKey.space ||
            key == LogicalKeyboardKey.select ||
            key == LogicalKeyboardKey.enter ||
            key == LogicalKeyboardKey.numpadEnter ||
            key == LogicalKeyboardKey.gameButtonA ||
            key == LogicalKeyboardKey.mediaPlayPause) {
          _togglePlayPause();
          _startHideTimer();
          return KeyEventResult.handled;
        }
      } else if (_tvFocus == _PlayerTvFocus.fullscreen) {
        if (key == LogicalKeyboardKey.arrowLeft) {
          _startHideTimer();
          setState(() {
            _tvFocus = _PlayerTvFocus.playPause;
          });
          return KeyEventResult.handled;
        }
        if (key == LogicalKeyboardKey.arrowUp) {
          _hideTimer?.cancel();
          setState(() {
            _controlsVisible = false;
            _tvFocus = _PlayerTvFocus.none;
          });
          _controlsAnim?.reverse();
          return KeyEventResult.handled;
        }
        if (key == LogicalKeyboardKey.arrowDown) {
          if (!_isFullscreen) {
            _hideTimer?.cancel();
            _playerFocusNode.unfocus();
            _pageContentFocusNode.requestFocus();
            setState(() {
              _controlsVisible = false;
              _tvFocus = _PlayerTvFocus.pageContent;
            });
            _controlsAnim?.reverse();
            return KeyEventResult.handled;
          }
          _startHideTimer();
          return KeyEventResult.handled;
        }
        if (key == LogicalKeyboardKey.space ||
            key == LogicalKeyboardKey.select ||
            key == LogicalKeyboardKey.enter ||
            key == LogicalKeyboardKey.numpadEnter ||
            key == LogicalKeyboardKey.gameButtonA) {
          _toggleFullscreen();
          _startHideTimer();
          return KeyEventResult.handled;
        }
      } else {
        if (key == LogicalKeyboardKey.space ||
            key == LogicalKeyboardKey.select ||
            key == LogicalKeyboardKey.enter ||
            key == LogicalKeyboardKey.numpadEnter ||
            key == LogicalKeyboardKey.gameButtonA ||
            key == LogicalKeyboardKey.mediaPlayPause) {
          _togglePlayPause();
          return KeyEventResult.handled;
        }
        if (key == LogicalKeyboardKey.arrowDown) {
          _startHideTimer();
          setState(() {
            _tvFocus = _PlayerTvFocus.playPause;
          });
          return KeyEventResult.handled;
        }
        if (key == LogicalKeyboardKey.arrowUp) {
          _hideTimer?.cancel();
          setState(() {
            _controlsVisible = false;
            _tvFocus = _PlayerTvFocus.none;
          });
          _controlsAnim?.reverse();
          return KeyEventResult.handled;
        }
      }
      return KeyEventResult.handled;
    }

    if (key == LogicalKeyboardKey.keyF) {
      _toggleFullscreen();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.escape) {
      if (_controlsVisible) {
        setState(() => _controlsVisible = false);
        _controlsAnim?.reverse();
        return KeyEventResult.handled;
      } else if (_isFullscreen && _isDesktop) {
        _toggleFullscreen();
        return KeyEventResult.handled;
      }
    }
    if (key == LogicalKeyboardKey.space ||
        key == LogicalKeyboardKey.select ||
        key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter ||
        key == LogicalKeyboardKey.gameButtonA ||
        key == LogicalKeyboardKey.mediaPlayPause) {
      _togglePlayPause();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.mediaPlay) {
      _markUserPlaying();
      _player.play();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.mediaPause) {
      _markUserPaused();
      _player.pause();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowLeft ||
        key == LogicalKeyboardKey.mediaRewind) {
      _seekRelative(-9900);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowRight ||
        key == LogicalKeyboardKey.mediaFastForward) {
      _seekRelative(9900);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowUp ||
        key == LogicalKeyboardKey.arrowDown) {
      if (!_controlsVisible) {
        _showControlsTemporarily();
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  void _onMouseEnter(PointerEvent event) {
    _pointerInPlayer = true;
    if (!_controlsVisible) {
      setState(() => _controlsVisible = true);
      _controlsAnim!.forward();
    }
    _startHideTimer();
    _updateCursor();
  }

  void _onMouseMove(PointerEvent event) {
    _pointerInPlayer = true;
    if (!_controlsVisible) {
      setState(() => _controlsVisible = true);
      _controlsAnim!.forward();
    }
    _startHideTimer();
    _updateCursor();
  }

  void _onMouseExit(PointerEvent event) {
    _pointerInPlayer = false;
    if (!_isDragging && !_showCountdown) {
      _hideTimer?.cancel();
      setState(() => _controlsVisible = false);
      _controlsAnim?.reverse();
    }
    _updateCursor();
  }

  /// Sincroniza la visibilidad del puntero con el estado del reproductor.
  ///
  /// El cursor solo se oculta si hay reproducción activa, los controles están
  /// ocultos y el puntero está sobre el área de video (o en pantalla completa).
  void _updateCursor() {
    if (!_isDesktop) return;
    final shouldHide =
        !_isPipMode &&
        !_controlsVisible &&
        !_isDragging &&
        !_showCountdown &&
        _player.isPlaying.value &&
        (_pointerInPlayer || _isFullscreen);
    if (shouldHide == _cursorHidden) return;
    _cursorHidden = shouldHide;
    if (mounted) setState(() {});
  }

  static Size _lastPipSize = const Size(380, 214);
  Size? _savedWindowSize;
  Offset? _savedWindowPosition;
  bool _savedMaximized = false;
  bool _savedFullscreen = false;
  bool _pipHovered = false;

  Future<void> _enterPip() async {
    if (_isDesktop) {
      try {
        if (!_isPipMode) {
          // Guarda el estado real antes de compactar la ventana. Capturar el
          // tamaño después de des-maximizar devolvía el tamaño restaurado
          // (reducido) al salir del PiP.
          _savedFullscreen =
              _isFullscreen || await windowManager.isFullScreen();
          _savedMaximized = await windowManager.isMaximized();
          _savedWindowSize = await windowManager.getSize();
          _savedWindowPosition = await windowManager.getPosition();

          if (_savedFullscreen) {
            await windowManager.setFullScreen(false);
            _isFullscreen = false;
          }
          if (_savedMaximized) {
            await windowManager.unmaximize();
          }

          await windowManager.setTitleBarStyle(
            TitleBarStyle.hidden,
            windowButtonVisibility: false,
          );
          await windowManager.setAlwaysOnTop(true);
          await windowManager.setAspectRatio(16 / 9);
          await windowManager.setMinimumSize(const Size(280, 158));
          await windowManager.setMaximumSize(const Size(800, 450));
          await windowManager.setMaximizable(false);
          await windowManager.setResizable(true);

          final targetSize =
              (_lastPipSize.width <= 500 && _lastPipSize.height <= 300)
              ? _lastPipSize
              : const Size(380, 214);
          await windowManager.setSize(targetSize);
          await windowManager.setAlignment(Alignment.bottomRight);

          setState(() {
            _isPipMode = true;
            _controlsVisible = false;
          });
        } else {
          await _exitPipDesktop();
        }
      } catch (e) {
        debugPrint('Windows PiP error: $e');
      }
      return;
    }

    try {
      await _pipChannel.invokeMethod('enterPip');
    } catch (e) {
      debugPrint('PiP enter error: $e');
    }
  }

  Future<void> _exitPipDesktop({bool restoreState = true}) async {
    if (!_isDesktop) return;
    final wasInPip = _isPipMode;
    _isPipMode = false;
    try {
      if (wasInPip) {
        try {
          final curSize = await windowManager.getSize();
          if (curSize.width >= 280 && curSize.width <= 700) {
            _lastPipSize = curSize;
          }
        } catch (_) {}
      }
      // Evita desbordamiento en enteros de C++ al redimensionar.
      await windowManager.setMaximumSize(const Size(19200, 10800));
      await windowManager.setMinimumSize(const Size(800, 500));
      await windowManager.setAspectRatio(0);
      await windowManager.setMaximizable(true);
      await windowManager.setResizable(true);
      await windowManager.setAlwaysOnTop(false);
      await windowManager.setTitleBarStyle(
        TitleBarStyle.normal,
        windowButtonVisibility: true,
      );

      if (restoreState && _savedFullscreen) {
        await windowManager.setFullScreen(true);
        await windowManager.setTitleBarStyle(
          TitleBarStyle.hidden,
          windowButtonVisibility: false,
        );
        if (mounted) setState(() => _isFullscreen = true);
      } else {
        final targetW =
            (_savedWindowSize != null && _savedWindowSize!.width >= 900)
            ? _savedWindowSize!.width
            : 1280.0;
        final targetH =
            (_savedWindowSize != null && _savedWindowSize!.height >= 600)
            ? _savedWindowSize!.height
            : 720.0;
        await windowManager.setSize(Size(targetW, targetH));
        if (restoreState && _savedMaximized) {
          // Devuelve la ventana maximizada tal como estaba antes del PiP.
          await windowManager.maximize();
        } else if (_savedWindowPosition != null) {
          await windowManager.setPosition(_savedWindowPosition!);
        } else {
          await windowManager.center();
        }
      }
      _savedMaximized = false;
      _savedFullscreen = false;
    } catch (e) {
      debugPrint('Error exiting Desktop PiP: $e');
    }
    if (mounted) {
      setState(() {
        _controlsVisible = true;
      });
    }
  }

  void _closePlayback() {
    _player.close();
    _positionTimer?.cancel();
    _syncPipState(false);
    _dismissMediaNotification();
    if (_isDesktop) {
      if (_isFullscreen) {
        windowManager.setFullScreen(false);
        windowManager.setTitleBarStyle(
          TitleBarStyle.normal,
          windowButtonVisibility: true,
        );
      }
      if (_isPipMode) {
        _exitPipDesktop(restoreState: false);
      }
    }
    if (mounted) Navigator.maybePop(context);
  }

  void _onStateChanged() {
    final playing = _player.isPlaying.value;
    if (playing) {
      _sourceStarted = true;
      if (_probeOverlayDismissed == false) {
        if (mounted) setState(() => _probeOverlayDismissed = true);
      }
      WakelockPlus.enable();
      _startPositionTimer();
      _startHideTimer();

      if (_pendingSeek > 0 && _pendingSeek != _player.positionMs.value) {
        final target = _pendingSeek;
        _pendingSeek = -1;
        _player.seekTo(target);
      } else if (_pendingSeek == 0) {
        _pendingSeek = -1;
      }

      _stopReconnectIfPlaying();
    } else {
      WakelockPlus.disable();
      _positionTimer?.cancel();
      _stallTicks = 0;
    }
    _syncPipState(playing);
    _updateMediaSession(playing);
    _updateCursor();
    if (mounted) setState(() {});
  }

  void _stopReconnectIfPlaying() {
    if (_reconnecting &&
        (_player.isPlaying.value || _player.positionMs.value > 0)) {
      _reconnecting = false;
      _reconnectAttempts = 0;
      _stallTicks = 0;
      _reconnectTimer?.cancel();
      _reconnectTimer = null;
      _videoErrorShown = false;
      if (mounted) setState(() {});
    }
  }

  void _syncPipState(bool playing) {
    if (!Platform.isAndroid) return;
    try {
      _pipChannel.invokeMethod('updatePipState', playing);
    } catch (_) {}
  }

  void _updateMediaSession(bool playing) {
    if (!Platform.isAndroid) return;
    try {
      final duration = _player.durationMs.value;
      final position = _player.positionMs.value;
      final animeDetail = _animeDetail;
      _mediaChannel.invokeMethod('updateMediaSession', {
        'title': widget.animeTitle,
        'episode': _currentEp,
        'playing': playing,
        'position': position,
        'duration': duration,
        'animeId': animeDetail?.id ?? 0,
      });
      // Diagnóstico visible: si el servicio nativo reporta que no pudo
      // publicar la notificación, mostrarlo (no tragar errores en silencio).
      if (playing && mounted) _checkMediaLogOnce();
    } catch (_) {}
  }

  bool _mediaLogChecked = false;

  Future<void> _checkMediaLogOnce() async {
    if (_mediaLogChecked) return;
    _mediaLogChecked = true;
    await Future<void>.delayed(const Duration(seconds: 2));
    try {
      final log = await _mediaChannel.invokeMethod<String>(
        'getMediaNotificationLog',
      );
      if (mounted && log != null) {
        if (log.contains('FAIL')) {
          _videoErrorShown = true;
          showErrorSheet(
            context,
            log,
            null,
            title: 'Notificación de reproducción',
          );
        }
      }
    } catch (_) {}
  }

  void _dismissMediaNotification() {
    if (!Platform.isAndroid) return;
    try {
      _mediaChannel.invokeMethod('dismissMediaNotification');
    } catch (_) {}
  }

  void _onFinished() {
    final pos = _player.positionMs.value;
    final dur = _player.durationMs.value;
    if (dur > 20000 && pos > 0 && pos < (dur - 15000)) {
      debugPrint(
        'EpisodePage: Ignored premature onFinished at $pos ms / $dur ms',
      );
      // Un EOF prematuro no puede pisar una pausa deliberada del usuario.
      if (!_userPaused) _player.play();
      return;
    }
    if (_player.finishedCount.value > 0 && mounted && !_autoPlayedNext) {
      _autoPlayedNext = true;
      final has =
          _animeDetail != null && _currentEp < _animeDetail!.episodes.length;
      if (has) {
        _startCountdown();
      }
    }
  }

  void _startCountdown() {
    setState(() {
      _showCountdown = true;
      _countdownSeconds = 5;
    });
    _countdownTimer?.cancel();
    _countdownTimer = Timer.periodic(const Duration(seconds: 1), (t) {
      if (!mounted) {
        t.cancel();
        return;
      }
      setState(() => _countdownSeconds--);
      if (_countdownSeconds <= 0) {
        t.cancel();
        setState(() => _showCountdown = false);
        _goNext();
      }
    });
  }

  void _skipCountdown() {
    _countdownTimer?.cancel();
    setState(() => _showCountdown = false);
    _goNext();
  }

  void _cancelCountdown() {
    _countdownTimer?.cancel();
    setState(() => _showCountdown = false);
  }

  bool _videoErrorShown = false;

  /// Errores que dejan el reproductor inservible aunque `isPlaying` siga en
  /// true durante un instante.
  ///
  /// ExoPlayer reporta el fallo y cierra el decoder, pero la bandera de
  /// reproducción tarda un tick en actualizarse. Con el filtro anterior
  /// ("ignorar si isPlaying") el error se descartaba, el player quedaba
  /// muerto y el watchdog solo llamaba a play() sobre un reproductor cerrado:
  /// el episodio se quedaba congelado en la pantalla de play y no continuaba.
  static bool _isFatalPlaybackError(String err) {
    const fatal = [
      'ERROR_CODE_IO_READ_POSITION_OUT_OF_RANGE',
      'ERROR_CODE_IO_FILE_NOT_FOUND',
      'ERROR_CODE_IO_NO_PERMISSION',
      'ERROR_CODE_IO_CLEARTEXT_NOT_PERMITTED',
      'ERROR_CODE_IO_INVALID_HTTP_CONTENT_TYPE',
      'ERROR_CODE_IO_BAD_HTTP_STATUS',
      'ERROR_CODE_PARSING_CONTAINER_MALFORMED',
      'ERROR_CODE_PARSING_MANIFEST_MALFORMED',
      'ERROR_CODE_PARSING_CONTAINER_UNSUPPORTED',
      'ERROR_CODE_PARSING_MANIFEST_UNSUPPORTED',
      'ERROR_CODE_DECODER_INIT_FAILED',
      'ERROR_CODE_DECODER_QUERY_FAILED',
      'ERROR_CODE_DECODING_FAILED',
      'ERROR_CODE_DECODING_FORMAT_UNSUPPORTED',
      'ERROR_CODE_DECODING_FORMAT_EXCEEDS_CAPABILITIES',
    ];
    return fatal.any(err.contains);
  }

  void _onError() {
    final err = _player.error.value;
    if (err != null && err.isNotEmpty) {
      debugPrint('VIDEO ERROR: $err');
      // Solo se ignora un error si el reproductor sigue vivo de verdad.
      // Los errores de E/S y de decodificación cierran el decoder, así que
      // hay que tratarlos siempre aunque isPlaying aún no se haya actualizado.
      if (_player.isPlaying.value && !_isFatalPlaybackError(err)) {
        debugPrint('Ignoring non-fatal error while actively playing: $err');
        return;
      }
      final hadSource = _lastVideoUrl != null && _lastVideoUrl!.isNotEmpty;

      // Con el usuario en pausa no se reabre nada: un error de red mientras
      // está pausado (el stream caduca, se cae el proxy) disparaba failover o
      // reconexión, y ambos hacen open()+play() encima de la pausa. El error
      // se registra y se reintenta cuando el usuario reanude.
      if (_userPaused) {
        debugPrint('Error ignorado durante pausa del usuario: $err');
        return;
      }

      if (hadSource && !_sourceStarted && !_reconnecting) {
        if (_failoverToNextServer()) return;
      }

      if (hadSource && _sourceStarted && !_reconnecting) {
        _startReconnect();
        return;
      }

      if (mounted && !_videoErrorShown) {
        _videoErrorShown = true;
        showErrorSheet(
          context,
          Exception('Error del reproductor de video: $err'),
          null,
          title: 'Error de reproducción',
        );
      }
    }
  }

  bool _failoverToNextServer() {
    if (_activeServer != null) _failedServers.add(_activeServer!);
    final ep = _episode;
    if (ep == null) return false;

    final remaining = ep.embeds
        .where(
          (s) =>
              s.variant == _activeVariant &&
              !_failedServers.contains(s.server) &&
              _isPlayableServer(s),
        )
        .toList();
    if (remaining.isEmpty) return false;

    debugPrint(
      'FAILOVER: $_activeServer falló, re-evaluando servidores restantes',
    );
    _lastPositionMs = 0;
    _pendingSeek = -1;
    _lastVideoUrl = null;
    _lastVideoHeaders = null;
    _sourceStarted = false;
    _videoErrorShown = false;
    unawaited(_autoPlayResolved(ep));
    return true;
  }

  void _startReconnect() {
    if (_reconnecting) return;
    // Nunca reconectar por encima de una pausa explícita del usuario.
    if (_userPaused) return;
    _reconnecting = true;
    _videoErrorShown = false;
    final pos = _player.positionMs.value;
    if (pos > 0) _lastPositionMs = pos;
    if (mounted) setState(() {});

    void doReconnect() {
      if (!mounted || _player.isDisposed) {
        _reconnectTimer?.cancel();
        return;
      }
      // La pausa del usuario manda sobre cualquier recuperación automática.
      // Sin este corte, el timer periódico reabre la fuente y llama a play()
      // encima de una pausa deliberada.
      if (_userPaused) {
        _stopReconnect();
        return;
      }
      if (_player.isPlaying.value) {
        _stopReconnectIfPlaying();
        return;
      }
      final url = _lastVideoUrl;
      if (url == null || url.isEmpty) {
        _reconnectTimer?.cancel();
        _reconnecting = false;
        return;
      }
      debugPrint('Reconnect intent: $url (resume ${_lastPositionMs}ms)');
      try {
        _pendingSeek = _lastPositionMs;
        _player.open(
          url,
          headers: _lastVideoHeaders,
          startPositionMs: _pendingSeek > 0 ? _pendingSeek : null,
        );
        _player.play();
      } catch (e) {
        debugPrint('Reconnect open error: $e');
      }
    }

    // Ejecución inmediata del primer intento de reconexión
    doReconnect();

    _reconnectTimer?.cancel();
    _reconnectTimer = Timer.periodic(
      const Duration(seconds: 6),
      (_) => doReconnect(),
    );
  }

  void _stopReconnect() {
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _reconnecting = false;
    _videoErrorShown = false;
    if (mounted) setState(() {});
  }

  void _startStallWatchdog() {
    _stallWatchdogTimer?.cancel();
    _stallWatchdogTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted || _player.isDisposed) {
        _stallWatchdogTimer?.cancel();
        return;
      }
      // Watchdog activo solo si el video ya cargó su fuente, no estamos en seek
      // o reconexión activa y el usuario no pausó. mpv mantiene buffering=true
      // mientras está pausado, así que sin el chequeo de isPlaying el watchdog
      // reconstruía el stream y reanudaba la reproducción por su cuenta.
      if (_currentVideoType == 'embed') {
        // El embed lo reproduce el WebView: el reproductor nativo está
        // pausado a propósito y no hay nada que vigilar.
        _stallTicks = 0;
        _unintendedPauseTicks = 0;
        return;
      }
      if (_sourceStarted &&
          !_reconnecting &&
          !_isDragging &&
          _player.isPlaying.value) {
        final isLoading = _player.isLoading.value;
        if (isLoading) {
          _stallTicks++;
          if (_stallTicks >= 12) {
            debugPrint(
              'EpisodePage: Stall watchdog detectó estancamiento tras ${_stallTicks}s de buffer.',
            );
            _stallTicks = 0;
            _onStallDetected();
          }
        } else {
          _stallTicks = 0;
        }
        _unintendedPauseTicks = 0;
      } else if (_sourceStarted &&
          !_reconnecting &&
          !_isDragging &&
          !_userPaused &&
          !_player.isPlaying.value &&
          !_player.isLoading.value) {
        // Pausa que el usuario no pidió.
        //
        // El sistema puede pausar la reproducción por su cuenta: pérdida de
        // foco de audio, el televisor suspendiendo la actividad, un cambio de
        // app. Antes esto se quedaba así para siempre porque el watchdog solo
        // miraba el caso "reproduciendo pero con buffer atascado". Se da un
        // margen de 3 s para no pelearse con transiciones normales.
        _unintendedPauseTicks++;
        if (_unintendedPauseTicks >= 3) {
          debugPrint(
            'EpisodePage: pausa no intencionada detectada '
            '(${_unintendedPauseTicks}s). Reanudando.',
          );
          _unintendedPauseTicks = 0;
          // play() no sirve si el decoder se cerró por un error de E/S: hay
          // que reabrir la fuente. Se intenta play() primero porque es
          // barato y suficiente cuando solo se perdió el foco de audio; si
          // tras un margen sigue sin reproducir, se reabre el stream.
          _player.play();
          _scheduleReopenIfStillStalled();
        }
      } else {
        _stallTicks = 0;
        if (_userPaused) _unintendedPauseTicks = 0;
      }
    });
  }

  /// Si tras reanudar el reproductor sigue sin arrancar, reabre la fuente.
  ///
  /// Cubre el caso en que ExoPlayer cerró el decoder por un error de E/S
  /// (por ejemplo ERROR_CODE_IO_READ_POSITION_OUT_OF_RANGE al final de un
  /// segmento): el objeto Player sigue existiendo pero sin fuente, así que
  /// play() no hace nada y el episodio queda congelado.
  void _scheduleReopenIfStillStalled() {
    _reopenCheckTimer?.cancel();
    _reopenCheckTimer = Timer(const Duration(seconds: 4), () {
      if (!mounted || _player.isDisposed || _userPaused) return;
      if (_player.isPlaying.value || _player.isLoading.value) return;
      final url = _lastVideoUrl;
      if (url == null || url.isEmpty) return;
      final pos = _player.positionMs.value;
      if (pos > 0) _lastPositionMs = pos;
      debugPrint(
        'EpisodePage: el reproductor sigue parado tras reanudar. '
        'Reabriendo fuente en ${_lastPositionMs}ms.',
      );
      try {
        _player.open(
          url,
          headers: _lastVideoHeaders,
          startPositionMs: _lastPositionMs > 0 ? _lastPositionMs : null,
        );
        _player.play();
      } catch (e) {
        debugPrint('EpisodePage: reopen error: $e');
      }
    });
  }

  void _onStallDetected() {
    _reconnectAttempts++;
    if (_reconnectAttempts >= 2) {
      debugPrint(
        'EpisodePage: Servidor $_activeServer colapsó 2 veces. Ejecutando failover a siguiente servidor.',
      );
      _reconnectAttempts = 0;
      _stopReconnect();
      if (!_failoverToNextServer()) {
        _startReconnect();
      }
    } else {
      debugPrint(
        'EpisodePage: Intentando reconexión tras stall de stream (intento $_reconnectAttempts)...',
      );
      _startReconnect();
    }
  }

  /// Evalúa un servidor individual midiendo tiempo de respuesta y resolución disponible casi instantáneamente.
  Future<_ServerQualityCandidate?> _probeServer(ServerMirror s) async {
    final sw = Stopwatch()..start();
    try {
      if (s.server.toLowerCase().contains('byse') &&
          !ApiService.isByseCached(s.url)) {
        return null;
      }
      final data = await ApiService.fetchVideoUrl(
        s.url,
      ).timeout(const Duration(milliseconds: 3500));
      final videoUrl = data['url'] as String?;
      final videoType = data['type'] as String? ?? 'mp4';
      if (videoUrl == null || videoUrl.isEmpty || videoType == 'embed') {
        return null;
      }

      final customHeaders = (data['headers'] as Map<String, dynamic>?)?.map(
        (k, v) => MapEntry(k, v.toString()),
      );
      final headers =
          customHeaders ??
          (videoType == 'hls'
              ? <String, String>{
                  'Referer': s.url.contains('zilla')
                      ? s.url
                      : 'https://player.zilla-networks.com/',
                  'Origin': 'https://player.zilla-networks.com',
                  'Sec-Fetch-Dest': 'empty',
                  'Sec-Fetch-Mode': 'cors',
                  'Sec-Fetch-Site': 'same-origin',
                }
              : videoType == 'mp4'
              ? <String, String>{'Referer': 'https://www.mp4upload.com/'}
              : null);

      var effectiveUrl = videoUrl;
      int height = 720;
      int bandwidth = 0;

      if (videoType == 'hls') {
        final q = await ApiService.resolveHighestQualityHls(
          videoUrl,
          headers: headers,
        ).timeout(const Duration(milliseconds: 2500));
        effectiveUrl = q['url'] as String? ?? videoUrl;
        height = q['height'] as int? ?? 720;
        bandwidth = q['bandwidth'] as int? ?? 0;
      } else if (videoType == 'mp4') {
        final lower = '$videoUrl ${s.server}'.toLowerCase();
        final match = RegExp(r'(\d{3,4})p?').firstMatch(lower);
        if (match != null) {
          final parsed = int.tryParse(match.group(1)!) ?? 0;
          if (parsed >= 240 && parsed <= 4320) {
            height = parsed;
          }
        }
      }

      // Verificación rápida de disponibilidad/TTFB con timeout ultracorto (1500ms) sin descargar chunks pesados
      bool reachable = false;
      try {
        final client = HttpClient()
          ..badCertificateCallback = ((_, __, ___) => true)
          ..connectionTimeout = const Duration(milliseconds: 1500);
        final req = await client.getUrl(Uri.parse(effectiveUrl));
        headers?.forEach((k, v) => req.headers.set(k, v));
        req.headers.set('Range', 'bytes=0-0');
        final resp = await req.close().timeout(
          const Duration(milliseconds: 1500),
        );
        reachable = resp.statusCode == 200 || resp.statusCode == 206;
        await resp.drain<void>();
        client.close();
      } catch (_) {
        reachable = true;
      }

      sw.stop();
      if (!reachable) return null;

      return _ServerQualityCandidate(
        server: s,
        videoUrl: effectiveUrl,
        videoType: videoType,
        headers: headers,
        height: height,
        bandwidth: bandwidth,
        responseTimeMs: sw.elapsedMilliseconds,
        measuredMbps: height >= 1080 ? 10.0 : (height >= 720 ? 5.0 : 2.0),
      );
    } catch (_) {
      return null;
    }
  }

  /// Servidores que la app puede reproducir nativamente.
  bool _isPlayableServer(ServerMirror s) {
    final name = s.server.toLowerCase();
    final url = s.url.toLowerCase();
    if (name.contains('hls')) return true;
    if (name.contains('mp4upload')) return true;
    if (name.contains('upnshare') || url.contains('uns.bio')) return true;
    if (name.contains('voe') || url.contains('voe.sx')) return true;
    if (name.contains('byse') ||
        url.contains('byselapuix.com') ||
        url.contains('n1mwq.org')) {
      return true;
    }
    if (url.contains('.m3u8') || url.contains('zilla-networks')) return true;
    if (url.contains('.mp4') || url.contains('mp4upload.com')) return true;
    return false;
  }

  /// Determina el orden de servidores a probar para [variant].
  Future<List<ServerMirror>> _orderedServers(
    EpisodeDetail ep,
    String variant,
  ) async {
    final filtered = ep.embeds
        .where(
          (s) =>
              s.variant == variant &&
              !_failedServers.contains(s.server) &&
              _isPlayableServer(s),
        )
        .toList();
    final upn = filtered
        .where(
          (s) =>
              s.server.toLowerCase().contains('upnshare') ||
              s.url.toLowerCase().contains('uns.bio'),
        )
        .toList();
    final hls = filtered
        .where((s) => s.server.toLowerCase().contains('hls'))
        .toList();
    final voe = filtered
        .where(
          (s) =>
              s.server.toLowerCase().contains('voe') ||
              s.url.toLowerCase().contains('voe.sx'),
        )
        .toList();
    final mp4 = filtered
        .where((s) => s.server.toLowerCase().contains('mp4upload'))
        .toList();
    final byse = filtered
        .where(
          (s) =>
              s.server.toLowerCase().contains('byse') ||
              s.url.toLowerCase().contains('byselapuix.com'),
        )
        .toList();
    final others = filtered
        .where(
          (s) =>
              !hls.contains(s) &&
              !upn.contains(s) &&
              !voe.contains(s) &&
              !mp4.contains(s) &&
              !byse.contains(s),
        )
        .toList();
    final ordered = <ServerMirror>[];
    ordered.addAll(upn);
    ordered.addAll(hls);
    ordered.addAll(voe);
    ordered.addAll(mp4);
    ordered.addAll(byse);
    for (final s in others) {
      if (!ordered.contains(s)) ordered.add(s);
    }
    final seen = <String>{};
    return ordered.where((s) => seen.add('${s.server}:${s.url}')).toList();
  }

  void _onLoading() {
    if (mounted) setState(() {});
  }

  void _onPositionChanged() {
    _stallTicks = 0;
    if (_reconnecting &&
        (_player.isPlaying.value || _player.positionMs.value > 0)) {
      _stopReconnectIfPlaying();
    }
    if (_pendingSeek > 0 && _player.positionMs.value > 0) {
      final target = _pendingSeek;
      _pendingSeek = -1;
      _player.seekTo(target);
    }
    if (mounted) setState(() {});
  }

  void _onDurationChanged() {
    if (_pendingSeek > 0 && _player.durationMs.value > 0) {
      final target = _pendingSeek;
      _pendingSeek = -1;
      _player.seekTo(target);
    }
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    WakelockPlus.disable();
    _hideTimer?.cancel();
    _countdownTimer?.cancel();
    _positionTimer?.cancel();
    _seekResetTimer?.cancel();
    _seekDebounceTimer?.cancel();
    _reconnectTimer?.cancel();
    _stallWatchdogTimer?.cancel();
    _reopenCheckTimer?.cancel();
    _playerFocusNode.dispose();
    _pageContentFocusNode.dispose();
    _prevBtnFocusNode.dispose();
    _nextBtnFocusNode.dispose();
    _controlsAnim?.dispose();
    _seekAnim?.dispose();
    _seekFadeAnim?.dispose();
    _player.isPlaying.removeListener(_onStateChanged);
    _player.finishedCount.removeListener(_onFinished);
    _player.error.removeListener(_onError);
    _player.isLoading.removeListener(_onLoading);
    _player.positionMs.removeListener(_onPositionChanged);
    _player.durationMs.removeListener(_onDurationChanged);
    _player.dispose();
    if (_isDesktop) {
      if (_isFullscreen) {
        windowManager.setFullScreen(false);
        windowManager.setTitleBarStyle(
          TitleBarStyle.normal,
          windowButtonVisibility: true,
        );
      }
      if (_isPipMode) {
        _exitPipDesktop(restoreState: false);
      }
    }
    _syncPipState(false);
    _dismissMediaNotification();
    if (_isFullscreen && !_isDesktop) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    }
    super.dispose();
  }

  Future<void> _load() async {
    if (_animeDetail == null) {
      try {
        final local = await DownloadService.instance.animeDetailFor(
          widget.animeSlug,
        );
        if (local != null) _animeDetail = local;
      } catch (_) {}
    }

    final localPath = await DownloadService.instance.videoPath(
      widget.animeSlug,
      _currentEp,
    );
    if (localPath != null) {
      if (!mounted) return;
      setState(() {
        _offlinePath = localPath;
        _episode = EpisodeDetail(
          id: 0,
          mediaId: (_animeDetail?.id ?? 0),
          number: _currentEp,
          variants: const ['DUB'],
          filler: false,
          embeds: const [],
          downloads: const [],
        );
        _loading = false;
        _autoPlayedNext = false;
      });
      ApiService.addHistory(
        _animeDetail?.id ?? 0,
        widget.animeSlug,
        widget.animeTitle,
        _currentEp,
      );
      try {
        final history = await ApiService.fetchHistory();
        _watchedEpisodes = history
            .where((h) => h.animeSlug == widget.animeSlug)
            .map((h) => h.episodeNumber)
            .toSet();
        _watchedEpisodes.add(_currentEp);
      } catch (_) {}
      unawaited(_player.open(localPath));
      return;
    }

    const maxRetries = 15;
    for (var attempt = 0; attempt < maxRetries && mounted; attempt++) {
      try {
        final ep = await ApiService.fetchEpisodeDetail(
          widget.animeSlug,
          _currentEp,
        );
        AnimeDetail? detail = _animeDetail;
        if (detail == null) {
          try {
            detail = await ApiService.fetchAnimeDetail(widget.animeSlug);
          } catch (_) {}
        }
        if (mounted) {
          setState(() {
            _episode = ep;
            _animeDetail = detail;
            _loading = false;
            _autoPlayedNext = false;
            _activeVariant = ep.variants.contains('DUB')
                ? 'DUB'
                : (ep.variants.isNotEmpty ? ep.variants.first : 'DUB');
          });
        }
        ApiService.addHistory(
          detail?.id ?? 0,
          widget.animeSlug,
          detail?.title ?? widget.animeTitle,
          ep.number,
        );
        try {
          final history = await ApiService.fetchHistory();
          _watchedEpisodes = history
              .where((h) => h.animeSlug == widget.animeSlug)
              .map((h) => h.episodeNumber)
              .toSet();
          _watchedEpisodes.add(ep.number);
        } catch (_) {}
        _autoPlay();
        return;
      } catch (e, st) {
        debugPrint('EPISODE LOAD RETRY: $e');
        if (attempt == 0 && mounted && !isConnectivityError(e)) {
          showErrorSheet(context, e, st, slug: widget.animeSlug);
        }
        await Future.delayed(const Duration(seconds: 3));
      }
    }
    if (mounted) {
      setState(() {
        _loading = false;
      });
    }
  }

  void _autoPlay() {
    final ep = _episode;
    if (ep == null) return;
    _failedServers.clear();
    unawaited(_autoPlayResolved(ep));
  }

  Future<void> _autoPlayResolved(EpisodeDetail ep) async {
    final ordered = await _orderedServers(ep, _activeVariant);
    if (ordered.isEmpty) return;

    if (mounted) {
      setState(() {
        _probing = true;
        _probeSpeeds.clear();
        _probeChosen = null;
        _probeOverlayDismissed = false;
        for (final s in ordered) {
          _probeSpeeds[s.server] = double.nan;
        }
      });
    }

    final valid = <_ServerQualityCandidate>[];
    final completer = Completer<void>();

    final futures = ordered.map((s) async {
      final r = await _probeServer(s);
      if (mounted) {
        setState(() {
          _probeSpeeds[s.server] = r?.measuredMbps ?? 0.0;
        });
      }
      if (r != null) {
        valid.add(r);
        // Si encontramos un servidor de 1080p y respuesta rápida (<1.5s), no necesitamos esperar a los demás
        if (r.height >= 1080 && !completer.isCompleted) {
          completer.complete();
        }
      }
      return r;
    }).toList();

    // Espera al primer 1080p o al término de los probes rápidos (tope 2.2s)
    await Future.any([
      Future.wait(futures),
      completer.future,
    ]).timeout(const Duration(milliseconds: 2200), onTimeout: () => null);

    if (valid.isNotEmpty) {
      valid.sort((a, b) {
        // 1. Mayor resolución (1080p > 720p > otros)
        if (a.height != b.height) {
          return b.height.compareTo(a.height);
        }
        // 2. Menor latencia TTFB
        return a.responseTimeMs.compareTo(b.responseTimeMs);
      });

      final best = valid.first;
      debugPrint(
        'BEST SERVER PROBED: ${best.server.server} (${best.height}p, ${best.bandwidth}bps, ${best.responseTimeMs}ms)',
      );
      if (mounted) {
        setState(() {
          _probeChosen = best.server.server;
          _probing = false;
        });
      }
      await _playCandidateDirect(best);
      return;
    }

    if (mounted) {
      setState(() {
        _probing = false;
      });
    }
    if (ordered.isNotEmpty) {
      await _playServer(ordered.first);
    }
  }

  Future<void> _playCandidateDirect(_ServerQualityCandidate candidate) async {
    if (mounted) {
      setState(() {
        _activeServer = candidate.server.server;
        _currentVideoType = candidate.videoType;
        _autoPlayedNext = false;
      });
    }
    _videoErrorShown = false;
    _sourceStarted = false;

    try {
      final videoUrl = candidate.videoUrl;
      final videoType = candidate.videoType;
      final headers = candidate.headers;

      debugPrint(
        'PLAYING DIRECT: $videoUrl (type=$videoType, height=${candidate.height}p, bw=${candidate.bandwidth})',
      );

      if (_lastPositionMs > 0) {
        _pendingSeek = _lastPositionMs;
      } else {
        _pendingSeek = 0;
      }

      _lastVideoUrl = videoUrl;
      _lastVideoHeaders = headers;

      _stopReconnect();

      if (videoType == 'mp4') {
        if (mounted) setState(() => _prewarming = true);
        try {
          await ApiService.prewarmVideo(
            videoUrl,
            headers: headers,
          ).timeout(const Duration(seconds: 32), onTimeout: () => false);
        } finally {
          if (mounted) setState(() => _prewarming = false);
        }
      }

      var streamUrl = videoUrl;
      if (HlsProxy.instance.isRunning &&
          !videoUrl.startsWith('http://127.0.0.1')) {
        if (videoType == 'hls') {
          streamUrl = HlsProxy.instance.proxyM3U8(
            videoUrl,
            referer: headers?['Referer'],
          );
        } else if (videoType == 'mp4') {
          streamUrl = HlsProxy.instance.proxyVideo(
            videoUrl,
            referer: headers?['Referer'],
          );
        }
      }

      await _player.open(
        streamUrl,
        headers: headers,
        startPositionMs: _pendingSeek > 0 ? _pendingSeek : null,
      );
    } catch (e, st) {
      debugPrint('PLAY CANDIDATE ERROR: $e');
      if (mounted) {
        showErrorSheet(context, e, st, title: 'Error de reproducción');
      }
    }
  }

  Future<void> _playServer(ServerMirror server) async {
    // Abrir un servidor es una acción explícita del usuario (o de un failover
    // que él provocó): la intención de pausa ya no aplica.
    _markUserPlaying();
    if (mounted) {
      setState(() {
        _activeServer = server.server;
        _probeChosen = server.server;
        _probeOverlayDismissed = false;
        _autoPlayedNext = false;
      });
    }
    _videoErrorShown = false; // permitir mostrar un nuevo error
    _sourceStarted = false; // nuevo source: aún no ha reproducido

    while (mounted) {
      try {
        debugPrint('PLAY SERVER: ${server.server} → ${server.url}');
        final data = await ApiService.fetchVideoUrl(server.url);
        final videoUrl = data['url'] as String?;
        final videoType = data['type'] as String? ?? 'mp4';

        if (videoUrl == null || videoUrl.isEmpty) {
          await Future.delayed(const Duration(seconds: 3));
          continue;
        }

        debugPrint('PLAYING: $videoUrl (type=$videoType)');
        if (videoType == 'embed') {
          // El embed se reproduce en el WebView, no en el reproductor nativo.
          // Se marca pausa para que el watchdog no intente reanudar un
          // reproductor que ya no es el que muestra el video.
          _markUserPaused();
          _player.pause();
          _stopReconnect();
          if (mounted) {
            setState(() {
              _currentVideoType = 'embed';
              _lastVideoUrl = videoUrl;
              _sourceStarted = true;
              _probing = false;
              _probeOverlayDismissed = true;
            });
          }
          return;
        }

        if (mounted) {
          setState(() {
            _currentVideoType = videoType;
          });
        }
        final customHeaders = (data['headers'] as Map<String, dynamic>?)?.map(
          (k, v) => MapEntry(k, v.toString()),
        );

        final headers =
            customHeaders ??
            (videoType == 'hls'
                ? <String, String>{
                    'Referer': 'https://player.zilla-networks.com/',
                  }
                : videoType == 'mp4'
                ? <String, String>{'Referer': 'https://www.mp4upload.com/'}
                : null);

        var effectiveUrl = videoUrl;
        if (videoType == 'hls') {
          final q = await ApiService.resolveHighestQualityHls(
            videoUrl,
            headers: headers,
          );
          effectiveUrl = q['url'] as String? ?? videoUrl;
        }

        if (_lastPositionMs > 0) {
          _pendingSeek = _lastPositionMs;
        } else {
          _pendingSeek = 0;
        }

        _lastVideoUrl = effectiveUrl;
        _lastVideoHeaders = headers;

        _stopReconnect();

        if (videoType == 'mp4') {
          if (mounted) setState(() => _prewarming = true);
          try {
            await ApiService.prewarmVideo(
              videoUrl,
              headers: headers,
            ).timeout(const Duration(seconds: 32), onTimeout: () => false);
          } finally {
            if (mounted) setState(() => _prewarming = false);
          }
        }

        var streamUrl = effectiveUrl;
        if (HlsProxy.instance.isRunning &&
            !effectiveUrl.startsWith('http://127.0.0.1')) {
          if (videoType == 'hls') {
            streamUrl = HlsProxy.instance.proxyM3U8(
              effectiveUrl,
              referer: headers?['Referer'],
            );
          } else if (videoType == 'mp4') {
            streamUrl = HlsProxy.instance.proxyVideo(
              effectiveUrl,
              referer: headers?['Referer'],
            );
          }
        }

        await _player.open(
          streamUrl,
          headers: headers,
          startPositionMs: _pendingSeek > 0 ? _pendingSeek : null,
        );
        return;
      } catch (e, st) {
        debugPrint('PLAY RETRY: $e');
        if (mounted) {
          showErrorSheet(context, e, st, title: 'Error de reproducción');
        }
        return;
      }
    }
  }

  // In-place episode switch — no Navigator, no widget rebuild, fullscreen persists
  void _switchEpisode(int newEp) async {
    final detail = _animeDetail;
    if (detail == null) return;
    if (widget.offlineLibrary &&
        !DownloadService.instance.isDownloaded(widget.animeSlug, newEp)) {
      return;
    }
    if (!detail.episodes.any((e) => e.number == newEp)) return;
    if (newEp == _currentEp) return;

    // Cambiar de episodio es una acción explícita: el nuevo capítulo debe
    // arrancar aunque el anterior estuviera pausado.
    _markUserPlaying();
    try {
      await _player.pause();
    } catch (_) {}

    if (mounted) {
      setState(() {
        _currentEp = newEp;
        _loading = true;
        _offlinePath = null;
        _showCountdown = false;
        _autoPlayedNext = false;
        _probeChosen = null;
        _probing = false;
        _probeOverlayDismissed = false;
        _sourceStarted = false;
        _currentVideoType = null;
      });
    }
    _countdownTimer?.cancel();
    _reconnectTimer?.cancel();
    _reconnecting = false;
    _pendingSeek = 0;
    _lastPositionMs = 0;
    _lastVideoUrl = null;
    _lastVideoHeaders = null;
    _failedServers.clear();
    _probeSpeeds.clear();
    await _player.close();
    if (mounted) {
      _load();
    }
  }

  void _goNext() => _switchEpisode(_currentEp + 1);
  void _goPrev() => _switchEpisode(_currentEp - 1);

  void _toggleFullscreen() async {
    if (_isDesktop && _isPipMode) {
      await _exitPipDesktop(restoreState: false);
    }
    final nextFullscreen = !_isFullscreen;
    if (_isDesktop) {
      try {
        if (nextFullscreen) {
          await windowManager.setTitleBarStyle(
            TitleBarStyle.hidden,
            windowButtonVisibility: false,
          );
          await windowManager.setFullScreen(true);
        } else {
          await windowManager.setFullScreen(false);
          await windowManager.setTitleBarStyle(
            TitleBarStyle.normal,
            windowButtonVisibility: true,
          );
        }
      } catch (e) {
        debugPrint('Windows fullscreen error: $e');
      }
    } else {
      if (nextFullscreen) {
        SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      } else {
        SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
      }
    }
    if (mounted) {
      setState(() => _isFullscreen = nextFullscreen);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading && _episode == null) {
      return const Scaffold(
        backgroundColor: AppColors.bg,
        body: Center(
          child: CircularProgressIndicator(color: AppColors.primary),
        ),
      );
    }
    final ep = _episode;
    if (ep == null) {
      return Scaffold(
        appBar: AppBar(),
        body: const Center(child: Text('Error cargando episodio')),
      );
    }

    final filteredEmbeds = ep.embeds
        .where((s) => s.variant == _activeVariant && _isPlayableServer(s))
        .toList();
    final anime = _animeDetail;
    final screenWidth = MediaQuery.of(context).size.width;
    final isWide = screenWidth > 900;

    final scaffold = Scaffold(
      backgroundColor: AppColors.bg,
      appBar: (_isFullscreen || _isPipMode)
          ? null
          : AppBar(
              backgroundColor: AppColors.bg,
              leading: Container(
                margin: const EdgeInsets.all(6),
                decoration:
                    (TvService.isTvMode &&
                        _tvFocus == _PlayerTvFocus.backButton)
                    ? BoxDecoration(
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: AppColors.primaryBright,
                          width: 2.5,
                        ),
                        boxShadow: [
                          BoxShadow(
                            color: AppColors.primary.withValues(alpha: 0.55),
                            blurRadius: 14,
                            spreadRadius: 2,
                          ),
                        ],
                      )
                    : null,
                child: IconButton(
                  icon: const Icon(Icons.arrow_back, color: Colors.white),
                  onPressed: _closePlayback,
                ),
              ),
              title: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    widget.animeTitle,
                    style: const TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                      color: AppColors.text,
                    ),
                  ),
                  Text(
                    'Episodio ${ep.number}',
                    style: const TextStyle(
                      fontSize: 12,
                      color: AppColors.textMuted,
                    ),
                  ),
                ],
              ),
            ),
      body: _isPipMode
          ? _buildVideoPlayer()
          : _isFullscreen
          ? SizedBox.expand(child: _buildVideoPlayer())
          : isWide
          ? _buildWideLayout(ep, filteredEmbeds, anime)
          : _buildNarrowLayout(ep, filteredEmbeds, anime),
    );

    final wrapped = PopScope(
      canPop: !_controlsVisible,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _controlsVisible) {
          setState(() => _controlsVisible = false);
          _controlsAnim?.reverse();
          return;
        }
        if (didPop) {
          _player.close();
          _syncPipState(false);
          _dismissMediaNotification();
          if (_isDesktop && _isFullscreen) {
            windowManager.setFullScreen(false);
            windowManager.setTitleBarStyle(
              TitleBarStyle.normal,
              windowButtonVisibility: true,
            );
          }
        }
      },
      child: scaffold,
    );

    return Focus(
      focusNode: _playerFocusNode,
      autofocus: true,
      onKeyEvent: _handleKeyEvent,
      child: wrapped,
    );
  }

  Widget _buildWideLayout(
    EpisodeDetail ep,
    List<ServerMirror> filteredEmbeds,
    AnimeDetail? anime,
  ) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          flex: 3,
          child: Column(
            children: [
              AspectRatio(aspectRatio: 16 / 9, child: _buildVideoPlayer()),
              _buildNavButtons(ep),
              _buildVariantAndServers(ep, filteredEmbeds),
            ],
          ),
        ),
        Expanded(
          flex: 2,
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: _buildInfoSection(ep, anime),
          ),
        ),
      ],
    );
  }

  Widget _buildNarrowLayout(
    EpisodeDetail ep,
    List<ServerMirror> filteredEmbeds,
    AnimeDetail? anime,
  ) {
    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          AspectRatio(aspectRatio: 16 / 9, child: _buildVideoPlayer()),
          _buildNavButtons(ep),
          _buildVariantAndServers(ep, filteredEmbeds),
          Padding(
            padding: const EdgeInsets.all(16),
            child: _buildInfoSection(ep, anime),
          ),
        ],
      ),
    );
  }

  void _toggleControls() {
    setState(() => _controlsVisible = !_controlsVisible);
    if (_controlsVisible) {
      _controlsAnim!.forward();
      _startHideTimer();
    } else {
      _hideTimer?.cancel();
      _controlsAnim!.reverse();
    }
    _updateCursor();
  }

  void _startPositionTimer() {
    _positionTimer?.cancel();
    var lastMediaSync = DateTime.now();
    _positionTimer = Timer.periodic(const Duration(milliseconds: 250), (_) {
      if (!mounted) return;
      if (_player.isPlaying.value) {
        _lastPositionMs = _player.positionMs.value;
      }
      final now = DateTime.now();
      if (now.difference(lastMediaSync).inMilliseconds >= 1000) {
        lastMediaSync = now;
        _updateMediaSession(_player.isPlaying.value);
      }
      if (_dragValue != null && !_isDragging) {
        final pos = _player.positionMs.value;
        if ((pos - _dragValue!).abs() < 1500) {
          _dragValue = null;
        }
      }
      _updateCursor();
      if (!_controlsVisible &&
          !_isDragging &&
          !_showCountdown &&
          _seekAccumulatorMs == 0 &&
          !_seekAnimating) {
        return;
      }
      setState(() {});
    });
  }

  void _showControlsTemporarily() {
    if (!_controlsVisible) {
      setState(() => _controlsVisible = true);
      _controlsAnim!.forward();
    }
    _startHideTimer();
    _updateCursor();
  }

  void _startHideTimer() {
    _hideTimer?.cancel();
    _hideTimer = Timer(Duration(seconds: TvService.isTvMode ? 4 : 3), () {
      if (mounted &&
          !_isDragging &&
          !_showCountdown &&
          _player.isPlaying.value) {
        setState(() {
          _controlsVisible = false;
          _tvFocus = _PlayerTvFocus.none;
        });
        _controlsAnim?.reverse();
        _updateCursor();
      }
    });
  }

  void _togglePlayPause() {
    final ps = _player.isPlaying.value;
    // Cualquier pausa o reanudación desde aquí es intención explícita del
    // usuario, así que el watchdog no debe deshacerla.
    if (ps) {
      _markUserPaused();
      _player.pause();
      if (!_isPipMode) {
        setState(() {
          _controlsVisible = true;
          if (TvService.isTvMode) {
            _tvFocus = _PlayerTvFocus.playPause;
          }
        });
        _controlsAnim!.forward();
      }
      _hideTimer?.cancel();
    } else {
      _markUserPlaying();
      _player.play();
      // Si el decoder murió mientras estaba pausado (error de E/S, stream
      // caducado), play() no arranca nada. El watchdog ya no cubre este caso
      // porque la pausa era intencionada, así que se arma la comprobación de
      // reapertura para que el episodio no quede congelado tras reanudar.
      _scheduleReopenIfStillStalled();
      if (!_isPipMode) {
        if (TvService.isTvMode) {
          _tvFocus = _PlayerTvFocus.none;
        }
        _startHideTimer();
      }
    }
    _updateCursor();
  }

  void _seekRelative(int deltaMs) {
    final now = DateTime.now();
    final dur = _player.durationMs.value;

    if (_lastSeekTapTime != null &&
        now.difference(_lastSeekTapTime!) < _seekAccumulationWindow) {
      _seekAccumulatorMs += deltaMs;
    } else {
      _seekBasePosition = _player.positionMs.value;
      _seekAccumulatorMs = deltaMs;
    }
    _lastSeekTapTime = now;

    final target = (_seekBasePosition + _seekAccumulatorMs).clamp(0, dur);
    _targetSeekPositionMs = target;
    _dragValue = target.toDouble();

    _seekDelta = _seekAccumulatorMs.toDouble();
    _seekAnimating = true;
    setState(() {});

    _seekFadeAnim!.forward(from: 0);

    _seekDebounceTimer?.cancel();
    _seekDebounceTimer = Timer(const Duration(milliseconds: 320), () {
      if (!mounted) return;
      final finalTarget = _targetSeekPositionMs;
      _targetSeekPositionMs = null;
      if (finalTarget != null) {
        _player.seekTo(finalTarget);
      }
    });

    _seekResetTimer?.cancel();
    _seekResetTimer = Timer(const Duration(milliseconds: 900), () {
      if (!mounted) return;
      _seekFadeAnim!.reverse().then((_) {
        if (mounted) {
          setState(() {
            _seekAnimating = false;
            _seekDelta = null;
            _dragValue = null;
          });
        }
      });
    });

    _showControlsTemporarily();
  }

  Widget _buildProbeOverlay() {
    final chosen = _probeChosen;
    final anyStarted = _probeSpeeds.isNotEmpty;
    final isTv = TvService.isTvMode;

    final content = Container(
      color: AppColors.bgDeep.withValues(alpha: isTv ? 0.95 : 0.65),
      alignment: Alignment.center,
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
      child: AnimatedSwitcher(
        duration: const Duration(milliseconds: 380),
        transitionBuilder: (child, anim) => FadeTransition(
          opacity: anim,
          child: ScaleTransition(
            scale: Tween<double>(begin: 0.96, end: 1.0).animate(
              CurvedAnimation(parent: anim, curve: Curves.easeOutCubic),
            ),
            child: child,
          ),
        ),
        child: chosen != null
            ? _ProbeChosenCard(
                key: ValueKey('chosen_$chosen'),
                server: chosen,
                prewarming: _prewarming,
              )
            : _ProbeScanPanel(
                key: const ValueKey('scan'),
                speeds: _probeSpeeds,
                started: anyStarted,
              ),
      ),
    );

    return ClipRect(
      child: isTv
          ? content
          : RepaintBoundary(
              child: BackdropFilter(
                filter: ImageFilter.blur(sigmaX: 14, sigmaY: 14),
                child: content,
              ),
            ),
    );
  }

  Widget _buildVideoPlayer() {
    final isPlaying = _player.isPlaying.value;
    final isEmbed = _currentVideoType == 'embed';
    final playerWidget = Stack(
      alignment: Alignment.center,
      children: [
        if (isEmbed && _lastVideoUrl != null)
          WebviewPlayer(url: _lastVideoUrl!, referer: 'https://animeav1.com/')
        else
          _player.buildView(fit: _isPipMode ? BoxFit.cover : BoxFit.contain),

        if (!_probeOverlayDismissed &&
            (_probing ||
                _probeChosen != null ||
                !_sourceStarted ||
                _prewarming ||
                _loading))
          _buildProbeOverlay(),

        if (!_isPipMode && !isEmbed) ...[
          if (_sourceStarted && _reconnecting && !isPlaying)
            const CircularProgressIndicator(
              color: AppColors.text,
              strokeWidth: 2.5,
            ),

          if (_reconnecting && !isPlaying)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 26, vertical: 22),
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  colors: [AppColors.surface, AppColors.outline],
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                ),
                borderRadius: BorderRadius.circular(20),
                border: Border.all(
                  color: AppColors.primaryDeep.withValues(alpha: 0.55),
                ),
                boxShadow: [
                  BoxShadow(
                    color: AppColors.primary.withValues(alpha: 0.3),
                    blurRadius: 28,
                    spreadRadius: 2,
                  ),
                ],
              ),
              child: const Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  CircularProgressIndicator(
                    color: AppColors.primary,
                    strokeWidth: 2.5,
                  ),
                  SizedBox(height: 14),
                  Text(
                    'Reconectando…',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  SizedBox(height: 4),
                  Text(
                    'Conexión perdida, restaurando reproducción',
                    style: TextStyle(color: Colors.white70, fontSize: 12),
                  ),
                ],
              ),
            ),

          if (!isPlaying && !_player.isLoading.value && _sourceStarted)
            GestureDetector(
              onTap: _togglePlayPause,
              child: Container(
                width: 56,
                height: 56,
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.5),
                  shape: BoxShape.circle,
                ),
                child: const Icon(
                  Icons.play_arrow_rounded,
                  color: Colors.white,
                  size: 36,
                ),
              ),
            ),

          if (_seekAnimating && _seekDelta != null)
            Positioned(
              top: 0,
              bottom: 0,
              right: _seekDelta! > 0 ? 24 : null,
              left: _seekDelta! < 0 ? 24 : null,
              child: FadeTransition(
                opacity: _seekFadeAnim!,
                child: Center(
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 18,
                      vertical: 12,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.75),
                      borderRadius: BorderRadius.circular(24),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          _seekDelta! < 0
                              ? Icons.replay_10_rounded
                              : Icons.forward_10_rounded,
                          color: Colors.white,
                          size: 28,
                        ),
                        const SizedBox(width: 8),
                        Text(
                          '${_seekDelta! > 0 ? '+' : ''}${_formatSeekDelta(_seekDelta!)}',
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 18,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),

          if (_showCountdown)
            Container(
              color: Colors.black.withValues(alpha: 0.85),
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      'Siguiente episodio en',
                      style: TextStyle(
                        color: Colors.white.withValues(alpha: 0.7),
                        fontSize: 14,
                      ),
                    ),
                    const SizedBox(height: 8),
                    SizedBox(
                      width: 80,
                      height: 80,
                      child: Stack(
                        alignment: Alignment.center,
                        children: [
                          SizedBox(
                            width: 80,
                            height: 80,
                            child: CircularProgressIndicator(
                              value: _countdownSeconds / 5,
                              strokeWidth: 3,
                              color: AppColors.primary,
                              backgroundColor: Colors.white24,
                            ),
                          ),
                          Text(
                            '$_countdownSeconds',
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 32,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 12),
                    Text(
                      'Episodio ${_currentEp + 1}',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 20),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        GestureDetector(
                          onTap: _cancelCountdown,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 24,
                              vertical: 10,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.white12,
                              borderRadius: BorderRadius.circular(20),
                            ),
                            child: const Text(
                              'Cancelar',
                              style: TextStyle(
                                color: Colors.white70,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 16),
                        GestureDetector(
                          onTap: _skipCountdown,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 24,
                              vertical: 10,
                            ),
                            decoration: BoxDecoration(
                              color: AppColors.primary,
                              borderRadius: BorderRadius.circular(20),
                            ),
                            child: const Text(
                              'Saltar',
                              style: TextStyle(
                                color: Colors.white,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),

          Positioned.fill(
            child: IgnorePointer(
              ignoring: _showCountdown,
              child: Row(
                children: [
                  Expanded(
                    flex: 33,
                    child: GestureDetector(
                      behavior: HitTestBehavior.translucent,
                      onTap: _showCountdown ? null : _toggleControls,
                      onDoubleTap: _showCountdown
                          ? null
                          : () => _seekRelative(-9900),
                      child: Container(color: Colors.transparent),
                    ),
                  ),
                  Expanded(
                    flex: 34,
                    child: GestureDetector(
                      behavior: HitTestBehavior.translucent,
                      onTap: _showCountdown ? null : _togglePlayPause,
                      onDoubleTap: _showCountdown ? null : _togglePlayPause,
                      child: Container(color: Colors.transparent),
                    ),
                  ),
                  Expanded(
                    flex: 33,
                    child: GestureDetector(
                      behavior: HitTestBehavior.translucent,
                      onTap: _showCountdown ? null : _toggleControls,
                      onDoubleTap: _showCountdown
                          ? null
                          : () => _seekRelative(9900),
                      child: Container(color: Colors.transparent),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ], // end if (!_isPipMode)

        if (_isPipMode && _isDesktop)
          Positioned.fill(
            child: DragToResizeArea(
              resizeEdgeSize: 8,
              child: MouseRegion(
                onEnter: (_) => setState(() => _pipHovered = true),
                onExit: (_) => setState(() => _pipHovered = false),
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onPanStart: (_) => windowManager.startDragging(),
                  onDoubleTap: _exitPipDesktop,
                  child: AnimatedOpacity(
                    opacity: _pipHovered ? 1.0 : 0.0,
                    duration: const Duration(milliseconds: 150),
                    child: Container(
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.55),
                      ),
                      child: Stack(
                        children: [
                          Positioned(
                            top: 4,
                            right: 4,
                            child: IconButton(
                              icon: const Icon(
                                Icons.open_in_full_rounded,
                                color: Colors.white,
                                size: 20,
                              ),
                              tooltip: 'Restaurar ventana',
                              onPressed: _exitPipDesktop,
                            ),
                          ),
                          Center(
                            child: IconButton(
                              iconSize: 44,
                              icon: Icon(
                                _player.isPlaying.value
                                    ? Icons.pause_circle_filled_rounded
                                    : Icons.play_circle_fill_rounded,
                                color: AppColors.primaryBright,
                              ),
                              onPressed: _togglePlayPause,
                            ),
                          ),
                          Positioned(
                            bottom: 0,
                            left: 0,
                            right: 0,
                            child: ValueListenableBuilder<int>(
                              valueListenable: _player.positionMs,
                              builder: (context, pos, _) {
                                final dur = _player.durationMs.value;
                                final progress = dur > 0
                                    ? (pos / dur).clamp(0.0, 1.0)
                                    : 0.0;
                                return LinearProgressIndicator(
                                  value: progress,
                                  backgroundColor: Colors.white24,
                                  valueColor:
                                      const AlwaysStoppedAnimation<Color>(
                                        AppColors.primary,
                                      ),
                                  minHeight: 3,
                                );
                              },
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),

        if (!_isPipMode && !isEmbed)
          IgnorePointer(
            ignoring: !_controlsVisible,
            child: FadeTransition(
              opacity: _controlsAnim!,
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final dur = _player.durationMs.value;
                  final pos = _player.positionMs.value;
                  final dv = _dragValue != null
                      ? _dragValue!
                      : pos.clamp(0, dur).toDouble();
                  final frac = dur > 0 ? (dv / dur).clamp(0.0, 1.0) : 0.0;
                  final sliderWidth = constraints.maxWidth - 32;
                  final thumbX = 16 + (frac * sliderWidth);
                  final bubbleLeft = thumbX.clamp(
                    30.0,
                    constraints.maxWidth - 30.0,
                  );
                  return Stack(
                    clipBehavior: Clip.none,
                    children: [
                      if (_isDragging && _dragValue != null)
                        Positioned(
                          bottom: 110,
                          left: bubbleLeft - 28,
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 5,
                                ),
                                decoration: BoxDecoration(
                                  color: Colors.black.withValues(alpha: 0.9),
                                  borderRadius: BorderRadius.circular(6),
                                  boxShadow: [
                                    BoxShadow(
                                      color: Colors.black45,
                                      blurRadius: 4,
                                    ),
                                  ],
                                ),
                                child: Text(
                                  _formatTime(dv.toInt()),
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 14,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                              CustomPaint(
                                size: const Size(12, 6),
                                painter: _BubbleArrowPainter(),
                              ),
                            ],
                          ),
                        ),
                      Positioned(
                        left: 0,
                        right: 0,
                        bottom: 0,
                        child: Container(
                          padding: const EdgeInsets.fromLTRB(10, 0, 10, 4),
                          decoration: BoxDecoration(
                            gradient: LinearGradient(
                              begin: Alignment.topCenter,
                              end: Alignment.bottomCenter,
                              colors: [
                                Colors.transparent,
                                Colors.black.withValues(alpha: 0.85),
                              ],
                            ),
                          ),
                          child: SafeArea(
                            top: false,
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (dur > 0)
                                  SizedBox(
                                    height: 60,
                                    child: LayoutBuilder(
                                      builder: (context, constraints) {
                                        final trackW = constraints.maxWidth;
                                        final trackH = 4.0;
                                        final topY =
                                            (constraints.maxHeight - trackH) /
                                            2;
                                        final frac = dur > 0
                                            ? (dv / dur).clamp(0.0, 1.0)
                                            : 0.0;

                                        return GestureDetector(
                                          behavior: HitTestBehavior.opaque,
                                          onTapDown: (details) {
                                            final effectiveW = (trackW - 20)
                                                .clamp(1.0, double.infinity);
                                            final x =
                                                (details.localPosition.dx - 10)
                                                    .clamp(0.0, effectiveW);
                                            final target =
                                                ((x / effectiveW) * dur)
                                                    .clamp(0.0, dur.toDouble())
                                                    .toInt();
                                            _isDragging = false;
                                            _dragValue = target.toDouble();
                                            _player.seekTo(target);
                                            _lastPositionMs = target;
                                            setState(() {});
                                            _startHideTimer();
                                          },
                                          onHorizontalDragStart: (details) {
                                            _isDragging = true;
                                            _hideTimer?.cancel();
                                            final effectiveW = (trackW - 20)
                                                .clamp(1.0, double.infinity);
                                            final x =
                                                (details.localPosition.dx - 10)
                                                    .clamp(0.0, effectiveW);
                                            final val = ((x / effectiveW) * dur)
                                                .clamp(0.0, dur.toDouble());
                                            setState(() {
                                              _dragValue = val;
                                            });
                                          },
                                          onHorizontalDragUpdate: (details) {
                                            final effectiveW = (trackW - 20)
                                                .clamp(1.0, double.infinity);
                                            final x =
                                                (details.localPosition.dx - 10)
                                                    .clamp(0.0, effectiveW);
                                            final val = ((x / effectiveW) * dur)
                                                .clamp(0.0, dur.toDouble());
                                            setState(() {
                                              _dragValue = val;
                                            });
                                          },
                                          onHorizontalDragEnd: (details) {
                                            if (_dragValue != null) {
                                              final target = _dragValue!
                                                  .toInt()
                                                  .clamp(0, dur);
                                              _player.seekTo(target);
                                              _lastPositionMs = target;
                                            }
                                            _isDragging = false;
                                            _dragValue = null;
                                            setState(() {});
                                            _startHideTimer();
                                          },
                                          onHorizontalDragCancel: () {
                                            _isDragging = false;
                                            _dragValue = null;
                                            setState(() {});
                                            _startHideTimer();
                                          },
                                          child: Padding(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 10,
                                            ),
                                            child: Stack(
                                              fit: StackFit.expand,
                                              children: [
                                                Positioned(
                                                  top: topY,
                                                  left: 0,
                                                  right: 0,
                                                  child: Container(
                                                    height: trackH,
                                                    decoration: BoxDecoration(
                                                      color: Colors.white24,
                                                      borderRadius:
                                                          BorderRadius.circular(
                                                            2,
                                                          ),
                                                    ),
                                                  ),
                                                ),
                                                Positioned(
                                                  top: topY,
                                                  left: 0,
                                                  width:
                                                      (trackW - 20).clamp(
                                                        0.0,
                                                        double.infinity,
                                                      ) *
                                                      frac,
                                                  child: Container(
                                                    height: trackH,
                                                    decoration: BoxDecoration(
                                                      color: AppColors.primary,
                                                      borderRadius:
                                                          BorderRadius.circular(
                                                            2,
                                                          ),
                                                    ),
                                                  ),
                                                ),
                                                Positioned(
                                                  left:
                                                      ((trackW - 20).clamp(
                                                            0.0,
                                                            double.infinity,
                                                          ) *
                                                          frac) -
                                                      7,
                                                  top: topY - 5,
                                                  child: Container(
                                                    width: 14,
                                                    height: 14,
                                                    decoration:
                                                        const BoxDecoration(
                                                          color:
                                                              AppColors.primary,
                                                          shape:
                                                              BoxShape.circle,
                                                          boxShadow: [
                                                            BoxShadow(
                                                              color: Colors
                                                                  .black45,
                                                              blurRadius: 4,
                                                            ),
                                                          ],
                                                        ),
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                        );
                                      },
                                    ),
                                  ),
                                Padding(
                                  padding: const EdgeInsets.only(bottom: 2),
                                  child: Row(
                                    children: [
                                      GestureDetector(
                                        onTap: _togglePlayPause,
                                        child: Container(
                                          padding: const EdgeInsets.all(4),
                                          decoration: BoxDecoration(
                                            shape: BoxShape.circle,
                                            color:
                                                (TvService.isTvMode &&
                                                    _tvFocus ==
                                                        _PlayerTvFocus
                                                            .playPause)
                                                ? AppColors.primary.withValues(
                                                    alpha: 0.35,
                                                  )
                                                : Colors.transparent,
                                            border:
                                                (TvService.isTvMode &&
                                                    _tvFocus ==
                                                        _PlayerTvFocus
                                                            .playPause)
                                                ? Border.all(
                                                    color:
                                                        AppColors.primaryBright,
                                                    width: 2,
                                                  )
                                                : null,
                                          ),
                                          child: Icon(
                                            isPlaying
                                                ? Icons.pause_rounded
                                                : Icons.play_arrow_rounded,
                                            color:
                                                (TvService.isTvMode &&
                                                    _tvFocus ==
                                                        _PlayerTvFocus
                                                            .playPause)
                                                ? AppColors.primaryBright
                                                : Colors.white,
                                            size: 26,
                                          ),
                                        ),
                                      ),
                                      const SizedBox(width: 10),
                                      Text(
                                        '${_formatTime(pos)} / ${_formatTime(dur)}',
                                        style: const TextStyle(
                                          color: Colors.white70,
                                          fontSize: 12,
                                        ),
                                      ),
                                      const Spacer(),
                                      if (!TvService.isTvMode) ...[
                                        GestureDetector(
                                          onTap: _enterPip,
                                          child: Container(
                                            padding: const EdgeInsets.all(4),
                                            child: const Icon(
                                              Icons
                                                  .picture_in_picture_alt_rounded,
                                              color: Colors.white70,
                                              size: 20,
                                            ),
                                          ),
                                        ),
                                        const SizedBox(width: 12),
                                      ],
                                      GestureDetector(
                                        onTap: _toggleFullscreen,
                                        child: Container(
                                          padding: const EdgeInsets.all(4),
                                          decoration: BoxDecoration(
                                            borderRadius: BorderRadius.circular(
                                              6,
                                            ),
                                            color:
                                                (TvService.isTvMode &&
                                                    _tvFocus ==
                                                        _PlayerTvFocus
                                                            .fullscreen)
                                                ? AppColors.primary.withValues(
                                                    alpha: 0.35,
                                                  )
                                                : Colors.transparent,
                                            border:
                                                (TvService.isTvMode &&
                                                    _tvFocus ==
                                                        _PlayerTvFocus
                                                            .fullscreen)
                                                ? Border.all(
                                                    color:
                                                        AppColors.primaryBright,
                                                    width: 2,
                                                  )
                                                : null,
                                          ),
                                          child: Icon(
                                            _isFullscreen
                                                ? Icons.fullscreen_exit_rounded
                                                : Icons.fullscreen_rounded,
                                            color:
                                                (TvService.isTvMode &&
                                                    _tvFocus ==
                                                        _PlayerTvFocus
                                                            .fullscreen)
                                                ? AppColors.primaryBright
                                                : Colors.white,
                                            size: 22,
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
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
      ],
    );

    if (_isDesktop) {
      return MouseRegion(
        onEnter: _onMouseEnter,
        onHover: _onMouseMove,
        onExit: _onMouseExit,
        cursor: _cursorHidden ? SystemMouseCursors.none : MouseCursor.defer,
        child: playerWidget,
      );
    }
    return playerWidget;
  }

  static String _formatSeekDelta(num deltaMs) {
    final taps = (deltaMs.abs() / 9900).round(); // exact tap count
    final displaySeconds = taps * 10; // each tap = 10s visually
    if (displaySeconds < 60) return '${displaySeconds}s';
    final m = displaySeconds ~/ 60;
    final s = displaySeconds % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  static String _formatTime(int ms) {
    final d = Duration(milliseconds: ms);
    final h = d.inHours > 0 ? '${d.inHours}:' : '';
    final m = (d.inMinutes % 60).toString().padLeft(2, '0');
    final s = (d.inSeconds % 60).toString().padLeft(2, '0');
    return '$h$m:$s';
  }

  Widget _buildNavButtons(EpisodeDetail ep) {
    final hasPrev = ep.number > 1;
    final hasNext =
        _animeDetail != null && ep.number < _animeDetail!.episodes.length;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: Row(
        children: [
          Expanded(
            child: TvFocusable(
              focusNode: hasPrev ? _pageContentFocusNode : null,
              onTap: hasPrev ? _goPrev : null,
              borderRadius: BorderRadius.circular(10),
              child: SizedBox(
                height: 44,
                width: double.infinity,
                child: ElevatedButton.icon(
                  focusNode: _prevBtnFocusNode,
                  onPressed: hasPrev ? _goPrev : null,
                  icon: const Icon(Icons.skip_previous_rounded, size: 20),
                  label: const Text(
                    'Anterior',
                    style: TextStyle(fontWeight: FontWeight.w600),
                  ),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: hasPrev
                        ? AppColors.surfaceHigh
                        : AppColors.surface,
                    foregroundColor: hasPrev
                        ? AppColors.primaryBright
                        : AppColors.textDisabled,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                    side: BorderSide(
                      color: hasPrev
                          ? AppColors.surfaceHighest
                          : AppColors.outline,
                    ),
                    elevation: 0,
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: TvFocusable(
              focusNode: !hasPrev ? _pageContentFocusNode : null,
              onTap: hasNext ? _goNext : null,
              borderRadius: BorderRadius.circular(10),
              child: SizedBox(
                height: 44,
                width: double.infinity,
                child: ElevatedButton.icon(
                  focusNode: _nextBtnFocusNode,
                  onPressed: hasNext ? _goNext : null,
                  icon: const Icon(Icons.skip_next_rounded, size: 20),
                  label: const Text(
                    'Siguiente',
                    style: TextStyle(fontWeight: FontWeight.w600),
                  ),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: hasNext
                        ? AppColors.surfaceHigh
                        : AppColors.surface,
                    foregroundColor: hasNext
                        ? AppColors.primaryBright
                        : AppColors.textDisabled,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                    side: BorderSide(
                      color: hasNext
                          ? AppColors.surfaceHighest
                          : AppColors.outline,
                    ),
                    elevation: 0,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildVariantAndServers(
    EpisodeDetail ep,
    List<ServerMirror> filteredEmbeds,
  ) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          if (ep.variants.length > 1) ...[
            const Icon(Icons.language, color: AppColors.textMuted, size: 18),
            ...ep.variants.map((v) {
              final isActive = v == _activeVariant;
              final label = v == 'DUB' ? 'Doblaje' : 'Subtitulado';
              return ChoiceChip(
                label: Text(label),
                selected: isActive,
                onSelected: (_) {
                  setState(() => _activeVariant = v);
                  _autoPlay();
                },
                selectedColor: AppColors.primary,
                backgroundColor: AppColors.surface,
                labelStyle: TextStyle(
                  color: isActive ? Colors.white : AppColors.textSecondary,
                  fontWeight: FontWeight.w600,
                  fontSize: 13,
                ),
                side: const BorderSide(color: AppColors.outline),
              );
            }),
          ],
        ],
      ),
    );
  }

  Widget _buildInfoSection(EpisodeDetail ep, AnimeDetail? anime) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        GestureDetector(
          onTap: _closePlayback,
          child: Text(
            widget.animeTitle,
            style: const TextStyle(
              fontSize: 18,
              fontWeight: FontWeight.w900,
              color: AppColors.text,
            ),
          ),
        ),
        const SizedBox(height: 4),
        Text(
          'Episodio ${ep.number}',
          style: const TextStyle(fontSize: 14, color: AppColors.textMuted),
        ),
        if (anime != null) ...[
          const SizedBox(height: 10),
          Wrap(
            spacing: 6,
            runSpacing: 4,
            children: [
              _chip(anime.category, AppColors.primary),
              if (anime.status.isNotEmpty && anime.status != 'unknown')
                _chip(
                  anime.status,
                  anime.status.contains('Finalizado')
                      ? AppColors.success
                      : AppColors.warning,
                ),
              ...anime.genres.map((g) => _chip(g.name, AppColors.info)),
            ],
          ),
        ],
        if (anime != null && anime.synopsis.isNotEmpty) ...[
          const SizedBox(height: 14),
          Text(
            anime.synopsis,
            style: const TextStyle(
              fontSize: 14,
              color: AppColors.textSecondary,
              height: 1.5,
            ),
          ),
        ],
        if (anime != null && anime.episodes.isNotEmpty) ...[
          const SizedBox(height: 20),
          Row(
            children: [
              const Expanded(
                child: Text(
                  'Episodios',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                    color: AppColors.text,
                  ),
                ),
              ),
              ValueListenableBuilder<Map<String, double>>(
                valueListenable: DownloadService.instance.progress,
                builder: (context, progress, _) {
                  final dl = DownloadService.instance;
                  final n = ep.number;
                  final slug = widget.animeSlug;
                  final isDownloaded = dl.isDownloaded(slug, n);
                  final isQueued = dl.isQueued(slug, n);

                  if (_animeDetail == null) {
                    return const SizedBox.shrink();
                  }

                  if (isDownloaded || isQueued) {
                    return Icon(
                      isDownloaded
                          ? Icons.check_circle_rounded
                          : Icons.downloading_rounded,
                      size: 20,
                      color: isDownloaded
                          ? AppColors.success
                          : AppColors.warning,
                    );
                  }

                  return TvFocusable(
                    onTap: () => DownloadSheet.show(
                      context,
                      _animeDetail!,
                      preselected: {n},
                    ),
                    borderRadius: BorderRadius.circular(8),
                    child: OutlinedButton.icon(
                      onPressed: () => DownloadSheet.show(
                        context,
                        _animeDetail!,
                        preselected: {n},
                      ),
                      icon: const Icon(Icons.download_rounded, size: 17),
                      label: const Text('Descargar'),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: AppColors.primaryBright,
                        side: const BorderSide(color: AppColors.outlineStrong),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 6,
                        ),
                        minimumSize: const Size(0, 34),
                      ),
                    ),
                  );
                },
              ),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: anime.episodes
                .where(
                  (e) =>
                      !widget.offlineLibrary ||
                      DownloadService.instance.isDownloaded(
                        widget.animeSlug,
                        e.number,
                      ),
                )
                .map((e) {
                  final isCurrent = e.number == ep.number;
                  final isWatched =
                      _watchedEpisodes.contains(e.number) && !isCurrent;
                  final isDownloaded = DownloadService.instance.isDownloaded(
                    widget.animeSlug,
                    e.number,
                  );
                  return TvFocusable(
                    onTap: () {
                      if (!isCurrent) _switchEpisode(e.number);
                    },
                    borderRadius: BorderRadius.circular(8),
                    child: Container(
                      width: 44,
                      height: 44,
                      decoration: BoxDecoration(
                        color: isCurrent
                            ? AppColors.primary
                            : AppColors.surface,
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(
                          color: isCurrent
                              ? AppColors.primary
                              : isDownloaded
                              ? AppColors.success
                              : isWatched
                              ? AppColors.primary
                              : AppColors.outline,
                          width: isWatched || isDownloaded ? 2 : 1,
                        ),
                      ),
                      child: Stack(
                        alignment: Alignment.center,
                        children: [
                          Text(
                            '${e.number}',
                            style: TextStyle(
                              fontWeight: FontWeight.w700,
                              color: isCurrent ? Colors.white : AppColors.text,
                            ),
                          ),
                          if (isWatched)
                            Positioned(
                              top: 2,
                              right: 2,
                              child: Container(
                                width: 6,
                                height: 6,
                                decoration: const BoxDecoration(
                                  color: AppColors.primary,
                                  shape: BoxShape.circle,
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  );
                })
                .toList(),
          ),
        ],
        const SizedBox(height: 80),
      ],
    );
  }

  static Widget _chip(String text, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w600,
          color: color,
        ),
      ),
    );
  }
}

class _BubbleArrowPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = Colors.black.withValues(alpha: 0.85)
      ..style = PaintingStyle.fill;
    final path = Path()
      ..moveTo(0, 0)
      ..lineTo(size.width, 0)
      ..lineTo(size.width / 2, size.height)
      ..close();
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

class _GlassCard extends StatelessWidget {
  final Widget child;
  final EdgeInsetsGeometry? padding;
  final double borderRadius;
  final Color? borderColor;
  final List<Color>? gradientColors;

  const _GlassCard({
    required this.child,
    this.padding,
    this.borderRadius = 10,
    this.borderColor,
    this.gradientColors,
  });

  @override
  Widget build(BuildContext context) {
    final container = Container(
      padding: padding,
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors:
              gradientColors ??
              [
                AppColors.surfaceHigh.withValues(
                  alpha: TvService.isTvMode ? 0.95 : 0.85,
                ),
                AppColors.surface.withValues(
                  alpha: TvService.isTvMode ? 0.98 : 0.90,
                ),
              ],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
        borderRadius: BorderRadius.circular(borderRadius),
        border: Border.all(
          color: borderColor ?? AppColors.primary.withValues(alpha: 0.22),
          width: 1.0,
        ),
      ),
      child: child,
    );

    if (TvService.isTvMode) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(borderRadius),
        child: container,
      );
    }

    return ClipRRect(
      borderRadius: BorderRadius.circular(borderRadius),
      child: RepaintBoundary(
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 12, sigmaY: 12),
          child: container,
        ),
      ),
    );
  }
}

class _ProbeScanPanel extends StatefulWidget {
  final Map<String, double> speeds;
  final bool started;
  const _ProbeScanPanel({
    super.key,
    required this.speeds,
    required this.started,
  });

  @override
  State<_ProbeScanPanel> createState() => _ProbeScanPanelState();
}

class _ProbeScanPanelState extends State<_ProbeScanPanel> {
  @override
  Widget build(BuildContext context) {
    final entries = widget.speeds.entries.toList();
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 340),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          _GlassCard(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            borderRadius: 10,
            borderColor: AppColors.primary.withValues(alpha: 0.30),
            gradientColors: [
              AppColors.surfaceHighest.withValues(alpha: 0.88),
              AppColors.surface.withValues(alpha: 0.92),
            ],
            child: Row(
              children: [
                Container(
                  width: 3.5,
                  height: 28,
                  decoration: BoxDecoration(
                    color: AppColors.primary,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                const SizedBox(width: 11),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Text(
                        'Seleccionando servidor',
                        style: TextStyle(
                          color: AppColors.text,
                          fontSize: 13.5,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 0.2,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        widget.started
                            ? 'Midiendo velocidad en tiempo real…'
                            : 'Buscando las mejores fuentes…',
                        style: const TextStyle(
                          color: AppColors.primary,
                          fontSize: 11.5,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),
          for (final e in entries)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: _serverGlassTile(e.key, e.value),
            ),
        ],
      ),
    );
  }

  Widget _serverGlassTile(String name, double mbps) {
    final isEmbed = name.toLowerCase().contains('byse');
    final probing = mbps.isNaN;
    final ok = !probing && mbps >= 2.5;
    final meh = !probing && mbps > 0.0 && mbps < 2.5;
    final label = name.length > 24 ? '${name.substring(0, 24)}…' : name;

    final accent = probing
        ? AppColors.primaryBright
        : isEmbed
        ? AppColors.primaryBright
        : ok
        ? AppColors.success
        : meh
        ? AppColors.warning
        : AppColors.danger;

    return _GlassCard(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      borderRadius: 10,
      borderColor: accent.withValues(alpha: 0.22),
      gradientColors: [
        AppColors.surfaceHigh.withValues(alpha: 0.80),
        AppColors.surface.withValues(alpha: 0.88),
      ],
      child: Row(
        children: [
          Container(
            width: 6,
            height: 6,
            decoration: BoxDecoration(
              color: accent,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              label,
              style: const TextStyle(
                color: AppColors.text,
                fontSize: 13,
                fontWeight: FontWeight.w600,
                letterSpacing: 0.1,
              ),
            ),
          ),
          const SizedBox(width: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            decoration: BoxDecoration(
              color: accent.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(6),
              border: Border.all(
                color: accent.withValues(alpha: 0.28),
                width: 0.8,
              ),
            ),
            child: Text(
              probing
                  ? 'Midiendo…'
                  : isEmbed
                  ? 'Web embed'
                  : '${mbps.toStringAsFixed(1)} Mbps',
              style: TextStyle(
                color: accent,
                fontSize: 11,
                fontWeight: FontWeight.w600,
                letterSpacing: 0.1,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ProbeChosenCard extends StatefulWidget {
  final String server;
  final bool prewarming;
  const _ProbeChosenCard({
    super.key,
    required this.server,
    this.prewarming = false,
  });

  @override
  State<_ProbeChosenCard> createState() => _ProbeChosenCardState();
}

class _ProbeChosenCardState extends State<_ProbeChosenCard>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1000),
  )..repeat(reverse: true);

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final statusColor = widget.prewarming
        ? AppColors.primaryBright
        : AppColors.success;
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 340),
      child: _GlassCard(
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 16),
        borderRadius: 12,
        borderColor: AppColors.primary.withValues(alpha: 0.32),
        gradientColors: [
          AppColors.outline.withValues(alpha: 0.90),
          AppColors.surface.withValues(alpha: 0.94),
        ],
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: AppColors.primary.withValues(alpha: 0.16),
                borderRadius: BorderRadius.circular(6),
                border: Border.all(
                  color: AppColors.primary.withValues(alpha: 0.30),
                  width: 0.8,
                ),
              ),
              child: Text(
                widget.prewarming
                    ? 'OPTIMIZANDO FUENTE'
                    : 'SERVIDOR SELECCIONADO',
                style: const TextStyle(
                  color: AppColors.primaryBright,
                  fontSize: 10.5,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 0.6,
                ),
              ),
            ),
            const SizedBox(height: 12),
            Text(
              widget.server,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: AppColors.text,
                fontSize: 17,
                fontWeight: FontWeight.w800,
                letterSpacing: 0.2,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              widget.prewarming
                  ? 'Preparando transmisión fluida…'
                  : 'Conectando con el servidor…',
              style: const TextStyle(
                color: AppColors.primary,
                fontSize: 12,
                fontWeight: FontWeight.w500,
              ),
            ),
            if (widget.prewarming) ...[
              const SizedBox(height: 12),
              ClipRRect(
                borderRadius: BorderRadius.circular(2),
                child: const SizedBox(
                  height: 3,
                  child: LinearProgressIndicator(
                    color: AppColors.primary,
                    backgroundColor: AppColors.surfaceHighest,
                  ),
                ),
              ),
            ],
            const SizedBox(height: 14),
            FadeTransition(
              opacity: Tween(begin: 0.6, end: 1.0).animate(_pulse),
              child: Row(
                children: [
                  Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      color: statusColor,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    widget.prewarming
                        ? 'Cargando datos iniciales…'
                        : 'Iniciando reproducción…',
                    style: const TextStyle(
                      color: AppColors.textSecondary,
                      fontSize: 11.5,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
