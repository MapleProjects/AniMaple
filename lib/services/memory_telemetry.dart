import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'memory_probe.dart';

/// Telemetría de memoria de AniMaple.
///
/// Registra periódicamente el consumo del proceso y lo desglosa por fases
/// (arranque, catálogo, reproducción, descarga) para poder atribuir el consumo
/// a un componente concreto en lugar de mirar solo el RSS total.
///
/// Además del RSS del proceso, captura métricas internas del motor Flutter que
/// el RSS no revela:
///   - heap de Dart y memoria externa (imágenes decodificadas, buffers nativos)
///   - tamaño y número de entradas de la caché de imágenes
///   - número de elementos montados en el árbol de widgets
///   - frames construidos y rasterizados
///
/// Salida: `player.log` junto al resto de logs de la app, con líneas `[MEM]`.
///
/// Activar en builds de release con `--dart-define=MAPLE_MEMPROBE=true`.
class MemoryTelemetry {
  MemoryTelemetry._();

  static final MemoryTelemetry instance = MemoryTelemetry._();

  /// Si la telemetría está activa. En release solo se enciende con
  /// `MAPLE_MEMPROBE`; en debug/profile se enciende siempre.
  static const bool _forced = bool.fromEnvironment('MAPLE_MEMPROBE');
  static bool get enabled => _forced || kDebugMode || kProfileMode;

  Timer? _timer;
  File? _logFile;
  String _phase = 'startup';
  final Map<String, int> _phasePeak = {};
  final Map<String, int> _phaseStart = {};
  int _samples = 0;

  /// Fase actual. Cambiarla reinicia el contador de pico de esa fase.
  String get phase => _phase;

  void setPhase(String phase) {
    if (_phase == phase) return;
    _phase = phase;
    _phaseStart.putIfAbsent(phase, () => _rssMb());
    _log('[MEM][PHASE] -> $phase (rss=${_rssMb()}MB)');
  }

  /// Arranca el muestreo periódico. Idempotente.
  void start({Duration interval = const Duration(seconds: 3)}) {
    if (!enabled) return;
    if (_timer != null) return;
    _phaseStart[_phase] = _rssMb();
    _log(
      '[MEM][START] rss=${_rssMb()}MB interval=${interval.inSeconds}s '
      'mode=${kReleaseMode ? 'release' : (kProfileMode ? 'profile' : 'debug')}',
    );
    _timer = Timer.periodic(interval, (_) => _sample());
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
    _log('[MEM][STOP] rss=${_rssMb()}MB samples=$_samples');
  }

  void _sample() {
    final rss = _rssMb();
    _samples++;
    final prevPeak = _phasePeak[_phase] ?? 0;
    if (rss > prevPeak) _phasePeak[_phase] = rss;
    final start = _phaseStart[_phase] ?? rss;
    _log(
      '[MEM] phase=$_phase rss=${rss}MB delta=${rss - start}MB '
      'peak=${_phasePeak[_phase]}MB ${_engineSnapshot()}',
    );
  }

  /// Métricas internas del motor y del árbol de capas.
  ///
  /// Distingue "el heap de Dart creció" de "hay portadas decodificadas" de
  /// "el árbol tiene N capas offscreen", que es lo que de verdad explica el
  /// consumo en backends con rasterizado por software.
  String _engineSnapshot() {
    try {
      MemoryProbe.ensureInitialized();
      final m = MemoryProbe.processMemory();
      final l = MemoryProbe.layerStats();
      final i = MemoryProbe.imageCache();
      final layers = l.counts.entries
          .where((e) => e.value > 0)
          .map((e) => '${e.key}=${e.value}')
          .join(',');
      return 'ws=${m.workingSet ~/ 1048576}MB '
          'priv=${m.privateUsage ~/ 1048576}MB '
          'imgCache=${i.entries}ent/${i.bytes ~/ 1024}KB '
          'live=${i.live} '
          'layers=${l.total}($layers)';
    } catch (_) {
      return '';
    }
  }

  /// Vuelca el árbol de capas completo al log. Sirve para ver si hay
  /// cientos de OffsetLayer de RepaintBoundary acumuladas.
  void dumpLayers(String label) {
    if (!enabled) return;
    MemoryProbe.ensureInitialized();
    _log('[MEM][LAYERS] $label ${MemoryProbe.snapshot(label)}');
  }

  /// Resumen acumulado por fase. Útil al cerrar el reproductor.
  String summary() {
    final buf = StringBuffer('[MEM][SUMMARY]');
    for (final entry in _phasePeak.entries) {
      final start = _phaseStart[entry.key] ?? 0;
      buf.write(' ${entry.key}:start=${start}MB,peak=${entry.value}MB;');
    }
    return buf.toString();
  }

  void logSummary() => _log(summary());

  /// Registra un punto de control puntual con etiqueta libre. Sirve para
  /// marcar "abrí el detalle", "cargué 20 portadas", "entré al reproductor"
  /// y ver el delta exacto de cada acción en el log.
  void mark(String label) {
    if (!enabled) return;
    _log('[MEM][MARK] $label rss=${_rssMb()}MB ${_engineSnapshot()}');
  }

  int _rssMb() => ProcessInfo.currentRss ~/ (1024 * 1024);

  File? _file() {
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

  void _log(String msg) {
    try {
      final f = _file();
      if (f == null) return;
      f.parent.createSync(recursive: true);
      // Escritura asincrona: la telemetria no debe bloquear el hilo de UI.
      f.writeAsString(
        '[${DateTime.now().toIso8601String()}] $msg\n',
        mode: FileMode.append,
        flush: false,
      );
    } catch (_) {}
  }
}
