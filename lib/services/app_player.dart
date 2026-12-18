import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart' as mk;
import 'package:media_kit_video/media_kit_video.dart' as mkv;
import 'package:video_view/video_view.dart' as vv;
import 'fsr_service.dart';
import 'memory_telemetry.dart';

bool get isDesktopPlatform =>
    !kIsWeb && (Platform.isWindows || Platform.isLinux || Platform.isMacOS);

/// Unified media player abstraction for AniMaple.
/// Uses media_kit (libmpv) on Windows/Desktop and video_view (ExoPlayer) on Android.
abstract class AppPlayer {
  ValueListenable<bool> get isPlaying;
  ValueListenable<bool> get isLoading;
  ValueListenable<int> get positionMs;
  ValueListenable<int> get durationMs;
  ValueListenable<String?> get error;
  ValueListenable<int> get finishedCount;

  bool get isDisposed;

  Future<void> open(
    String url, {
    Map<String, String>? headers,
    int? startPositionMs,
  });
  Future<void> play();
  Future<void> pause();
  Future<void> seekTo(int positionMs);
  Future<void> close();
  void dispose();
  Future<void> setFsrEnabled(bool enabled);

  Widget buildView({BoxFit fit = BoxFit.contain});

  /// Purga proactivamente cualquier resto de caché de reproducción en disco.
  static Future<void> clearPlaybackCacheGlobal() async {
    if (isDesktopPlatform) {
      MediaKitAppPlayer._cleanDiskCache();
    } else {
      await VideoViewAppPlayer.clearPlaybackCache();
    }
  }

  /// Cierra de forma ordenada cualquier instancia de reproductor activa para liberar recursos.
  static void disposeGlobal() {
    if (isDesktopPlatform && MediaKitAppPlayer._instance != null) {
      try {
        MediaKitAppPlayer._instance!.dispose();
      } catch (_) {}
    }
  }

  factory AppPlayer.create() {
    if (isDesktopPlatform) {
      final player = MediaKitAppPlayer.instance;
      player._reset();
      return player;
    } else {
      return VideoViewAppPlayer();
    }
  }
}

/// Windows / Desktop implementation using media_kit (libmpv).
class MediaKitAppPlayer implements AppPlayer {
  static MediaKitAppPlayer? _instance;

  /// Ruta de decodificacion por hardware preferida segun plataforma.
  ///
  /// Medido con mpv 0.42 sobre un HLS de prueba, mismo stream y mismo vo=gpu:
  ///   auto-safe -> 853 MB RSS
  ///   vaapi     -> 617 MB RSS
  /// La diferencia viene de que auto-safe puede acabar en una ruta que
  /// mantiene copias adicionales de las superficies decodificadas.
  static String get _preferredHwdec {
    // Linux: 'auto-safe' y NO 'vaapi'. Forzar vaapi producia video negro:
    // la decodificacion funcionaba (VIDEO_PARAMS reportaba 1920x1080 con
    // pixelformat=vaapi) pero las superficies VAAPI no se podian muestrear
    // desde el contexto GLES que impone opengl-es=yes, asi que el texture
    // quedaba en negro. auto-safe deja que mpv elija una ruta con interop
    // valida (vaapi-copy o vdpau) y el video se ve.
    if (Platform.isLinux) return 'auto-safe';
    if (Platform.isWindows) return 'd3d11va';
    if (Platform.isMacOS) return 'videotoolbox';
    return 'auto-safe';
  }

  static MediaKitAppPlayer get instance {
    _instance ??= MediaKitAppPlayer._();
    return _instance!;
  }

  late final mk.Player _player;
  late final mkv.VideoController _videoController;

  final ValueNotifier<bool> _isPlaying = ValueNotifier<bool>(false);
  final ValueNotifier<bool> _isLoading = ValueNotifier<bool>(true);
  final ValueNotifier<int> _positionMs = ValueNotifier<int>(0);
  final ValueNotifier<int> _durationMs = ValueNotifier<int>(0);
  final ValueNotifier<String?> _error = ValueNotifier<String?>(null);
  final ValueNotifier<int> _finishedCount = ValueNotifier<int>(0);

  final List<StreamSubscription> _subscriptions = [];
  bool _disposed = false;
  DateTime? _lastSeekTime;
  Timer? _memoryTimer;

