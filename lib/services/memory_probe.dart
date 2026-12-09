import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

/// Desglose de memoria del proceso y del árbol de render.
///
/// El RSS total no dice nada útil: mezcla heap de Dart, memoria externa,
/// superficies de rasterizado y DLLs. Este módulo separa las piezas para
/// poder atribuir el consumo a un componente concreto de la app.
///
/// En Windows usa `GetProcessMemoryInfo` (psapi) vía FFI para leer los
/// contadores reales del proceso — los mismos que muestra el Administrador
/// de tareas. En otras plataformas cae a `ProcessInfo` de dart:io.
typedef _GpmiNative = Int32 Function(IntPtr, Pointer<Uint8>, Uint32);
typedef _GpmiDart = int Function(int, Pointer<Uint8>, int);

class MemoryProbe {
  MemoryProbe._();

  static bool _initialized = false;

  static void ensureInitialized() {
    if (_initialized) return;
    _initialized = true;
    if (Platform.isWindows) _initWindows();
  }

  // ─── Windows: GetProcessMemoryInfo ────────────────────────────────────────

  static _GpmiDart? _gpmi;

  static void _initWindows() {
    try {
      final psapi = DynamicLibrary.open('psapi.dll');
      _gpmi = psapi.lookupFunction<_GpmiNative, _GpmiDart>(
        'GetProcessMemoryInfo',
      );
    } catch (_) {
      _gpmi = null;
    }
  }

  /// Contadores del proceso. Si no están disponibles devuelve ceros.
  static ProcessMemory processMemory() {
    final gpmi = _gpmi;
    if (Platform.isWindows && gpmi != null) {
      // PROCESS_MEMORY_COUNTERS_EX en x64: 88 bytes.
      const size = 88;
      final buf = calloc<Uint8>(size);
      try {
        final ok = gpmi(-1, buf, size); // -1 = GetCurrentProcess()
        if (ok == 0) return ProcessMemory.zero;
        final ptr = buf.cast<UintPtr>();
        int at(int byteOffset) => (ptr + (byteOffset ~/ 8)).value;
        return ProcessMemory(
          workingSet: at(16), // WorkingSetSize
          pagefileUsage: at(64), // PagefileUsage
          privateUsage: at(80), // PrivateUsage
        );
      } catch (_) {
        return ProcessMemory.zero;
      } finally {
        calloc.free(buf);
      }
    }
    final rss = ProcessInfo.currentRss;
    return ProcessMemory(
      workingSet: rss,
      pagefileUsage: rss,
      privateUsage: rss,
    );
  }

  // ─── Árbol de capas ───────────────────────────────────────────────────────

  /// Recorre el árbol de capas de todos los RenderView y cuenta cuántas hay
  /// de cada tipo.
  ///
  /// Lo que importa: cada `RepaintBoundary` produce una capa con superficie
  /// offscreen propia. Con GPU es una textura barata; con rasterizado por
  /// software (WARP, llvmpipe) es un bitmap en la RAM del proceso.
  static LayerStats layerStats() {
    final counts = <String, int>{};
    var total = 0;

    void visit(Layer? layer) {
      if (layer == null || total > 20000) return;
      total++;
      // Nombre del tipo concreto. Más simple y estable que un switch de
      // patrones, que el analizador marca como inalcanzable para jerarquías
      // no selladas.
      final name = layer.runtimeType.toString();
      final key = name.contains('PhysicalModel')
          ? 'PhysicalModel'
          : name.contains('Picture')
          ? 'Picture'
          : name.contains('BackdropFilter')
          ? 'Blur'
          : name.contains('ImageFilter')
          ? 'Filter'
          : name.contains('Texture')
          ? 'Texture'
          : name.contains('PlatformView')
          ? 'PlatformView'
          : name.contains('Clip')
          ? 'Clip'
          : name.contains('Container')
          ? 'Container'
          : 'other';
      counts[key] = (counts[key] ?? 0) + 1;

      if (layer is ContainerLayer) {
        var child = layer.firstChild;
        while (child != null) {
          visit(child);
          child = child.nextSibling;
        }
      }
    }

    try {
      for (final view in WidgetsBinding.instance.renderViews) {
        visit(view.debugLayer);
      }
    } catch (_) {}
    return LayerStats(counts: counts, total: total);
  }

  // ─── Caché de imágenes ────────────────────────────────────────────────────

  static ImageCacheStats imageCache() {
    try {
      final c = PaintingBinding.instance.imageCache;
      return ImageCacheStats(
        entries: c.currentSize,
        bytes: c.currentSizeBytes,
        live: c.liveImageCount,
        pending: c.pendingImageCount,
      );
    } catch (_) {
      return ImageCacheStats.zero;
    }
  }

  /// Línea compacta con todo el desglose, lista para el log.
  static String snapshot(String label) {
    final m = processMemory();
    final l = layerStats();
    final i = imageCache();
    final layers = l.counts.entries
        .where((e) => e.value > 0)
        .map((e) => '${e.key}=${e.value}')
        .join(',');
    return '[$label] '
        'ws=${m.workingSet ~/ 1048576}MB '
        'priv=${m.privateUsage ~/ 1048576}MB '
        'pagefile=${m.pagefileUsage ~/ 1048576}MB '
        '| imgCache=${i.entries}ent/${i.bytes ~/ 1024}KB live=${i.live} '
        '| layers=${l.total}($layers)';
  }
}

class ProcessMemory {
  const ProcessMemory({
    required this.workingSet,
    required this.pagefileUsage,
    required this.privateUsage,
  });

  static const zero = ProcessMemory(
    workingSet: 0,
    pagefileUsage: 0,
    privateUsage: 0,
  );

  /// Memoria de trabajo: lo que muestra el Administrador de tareas.
  final int workingSet;

  /// Commit del proceso (RAM + pagefile).
  final int pagefileUsage;

  /// Memoria privada real. Mejor indicador de fuga.
  final int privateUsage;
}

class LayerStats {
  const LayerStats({required this.counts, required this.total});

  final Map<String, int> counts;
  final int total;

  int of(String key) => counts[key] ?? 0;
}

class ImageCacheStats {
  const ImageCacheStats({
    required this.entries,
    required this.bytes,
    required this.live,
    required this.pending,
  });

  static const zero = ImageCacheStats(
    entries: 0,
    bytes: 0,
    live: 0,
    pending: 0,
  );

  final int entries;
  final int bytes;
  final int live;
  final int pending;
}
