import 'dart:convert';
import 'dart:io';


/// Banderas de diagnóstico que permiten desactivar componentes concretos de la
/// interfaz sin recompilar la app.
///
/// Se leen de `diag_flags.json` en el directorio de datos de la aplicación:
///
/// ```json
/// {
///   "disableBackdrop": true,
///   "disableCarousel": false,
///   "disablePosterRepaintBoundary": true
/// }
/// ```
///
/// El objetivo es aislar qué componente consume memoria: se desactiva uno,
/// se reinicia la app y se compara el consumo. Sin esto habría que recompilar
/// para cada prueba, lo que hace el diagnóstico inviable.
///
/// Solo se aplica cuando `MAPLE_MEMPROBE` está activo, para que un archivo
/// olvidado no altere el comportamiento normal.
class DiagFlags {
  DiagFlags._();

  static DiagFlags instance = DiagFlags._();

  /// Fondo ambiental (aurora rasterizada + grano a pantalla completa).
  bool disableBackdrop = false;

  /// Carrusel del inicio (rotación cada 9 s).
  bool disableCarousel = false;

  /// RepaintBoundary de cada PosterCard.
  bool disablePosterRepaintBoundary = false;

  /// Carrusel sin recorte redondeado (evita la máscara de ClipRRect).
  bool carouselNoClip = false;

  /// Carrusel sin animación de transición (salto instantáneo).
  bool carouselNoAnimation = false;

  /// Desactiva solo el grano de papel (CustomPaint con ImageShader).
  bool disableGrain = false;

  /// Desactiva solo la aurora rasterizada.
  bool disableAurora = false;

  /// Sustituye el contenido del inicio por un placeholder vacío. Aísla el
  /// coste del shell (rail, cabecera, navegación) del coste del contenido.
  bool emptyHome = false;

  /// Muestra una superposición con el consumo en vivo.
  bool showOverlay = false;

  /// Si el diagnóstico está compilado.
  static const bool enabled = bool.fromEnvironment('MAPLE_MEMPROBE');

  static Future<void> load() async {
    if (!enabled) return;
    try {
      final dir = await _dataDir();
      if (dir == null) return;
      final f = File('${dir.path}${Platform.pathSeparator}diag_flags.json');
      if (!f.existsSync()) return;
      final raw = jsonDecode(f.readAsStringSync());
      if (raw is! Map) return;
      final d = DiagFlags._();
      d.disableBackdrop = raw['disableBackdrop'] == true;
      d.disableCarousel = raw['disableCarousel'] == true;
      d.disablePosterRepaintBoundary =
          raw['disablePosterRepaintBoundary'] == true;
      d.carouselNoClip = raw['carouselNoClip'] == true;
      d.carouselNoAnimation = raw['carouselNoAnimation'] == true;
      d.disableGrain = raw['disableGrain'] == true;
      d.disableAurora = raw['disableAurora'] == true;
      d.emptyHome = raw['emptyHome'] == true;
      d.showOverlay = raw['showOverlay'] == true;
      instance = d;
      _writeRaw('flags cargados: $raw');
    } catch (e) {
      _writeRaw('error leyendo flags: $e');
    }
  }

  /// Escribe directo a diag.log sin depender de debugPrint, que en este
  /// punto del arranque puede no estar redirigido todavía.
  static void _writeRaw(String msg) {
    try {
      final base = Platform.isWindows
          ? Platform.environment['LOCALAPPDATA']
          : Platform.environment['HOME'];
      if (base == null) return;
      final dir = Platform.isWindows
          ? '$base${Platform.pathSeparator}AniMaple'
          : '$base/.local/share/com.mapleprojects.animaple';
      final f = File('$dir${Platform.pathSeparator}diag.log');
      f.parent.createSync(recursive: true);
      f.writeAsStringSync(
        '[${DateTime.now().toIso8601String()}] [DIAG] $msg\n',
        mode: FileMode.append,
        flush: true,
      );
    } catch (_) {}
  }

  static Future<Directory?> _dataDir() async {
    try {
      if (Platform.isWindows) {
        final base = Platform.environment['LOCALAPPDATA'];
        if (base == null) return null;
        return Directory('$base${Platform.pathSeparator}AniMaple');
      }
      final home = Platform.environment['HOME'] ?? '';
      return Directory('$home/.local/share/com.mapleprojects.animaple');
    } catch (_) {
      return null;
    }
  }
}