  /// Última orden explícita del usuario fue pausar.
  ///
  /// Los guardas de EOF prematuro de este nivel llaman a play() para
  /// recuperarse de un `completed` espurio. Si el usuario pausó, esa
  /// recuperación reanudaría la reproducción por su cuenta, así que se
  /// consulta esta bandera antes de reanudar.
  bool _userPaused = false;

  static File? _logFile;
  static final List<String> _logBuffer = <String>[];
  static Timer? _logFlushTimer;
  static const int _maxLogBytes = 8 * 1024 * 1024;

  /// Registra una linea en player.log.
  ///
  /// La escritura es diferida: se acumula en memoria y se vuelca cada 2 s en
  /// una sola operacion asincrona. Antes cada linea hacia un
  /// writeAsStringSync(flush: true), lo que bloqueaba el hilo de UI y podia
  /// hacer crecer el log sin limite (se observaron 150 MB y 1.5 M de lineas).
  static void _log(String msg) {
    try {
      _logBuffer.add('[${DateTime.now().toIso8601String()}] $msg');
      // Tope de seguridad: si el buffer crece demasiado sin volcar, descarta
      // lo mas antiguo en lugar de acumular sin control.
      if (_logBuffer.length > 5000) {
        _logBuffer.removeRange(0, _logBuffer.length - 5000);
      }
      _logFlushTimer ??= Timer(const Duration(seconds: 2), _flushLog);
    } catch (_) {}
  }

  static void _flushLog() {
    _logFlushTimer = null;
    if (_logBuffer.isEmpty) return;
    final lines = _logBuffer.join('\n');
    _logBuffer.clear();
    try {
      final f = _resolveLogFile();
      if (f == null) return;
      f.parent.createSync(recursive: true);
      // Rotacion: si el log supera el tope, se descarta y empieza de cero.
      if (f.existsSync() && f.lengthSync() > _maxLogBytes) {
        f.writeAsStringSync('', flush: false);
      }
      f.writeAsString('$lines\n', mode: FileMode.append, flush: false);
    } catch (_) {}
  }

  static File? _resolveLogFile() {
    if (_logFile != null) return _logFile;
    try {
      final String dir;
      if (Platform.isWindows) {
        final base =
            Platform.environment['LOCALAPPDATA'] ?? Directory.systemTemp.path;
        dir = '$base${Platform.pathSeparator}AniMaple';
      } else {
        final home = Platform.environment['HOME'] ?? '';
        dir = '$home/.local/share/com.mapleprojects.animaple';
      }
      _logFile = File('$dir${Platform.pathSeparator}player.log');
      return _logFile;
    } catch (_) {
      return null;
    }
  }

  MediaKitAppPlayer._() {
    _log('Initializing MediaKitAppPlayer');
    // Carga diferida: libmpv se abre la primera vez que se necesita, no en el
    // arranque de la aplicación.
    mk.MediaKit.ensureInitialized();
    _player = mk.Player(
      configuration: const mk.PlayerConfiguration(
        title: 'AniMaple',
        // media_kit aplica bufferSize a demuxer-max-bytes Y a
        // demuxer-max-back-bytes, asi que el coste real es el doble. Con 64 MB
        // eran hasta 128 MB de buffers de demuxer por instancia. 16 MB deja
        // 32 MB en total, suficiente para streaming sin cortes.
        bufferSize: 16 * 1024 * 1024,
        logLevel: mk.MPVLogLevel.warn,
      ),
    );
    _videoController = mkv.VideoController(
      _player,
      configuration: mkv.VideoControllerConfiguration(
        enableHardwareAcceleration: true,
        // 'auto-safe' deja que mpv elija el hwdec y en la practica acaba
        // usando rutas que duplican superficies (medido: 853 MB RSS frente a
        // 617 MB con vaapi explicito en el mismo stream). Forzamos la ruta
        // concreta por plataforma para evitar el consumo extra.
        hwdec: _preferredHwdec,
      ),
    );

    // Diagnóstico de consumo: muestreo por fase en player.log.
    MemoryTelemetry.instance.start();
    _memoryTimer = Timer.periodic(const Duration(seconds: 60), (_) {
      if (_disposed) return;
      final rss = ProcessInfo.currentRss ~/ (1024 * 1024);
      _log('[MEMORY] rss=${rss}MB');
    });

    _subscriptions.add(
      _player.stream.log.listen((event) {
        if (event.level == 'warn' || event.level == 'error') {
          _log('[MPV][${event.prefix}][${event.level}] ${event.text}');
        }
      }),
    );

    _subscriptions.add(
      _player.stream.videoParams.listen((params) {
        _log(
          '[VIDEO_PARAMS] w=${params.w} h=${params.h} dw=${params.dw} dh=${params.dh} aspect=${params.aspect} pixelformat=${params.pixelformat}',
        );
      }),
    );

    _subscriptions.add(
      _player.stream.width.listen((w) {
        _log('[VIDEO_WIDTH] $w');
      }),
    );

    _subscriptions.add(
      _player.stream.height.listen((h) {
        _log('[VIDEO_HEIGHT] $h');
      }),
    );

    _subscriptions.add(
      _player.stream.playing.listen((playing) {
        _log('[PLAYING] $playing');
        if (!_disposed) _isPlaying.value = playing;
      }),
    );

    _subscriptions.add(
      _player.stream.buffering.listen((buffering) {
        _log('[BUFFERING] $buffering');
        if (!_disposed) _isLoading.value = buffering;
      }),
    );

    _subscriptions.add(
      _player.stream.position.listen((pos) {
        if (_disposed) return;
        final ms = pos.inMilliseconds;
        // Durante un seek activo, mpv emite transitoriamente position = 0 mientras
        // vacía los buffers del decodificador. Ignoramos 0 transitorio si acabamos de hacer seek.
        if (ms == 0 &&
            _lastSeekTime != null &&
            DateTime.now().difference(_lastSeekTime!) <
                const Duration(milliseconds: 1200)) {
          return;
        }
        _positionMs.value = ms;
      }),
    );

    _subscriptions.add(
      _player.stream.duration.listen((dur) {
        _log('[DURATION] ${dur.inMilliseconds} ms');
        if (!_disposed) _durationMs.value = dur.inMilliseconds;
      }),
    );

    _subscriptions.add(
      _player.stream.completed.listen((completed) {
        _log('[COMPLETED] $completed');
        if (!_disposed && completed) {
          final dur = _durationMs.value;
          final pos = _positionMs.value;
          if (_lastSeekTime != null &&
              DateTime.now().difference(_lastSeekTime!) <
                  const Duration(seconds: 4)) {
            debugPrint('MediaKit: completed ignorado inmediatamente tras seek');
            if (!_userPaused) _player.play();
            return;
          }
          if (dur > 20000 && pos < (dur - 15000)) {
            debugPrint(
              'MediaKit: spurious completed/eof ignored at $pos ms / $dur ms',
            );
            if (!_userPaused) _player.play();
            return;
          }
          _finishedCount.value = _finishedCount.value + 1;
        }
      }),
    );

    _subscriptions.add(
      _player.stream.error.listen((err) {
        _log('[MPV_ERROR] $err');
        if (!_disposed && err.isNotEmpty) {
          _error.value = err;
        }
      }),
    );
  }

  void _reset() {
    _disposed = false;
    _userPaused = false;
    _isPlaying.value = false;
    _isLoading.value = true;
    _positionMs.value = 0;
    _durationMs.value = 0;
    _error.value = null;
    _finishedCount.value = 0;
    _lastSeekTime = null;
  }

  static const String _defaultUserAgent =
      'Mozilla/5.0 (Linux; Android 14; Pixel 7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Mobile Safari/537.36';

  @override
  ValueListenable<bool> get isPlaying => _isPlaying;

  @override
  ValueListenable<bool> get isLoading => _isLoading;

  @override
  ValueListenable<int> get positionMs => _positionMs;

  @override
  ValueListenable<int> get durationMs => _durationMs;

  @override
  ValueListenable<String?> get error => _error;

  @override
  ValueListenable<int> get finishedCount => _finishedCount;

  @override
  bool get isDisposed => _disposed;

  @override
  Future<void> open(
    String url, {
    Map<String, String>? headers,
    int? startPositionMs,
  }) async {
    _disposed = false;
    _error.value = null;
    _isLoading.value = true;

    final referer =
        headers?['Referer'] ??
        (url.contains('zilla')
            ? 'https://player.zilla-networks.com/'
            : (url.contains('mp4upload') ? 'https://www.mp4upload.com/' : ''));

    final effectiveHeaders = <String, String>{
      'Sec-Fetch-Dest': 'empty',
      'Sec-Fetch-Mode': 'cors',
      'Sec-Fetch-Site': 'same-origin',
      'Accept': '*/*',
      'Accept-Language': 'es-EC,es-419;q=0.9,es;q=0.8',
      'User-Agent': _defaultUserAgent,
      if (referer.isNotEmpty) 'Referer': referer,
      if (referer.isNotEmpty)
        'Origin': referer.endsWith('/')
            ? referer.substring(0, referer.length - 1)
            : referer,
      ...?headers,
    };

    final ua = effectiveHeaders['User-Agent']!;
    final ref = effectiveHeaders['Referer'] ?? '';

    try {
      final platform = _player.platform;
      if (platform != null) {
        await (platform as dynamic).setProperty('user-agent', ua);
        if (ref.isNotEmpty) {
          await (platform as dynamic).setProperty('referrer', ref);
        }
        await (platform as dynamic).setProperty('force-seekable', 'yes');
        if (Platform.isLinux) {
          // Antes se forzaba hwdec=no aqui, lo que anulaba el hardware
          // decoding configurado en VideoController y encarecia la
          // decodificacion en CPU. Se mantiene la ruta explicita.
          await (platform as dynamic).setProperty('hwdec', _preferredHwdec);
          await (platform as dynamic).setProperty('opengl-es', 'yes');
        }
        await (platform as dynamic).setProperty('cache', 'yes');
        await (platform as dynamic).setProperty('cache-pause', 'no');
        await (platform as dynamic).setProperty('cache-pause-initial', 'no');
        await (platform as dynamic).setProperty(
          'demuxer-seekable-cache',
          'auto',
        );
        await (platform as dynamic).setProperty('keep-open', 'yes');
        await (platform as dynamic).setProperty('hr-seek', 'default');
        await (platform as dynamic).setProperty('hr-seek-framedrop', 'yes');
        await (platform as dynamic).setProperty('network-timeout', '30');

        // Caché acotado en todas las plataformas: 30 s de lectura y 32 MB en
        // RAM. Evita que un stream de alto bitrate retenga cientos de MB.
        await (platform as dynamic).setProperty('cache-secs', '30');
        await (platform as dynamic).setProperty('demuxer-readahead-secs', '30');
        await (platform as dynamic).setProperty(
          'demuxer-max-bytes',
          '33554432',
        );
        await (platform as dynamic).setProperty(
          'demuxer-max-back-bytes',
          '16777216',
        );
        // media_kit activa cache-on-disk por defecto, lo que duplica el coste
        // de la cache (RAM + fichero temporal) y deja basura en disco. Para
        // streaming no aporta nada: el seek hacia atras ya lo cubre
        // demuxer-max-back-bytes.
        await (platform as dynamic).setProperty('cache-on-disk', 'no');
        // Direct rendering: decodifica directamente en la superficie de salida
        // sin una copia intermedia en RAM.
        await (platform as dynamic).setProperty('vd-lavc-dr', 'yes');
        // Limita los hilos del decoder: con '0' (auto) mpv abre un hilo por
        // nucleo y cada uno reserva su propio contexto de decodificacion.
        await (platform as dynamic).setProperty('vd-lavc-threads', '2');
        // Descarta frames decodificados que no se van a mostrar.
        await (platform as dynamic).setProperty('framedrop', 'vo');
        await (platform as dynamic).setProperty('video-sync', 'audio');
        // No retener el ultimo frame indefinidamente al pausar.
        await (platform as dynamic).setProperty('keep-open-pause', 'no');
      }
    } catch (e) {
      debugPrint('Error applying mpv properties: $e');
    }

    _log(
      'MediaKitAppPlayer.open: url=$url, startPositionMs=$startPositionMs, headers=$effectiveHeaders',
    );
    _userPaused = false;
    final media = mk.Media(
      url,
      httpHeaders: effectiveHeaders,
      start: (startPositionMs != null && startPositionMs > 0)
          ? Duration(milliseconds: startPositionMs)
          : null,
    );
    await _player.open(media, play: true);
    MemoryTelemetry.instance.setPhase('playback');
  }

  static void _cleanDiskCache() {
    try {
      final tmp = Directory.systemTemp;
      final cacheDir = Directory('${tmp.path}/animaple_player_cache');
      if (cacheDir.existsSync()) {
        cacheDir.deleteSync(recursive: true);
      }
    } catch (_) {}
  }

  @override
  Future<void> setFsrEnabled(bool enabled) async {
    // Shaders multi-paso complejos con texturas intermedias agotan las swapchains
    // de ANGLE/D3D11 en Windows (HRESULT 0x887A0022) provocando EGL Context Lost
    // y caída del proceso. En desktop mantenemos la pipeline nativa limpia.
    try {
      final platform = _player.platform;
      if (platform != null) {
        await (platform as dynamic).setProperty('glsl-shaders', '');
      }
    } catch (_) {}
  }

  @override
  Future<void> play() async {
    if (_disposed) return;
    _userPaused = false;
    await _player.play();
  }

  @override
  Future<void> pause() async {
    if (_disposed) return;
    _userPaused = true;
    await _player.pause();
  }

  @override
  Future<void> seekTo(int positionMs) async {
    if (_disposed) return;
    _lastSeekTime = DateTime.now();
    _positionMs.value = positionMs;
    _isLoading.value = true;
    try {
      await _player.seek(Duration(milliseconds: positionMs));
    } catch (e) {
      debugPrint('Error seeking in MediaKitAppPlayer: $e');
    }
  }

  @override
  Future<void> close() async {
    _isPlaying.value = false;
    _isLoading.value = false;
    _positionMs.value = 0;
    _durationMs.value = 0;
    _finishedCount.value = 0;
    _error.value = null;
    try {
      await _player.pause();
      await _player.stop();
    } catch (_) {}
    _cleanDiskCache();
    MemoryTelemetry.instance.logSummary();
    MemoryTelemetry.instance.setPhase('idle');
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _memoryTimer?.cancel();
    _memoryTimer = null;
    _isPlaying.value = false;
    _isLoading.value = false;
    _positionMs.value = 0;
    _durationMs.value = 0;
    _finishedCount.value = 0;
    _error.value = null;
    try {
      _player.pause();
      _player.stop();
    } catch (_) {}

    // Liberar libmpv de verdad.
    //
    // Antes solo se hacia pause()+stop(), que detiene la reproduccion pero
    // NO libera el Player ni su VideoController. Como la instancia es un
    // singleton que nunca se anulaba, libmpv seguia vivo con todo lo que
    // habia reservado: cache de demuxer, contextos de decodificacion y el
    // pool de superficies de video. En Windows esas superficies son texturas
    // D3D11 de varios MB cada una, asi que tras ver un episodio la interfaz
    // principal seguia mostrando cientos de MB que ya no se usaban.
    //
    // Player.dispose() dispara platform.release, que es lo que hace que el
    // VideoController quite sus listeners y libere la textura.
    try {
      unawaited(_player.dispose());
    } catch (_) {}

    _cleanDiskCache();

    // Tras liberar libmpv la instancia queda inservible (sus campos son
    // `late final`), asi que la proxima llamada a create() debe construir
    // una nueva.
    if (identical(_instance, this)) _instance = null;
  }

  /// Clave del widget de video. Es por instancia y no estatica: al liberar
  /// libmpv en dispose() la instancia se descarta y se crea otra, y una
  /// GlobalKey compartida provocaria "Duplicate GlobalKey" si la pagina
  /// anterior aun no se ha desmontado cuando monta la siguiente.
  final GlobalKey _videoWidgetKey = GlobalKey();

  @override
  Widget buildView({BoxFit fit = BoxFit.contain}) {
    // No registrar aqui: buildView se invoca en cada rebuild del arbol (mas de
    // un millon de veces en una sesion normal) y cada _log hace un
    // writeAsStringSync con flush, es decir I/O sincrono en el hilo de UI.
    // Eso inflaba player.log hasta 150 MB y bloqueaba el frame.
    return mkv.Video(
      key: _videoWidgetKey,
      controller: _videoController,
      controls: mkv.NoVideoControls,
      fit: fit,
    );
  }
}

/// Android implementation using video_view (ExoPlayer).
class VideoViewAppPlayer implements AppPlayer {
  late final vv.VideoController _vvController;

  final ValueNotifier<bool> _isPlaying = ValueNotifier<bool>(false);
  final ValueNotifier<bool> _isLoading = ValueNotifier<bool>(true);
  final ValueNotifier<int> _positionMs = ValueNotifier<int>(0);
  final ValueNotifier<int> _durationMs = ValueNotifier<int>(0);
  final ValueNotifier<String?> _error = ValueNotifier<String?>(null);
  final ValueNotifier<int> _finishedCount = ValueNotifier<int>(0);

  Timer? _posTimer;
  bool _disposed = false;

  VideoViewAppPlayer() {
    _vvController = vv.VideoController(
      autoPlay: true,
      cancelableNotification: true,
      keepScreenOn: true,
      fsrEnabled: FsrService.isEnabled.value,
    );

    _vvController.playbackState.addListener(_onState);
    _vvController.loading.addListener(_onLoading);
    _vvController.error.addListener(_onError);
    _vvController.finishedTimes.addListener(_onFinished);
    _vvController.mediaInfo.addListener(_onMediaInfo);

    _posTimer = Timer.periodic(const Duration(milliseconds: 250), (_) {
      if (!_disposed) {
        _positionMs.value = _vvController.position.value;
      }
    });
  }

  void _onState() {
    if (_disposed) return;
    _isPlaying.value =
        _vvController.playbackState.value ==
        vv.VideoControllerPlaybackState.playing;
  }

  void _onLoading() {
    if (_disposed) return;
    _isLoading.value = _vvController.loading.value;
  }

  void _onError() {
    if (_disposed) return;
    _error.value = _vvController.error.value;
  }

  void _onFinished() {
    if (_disposed) return;
    _finishedCount.value = _vvController.finishedTimes.value;
  }

  void _onMediaInfo() {
    if (_disposed) return;
    final dur = _vvController.mediaInfo.value?.duration;
    if (dur != null) _durationMs.value = dur;
  }

  @override
  ValueListenable<bool> get isPlaying => _isPlaying;

  @override
  ValueListenable<bool> get isLoading => _isLoading;

  @override
  ValueListenable<int> get positionMs => _positionMs;

  @override
  ValueListenable<int> get durationMs => _durationMs;

  @override
  ValueListenable<String?> get error => _error;

  @override
  ValueListenable<int> get finishedCount => _finishedCount;

  @override
  bool get isDisposed => _disposed;

  @override
  Future<void> open(
    String url, {
    Map<String, String>? headers,
    int? startPositionMs,
  }) async {
    if (_disposed) return;
    _error.value = null;
    final referer =
        headers?['Referer'] ??
        (url.contains('zilla')
            ? 'https://player.zilla-networks.com/'
            : (url.contains('mp4upload') ? 'https://www.mp4upload.com/' : ''));
    final effectiveHeaders = <String, String>{
      if (referer.isNotEmpty) 'Referer': referer,
      ...?headers,
    };
    _vvController.setFsrEnabled(FsrService.isEnabled.value);
    _vvController.open(url, headers: effectiveHeaders);
    if (startPositionMs != null && startPositionMs > 0) {
      _vvController.seekTo(startPositionMs);
    }
  }

  @override
  Future<void> setFsrEnabled(bool enabled) async {
    try {
      _vvController.setFsrEnabled(enabled);
    } catch (e) {
      debugPrint('Error applying FSR 2K in VideoViewAppPlayer: $e');
    }
  }

  @override
  Future<void> play() async {
    if (_disposed) return;
    _vvController.play();
  }

  @override
  Future<void> pause() async {
    if (_disposed) return;
    _vvController.pause();
  }

  @override
  Future<void> seekTo(int positionMs) async {
    if (_disposed) return;
    _vvController.seekTo(positionMs);
  }

  static const MethodChannel _vvChannel = MethodChannel('VideoViewPlugin');

  static Future<void> clearPlaybackCache() async {
    try {
      await _vvChannel.invokeMethod('clearPlaybackCache');
    } catch (_) {}
  }

  @override
  Future<void> close() async {
    if (_disposed) return;
    _vvController.close();
    unawaited(clearPlaybackCache());
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _posTimer?.cancel();
    _vvController.playbackState.removeListener(_onState);
    _vvController.loading.removeListener(_onLoading);
    _vvController.error.removeListener(_onError);
    _vvController.finishedTimes.removeListener(_onFinished);
    _vvController.mediaInfo.removeListener(_onMediaInfo);
    _vvController.dispose();
    unawaited(clearPlaybackCache());
  }

  @override
  Widget buildView({BoxFit fit = BoxFit.contain}) {
    return vv.VideoView(
      controller: _vvController,
      keepScreenOn: true,
      fsrEnabled: FsrService.isEnabled.value,
    );
  }
}
