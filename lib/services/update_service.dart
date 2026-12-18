import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'package:ffi/ffi.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:window_manager/window_manager.dart';
import '../widgets/tv_focusable.dart';
import 'app_player.dart';
import 'desktop_update_installer.dart';
import '../ui/tokens.dart';

/// Información de una actualización disponible.
class UpdateInfo {
  const UpdateInfo({
    required this.latestVersion,
    required this.downloadUrl,
    required this.releaseUrl,
    this.fileName,
    this.notes,
    this.checksumsUrl,
  });

  final String latestVersion; // ej. "1.2.9"
  final String downloadUrl; // URL del APK, ZIP o instalador .exe
  final String releaseUrl;
  final String? fileName;
  final String? notes;
  final String? checksumsUrl;

  /// Alias de compatibilidad.
  String get apkUrl => downloadUrl;
}

/// Servicio de actualización automática desde GitHub Releases.
class UpdateService {
  UpdateService._();

  static const MethodChannel _channel = MethodChannel(
    'com.mapleprojects.animaple/updater',
  );

  // Repo público de releases.
  static const _repoOwner = 'MapleProjects';
  static const _repoName = 'AniMaple';

  /// Versión de la app por defecto / compilada.
  static const String appVersion = '2.1.6';

  /// Notifica a la UI cuando hay (o deja de haber) una actualización.
  static final ValueNotifier<bool> hasUpdate = ValueNotifier(false);

  static UpdateInfo? _pending;

  static UpdateInfo? get pending => _pending;
  static String? get latestVersion => _pending?.latestVersion;
  static bool get isUpdateAvailable => _pending != null;

  /// Versión actual instalada (ej. "2.0.0").
  static String get currentVersion => _currentVersion ?? appVersion;
  static String? _currentVersion;

  static bool _checked = false;

  /// Lee la versión instalada desde el canal nativo (Android) o la constante compilada (Desktop).
  static Future<String?> _loadCurrentVersion() async {
    if (Platform.isAndroid) {
      try {
        final v = await _channel.invokeMethod<String>('getCurrentVersion');
        if (v != null && v.isNotEmpty) {
          _currentVersion = v;
          return v;
        }
      } catch (_) {}
    }
    // En Windows, Linux y macOS el ejecutable conoce su propia versión compilada.
    // Nunca consultar el registro de Windows ni pacman para evitar estados
    // falsamente actualizados si el instalador no reemplazó el binario.
    _currentVersion = appVersion;
    return _currentVersion;
  }

  /// Consulta la última release de GitHub.
  ///
  /// Silencioso ante errores de red — nunca bloquea el arranque.
  ///
  /// `_checked` solo se marca cuando la consulta termina bien. Antes se ponía
  /// antes de la petición, así que un fallo de red (o simplemente arrancar sin
  /// conexión) dejaba la comprobación desactivada para el resto de la sesión:
  /// la app podía estar horas abierta y nunca volver a mirar si había una
  /// versión nueva. Con [force] se ignora el cacheo y se consulta de nuevo.
  static Future<bool> checkForUpdate({bool force = false}) async {
    if (_checked && !force) return isUpdateAvailable;
    try {
      await _loadCurrentVersion();
      final resp = await http
          .get(
            Uri.parse(
              'https://api.github.com/repos/$_repoOwner/$_repoName/releases/latest',
            ),
            headers: {
              'Accept': 'application/vnd.github+json',
              'User-Agent': 'AniMaple-$_repoName',
            },
          )
          .timeout(const Duration(seconds: 12));
      if (resp.statusCode != 200) return false;

      final data = jsonDecode(resp.body) as Map<String, dynamic>;
      final tag = (data['tag_name'] as String? ?? '');
      final latest = tag.startsWith('v') ? tag.substring(1) : tag;

      // Buscar el archivo instalador (.exe para Windows, .apk para Android)
      final assets = (data['assets'] as List? ?? []);
      String? downloadUrl;
      String? downloadFileName;

      if (Platform.isWindows) {
        // Preferir el ZIP portable: el actualizador reemplaza archivos sin UAC.
        for (final a in assets) {
          final name = (a as Map)['name'] as String? ?? '';
          final lower = name.toLowerCase();
          if (lower.endsWith('.zip') && lower.contains('windows')) {
            downloadUrl = a['browser_download_url'] as String?;
            downloadFileName = name;
            break;
          }
        }
        // Respaldo: instalador, para versiones antiguas sin ZIP publicado.
        if (downloadUrl == null) {
          for (final a in assets) {
            final name = (a as Map)['name'] as String? ?? '';
            if (name.toLowerCase().endsWith('.exe')) {
              downloadUrl = a['browser_download_url'] as String?;
              downloadFileName = name;
              break;
            }
          }
        }
      } else if (Platform.isAndroid) {
        for (final a in assets) {
          final name = (a as Map)['name'] as String? ?? '';
          if (name.toLowerCase().endsWith('.apk')) {
            downloadUrl = a['browser_download_url'] as String?;
            downloadFileName = name;
            if (name == 'app-release.apk') {
              break;
            }
          }
        }
      } else if (Platform.isLinux) {
        for (final a in assets) {
          final name = (a as Map)['name'] as String? ?? '';
          if (name.toLowerCase().endsWith('.pkg.tar.zst')) {
            downloadUrl = a['browser_download_url'] as String?;
            downloadFileName = name;
            break;
          }
        }
        if (downloadUrl == null) {
          for (final a in assets) {
            final name = (a as Map)['name'] as String? ?? '';
            if (name.toLowerCase().endsWith('.tar.gz') &&
                name.toLowerCase().contains('linux')) {
              downloadUrl = a['browser_download_url'] as String?;
              downloadFileName = name;
              break;
            }
          }
        }
      } else {
        for (final a in assets) {
          final name = (a as Map)['name'] as String? ?? '';
          downloadUrl = a['browser_download_url'] as String?;
          downloadFileName = name;
          break;
        }
      }

      if (downloadUrl == null) {
        debugPrint('Update: no asset found for current platform');
        return false;
      }

      String? checksumsUrl;
      for (final a in assets) {
        final name = (a as Map)['name'] as String? ?? '';
        if (name.toLowerCase() == 'sha256sums.txt') {
          checksumsUrl = a['browser_download_url'] as String?;
          break;
        }
      }

      if (_isNewer(latest, currentVersion)) {
        _pending = UpdateInfo(
          latestVersion: latest,
          downloadUrl: downloadUrl,
          releaseUrl:
              (data['html_url'] as String?) ??
              'https://github.com/$_repoOwner/$_repoName/releases',
          fileName: downloadFileName,
          notes: _extractNotes(data['body'] as String?, latest),
          checksumsUrl: checksumsUrl,
        );
        hasUpdate.value = true;
        _checked = true;
        debugPrint(
          'Update: disponible $latest ($downloadFileName, actual: $currentVersion)',
        );
        return true;
      }
      _checked = true;
      debugPrint('Update: sin novedades ($latest == $currentVersion)');
      return false;
    } catch (e) {
      debugPrint('Update check skip: $e');
      return false;
    }
  }

  /// Compara dos versiones semánticas "x.y.z" → true si [a] > [b].
  static bool _isNewer(String a, String b) {
    final pa = _parse(a), pb = _parse(b);
    if (pa == null || pb == null) return false;
    for (var i = 0; i < 3; i++) {
      if (pa[i] != pb[i]) return pa[i] > pb[i];
    }
    return false;
  }

  static List<int>? _parse(String v) {
    final parts = v.split('.');
    if (parts.length < 2) return null;
    final out = <int>[];
    for (final p in parts.take(3)) {
      final n = int.tryParse(p.replaceAll(RegExp(r'[^0-9]'), ''));
      if (n == null) return null;
      out.add(n);
    }
    while (out.length < 3) {
      out.add(0);
    }
    return out;
  }

  static String? _extractNotes(String? body, String latest) {
    if (body == null || body.isEmpty) return null;
    // Recortar notas a un tamaño razonable para el diálogo.
    final clean = body.trim();
    if (clean.length > 900) return '${clean.substring(0, 900)}…';
    return clean;
  }

  /// Ruta del directorio donde se descarga el archivo de actualización.
  static Future<String> updatesDir() async {
    if (Platform.isAndroid) {
      try {
        final d = await _channel.invokeMethod<String>('getUpdatesDir');
        if (d != null && d.isNotEmpty) return d;
      } catch (_) {}
    }
    final tempDir = Directory('${Directory.systemTemp.path}/AniMapleUpdates');
    if (!await tempDir.exists()) {
      await tempDir.create(recursive: true);
    }
    return tempDir.path;
  }

  /// Descarga el instalador/APK dentro de la app. Devuelve la ruta del archivo.
  /// [onProgress] recibe 0.0→1.0 durante la descarga. Lanza si falla.
  static Future<String> downloadFile({
    required String url,
    String? fileName,
    void Function(double)? onProgress,
  }) async {
    final dir = await updatesDir();
    if (dir.isEmpty) {
      throw Exception('No se pudo preparar la carpeta de descarga');
    }
    final name =
        fileName ??
        (Platform.isWindows ? 'animaple-setup.exe' : 'app-update.apk');
    final target = '$dir/$name';

    final req = http.Request('GET', Uri.parse(url));
    final client = http.Client();
    try {
      final resp = await client.send(req).timeout(const Duration(seconds: 180));
      if (resp.statusCode != 200) {
        throw Exception('Error al descargar (HTTP ${resp.statusCode})');
      }
      final total = resp.contentLength ?? 0;
      final file = File(target);
      final sink = file.openWrite();
      var received = 0;
      await for (final chunk in resp.stream) {
        sink.add(chunk);
        received += chunk.length;
        if (total > 0 && onProgress != null) {
          onProgress(received / total);
        }
      }
      await sink.close();
      if (total > 0 && received < total) {
        throw Exception('Descarga incompleta');
      }
      return target;
    } finally {
      client.close();
    }
  }

  /// Alias de compatibilidad.
  static Future<String> downloadApk({
    required String url,
    void Function(double)? onProgress,
  }) => downloadFile(url: url, onProgress: onProgress);

  static bool _win32ShellExecute(String filePath, {String parameters = ''}) {
    try {
      final shell32 = DynamicLibrary.open('shell32.dll');
      final shellExecute = shell32
          .lookupFunction<
            IntPtr Function(
              IntPtr,
              Pointer<Utf16>,
              Pointer<Utf16>,
              Pointer<Utf16>,
              Pointer<Utf16>,
              Int32,
            ),
            int Function(
              int,
              Pointer<Utf16>,
              Pointer<Utf16>,
              Pointer<Utf16>,
              Pointer<Utf16>,
              int,
            )
          >('ShellExecuteW');

      final op = 'runas'.toNativeUtf16();
      final file = filePath.toNativeUtf16();
      final params = parameters.toNativeUtf16();
      final empty = ''.toNativeUtf16();

      try {
        final res = shellExecute(0, op, file, params, empty, 1);
        debugPrint('Update Windows: ShellExecuteW runas retorno $res');
        return res > 32;
      } finally {
        calloc.free(op);
        calloc.free(file);
        calloc.free(params);
        calloc.free(empty);
      }
    } catch (e) {
      debugPrint('Update Windows: error en ShellExecuteW ($e)');
      return false;
    }
  }

  /// Pide la instalación de la actualización (nativo en Android, proceso desacoplado en Windows).
  /// Devuelve true si se lanzó el instalador.
  static Future<bool> requestInstall(String filePath) async {
    if (Platform.isWindows) {
      try {
        final file = File(filePath);
        if (!await file.exists()) {
          debugPrint('Update installer not found at $filePath');
          return false;
        }
        final exeName = filePath.split(Platform.pathSeparator).last;
        debugPrint(
          'Update: ejecutando instalador con elevacion administrativa en modo silencioso (/S): $filePath',
        );
        bool launched = _win32ShellExecute(filePath, parameters: '/S');
        if (!launched) {
          debugPrint('Update: fallback a cmd.exe start');
          try {
            final proc = await Process.start('cmd.exe', [
              '/c',
              'start',
              '',
              filePath,
              '/S',
            ], mode: ProcessStartMode.detached);
            launched = proc.pid > 0;
          } catch (e) {
            debugPrint('Update: fallback cmd fallo ($e)');
          }
        }

        if (!launched) {
          debugPrint('Update: instalador no pudo ser iniciado o fue cancelado');
          return false;
        }

        // Verificar activamente que el proceso del instalador realmente esté en ejecución
        bool isRunning = false;
        for (int i = 0; i < 15; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 200));
          try {
            final check = await Process.run('tasklist', [
              '/FI',
              'IMAGENAME eq $exeName',
              '/NH',
            ]);
            final stdout = check.stdout.toString().toLowerCase();
            if (stdout.contains(exeName.toLowerCase()) ||
                stdout.contains('setup')) {
              isRunning = true;
              debugPrint(
                'Update: proceso de instalacion verificado en ejecucion: $exeName',
              );
              break;
            }
          } catch (e) {
            debugPrint('Update: error verificando tasklist ($e)');
          }
        }

        if (!isRunning) {
          debugPrint(
            'Update: instalador no detectado en ejecucion tras invocacion',
          );
          return false;
        }

        // Solo cuando esté verificado el setup corriendo, cerrar la app principal
        try {
          AppPlayer.disposeGlobal();
        } catch (_) {}

        try {
          await windowManager.destroy();
        } catch (_) {
          try {
            await _channel.invokeMethod('closeApp');
          } catch (_) {}
        }

        Future.delayed(const Duration(milliseconds: 800), () {
          try {
            Process.run('taskkill', ['/F', '/PID', '$pid']);
          } catch (_) {
            exit(0);
          }
        });
        return true;
      } catch (e) {
        debugPrint('Update Windows install error: $e');
        return false;
      }
    } else if (Platform.isAndroid) {
      try {
        final ok = await _channel.invokeMethod<bool>('installApk', {
          'path': filePath,
        });
        return ok ?? false;
      } catch (e) {
        debugPrint('Update install invoke error: $e');
        return false;
      }
    } else if (Platform.isLinux) {
      try {
        final file = File(filePath);
        if (!await file.exists()) {
          debugPrint('Update Linux: archivo no encontrado en $filePath');
          return false;
        }
        if (filePath.endsWith('.pkg.tar.zst')) {
          final whichPkexec = await Process.run('which', ['pkexec']);
          final whichPacman = await Process.run('which', ['pacman']);
          if (whichPkexec.exitCode == 0 && whichPacman.exitCode == 0) {
            debugPrint('Update Linux: ejecutando pkexec pacman -U $filePath');
            final res = await Process.run('pkexec', [
              'pacman',
              '-U',
              '--noconfirm',
              filePath,
            ]);
            if (res.exitCode == 0) {
              exit(0);
            } else {
              debugPrint(
                'Update Linux pkexec code ${res.exitCode}: ${res.stderr}',
              );
              return false;
            }
          }
        }
      } catch (e) {
        debugPrint('Update Linux error: $e');
        return false;
      }
    }
    return false;
  }

  /// Limpieza manual de archivos de actualización restantes.
  static Future<void> cleanupDownloaded() async {
    try {
      final dir = await updatesDir();
      if (dir.isEmpty) return;
      final d = Directory(dir);
      if (await d.exists()) {
        final entries = d.listSync();
        for (final e in entries) {
          if (e is File) {
            try {
              await e.delete();
            } catch (_) {}
          }
        }
      }
    } catch (_) {}
  }

  /// Muestra el diálogo de actualización. Actualizar a la derecha, Posponer
  /// a la izquierda. Devuelve true si el usuario eligió actualizar.
  static Future<bool?> showUpdateDialog(BuildContext context) {
    final info = _pending;
    return showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        backgroundColor: AppColors.surface,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        icon: const Icon(
          Icons.system_update_alt,
          color: AppColors.primaryBright,
          size: 34,
        ),
        title: const Text(
          'Nueva versión disponible',
          style: TextStyle(
            fontSize: 17,
            fontWeight: FontWeight.w700,
            color: AppColors.text,
          ),
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              info == null
                  ? 'Hay una nueva versión de AniMaple.'
                  : 'Estás usando $currentVersion. La versión ${info.latestVersion} ya está disponible.',
              style: const TextStyle(
                fontSize: 13,
                color: AppColors.textSecondary,
              ),
            ),
            if (info?.notes != null)
              Padding(
                padding: const EdgeInsets.only(top: 10),
                child: Container(
                  width: double.infinity,
                  constraints: const BoxConstraints(maxHeight: 220),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                  decoration: BoxDecoration(
                    color: AppColors.surface,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: AppColors.surfaceHighest),
                  ),
                  child: SingleChildScrollView(
                    child: _MarkdownNotes(info!.notes!),
                  ),
                ),
              ),
          ],
        ),
        actionsAlignment: MainAxisAlignment.spaceBetween,
        actions: [
          TvFocusable(
            borderRadius: BorderRadius.circular(8),
            onTap: () => Navigator.pop(ctx, false),
            child: TextButton(
              focusNode: FocusNode(canRequestFocus: false),
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text(
                'Posponer',
                style: TextStyle(
                  color: AppColors.textMuted,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
          TvFocusable(
            borderRadius: BorderRadius.circular(8),
            onTap: () => Navigator.pop(ctx, true),
            child: FilledButton(
              focusNode: FocusNode(canRequestFocus: false),
              style: FilledButton.styleFrom(
                backgroundColor: AppColors.primary,
                foregroundColor: Colors.white,
              ),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text(
                'Actualizar',
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Comprueba (y pide si falta) el permiso de instalar apps desconocidas
  /// ANTES de descargar, para que no haya que volver a bajar el APK si era la
  /// primera vez. Devuelve true si se puede proceder a descargar.
  static Future<bool> ensureInstallPermission(BuildContext context) async {
    if (!Platform.isAndroid) return true;
    bool canInstall;
    try {
      canInstall =
          await _channel.invokeMethod<bool>('canRequestPackageInstalls') ??
          true;
    } catch (_) {
      // Plataforma sin permiso de instalación (desktop/web) → continuar.
      return true;
    }
    if (canInstall) return true;
    if (!context.mounted) return false;

    // Pedir el permiso ahora, antes de descargar.
    final proceed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        backgroundColor: AppColors.surface,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        icon: const Icon(
          Icons.security,
          color: AppColors.primaryBright,
          size: 30,
        ),
        title: const Text(
          'Permiso para instalar',
          style: TextStyle(
            fontSize: 17,
            fontWeight: FontWeight.w700,
            color: AppColors.text,
          ),
        ),
        content: const Text(
          'Para instalar la actualización, AniMaple necesita permiso para '
          'instalar apps desconocidas. Se abrirá la configuración del sistema.',
          style: TextStyle(fontSize: 13, color: AppColors.textSecondary),
        ),
        actionsAlignment: MainAxisAlignment.spaceBetween,
        actions: [
          TvFocusable(
            borderRadius: BorderRadius.circular(8),
            onTap: () => Navigator.pop(ctx, false),
            child: TextButton(
              focusNode: FocusNode(canRequestFocus: false),
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text(
                'Cancelar',
                style: TextStyle(
                  color: AppColors.textMuted,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
          TvFocusable(
            borderRadius: BorderRadius.circular(8),
            onTap: () => Navigator.pop(ctx, true),
            child: FilledButton(
              focusNode: FocusNode(canRequestFocus: false),
              style: FilledButton.styleFrom(
                backgroundColor: AppColors.primary,
                foregroundColor: Colors.white,
              ),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text(
                'Permitir',
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
            ),
          ),
        ],
      ),
    );
    if (proceed != true || !context.mounted) return false;

    // Abrir los ajustes de "Instalar apps desconocidas".
    try {
      await _channel.invokeMethod('requestInstallPermission');
    } catch (_) {}

    // Esperar a que el usuario vuelva de los ajustes y re-verificar.
    final completer = Completer<void>();
    final awaiter = _ResumeAwaiter(completer);
    WidgetsBinding.instance.addObserver(awaiter);
    try {
      await completer.future.timeout(const Duration(seconds: 60));
    } catch (_) {}
    WidgetsBinding.instance.removeObserver(awaiter);

    try {
      return await _channel.invokeMethod<bool>('canRequestPackageInstalls') ??
          false;
    } catch (_) {
      return true;
    }
  }

  /// Descarga + instalación con diálogo de progreso.
  static Future<void> downloadAndInstall(BuildContext context) async {
    final info = _pending;
    if (info == null) return;

    // Permiso de instalación ANTES de descargar (evita re-descargar el APK
    // si es la primera vez y hay que ir a habilitar "fuentes desconocidas").
    final canInstall = await ensureInstallPermission(context);
    if (!canInstall || !context.mounted) return;

    final progress = ValueNotifier<double>(0);
    final errorMsg = ValueNotifier<String?>(null);
    final done = ValueNotifier<bool>(false);

    // Diálogo que se refresca solo con los ValueNotifier.
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => PopScope(
        canPop: done.value || errorMsg.value != null,
        child: ValueListenableBuilder<double>(
          valueListenable: progress,
          builder: (ctx, p, _) => ValueListenableBuilder<String?>(
            valueListenable: errorMsg,
            builder: (ctx, err, _) => AlertDialog(
              backgroundColor: AppColors.surface,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(16),
              ),
              title: const Text(
                'Descargando actualización…',
                style: TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w700,
                  color: AppColors.text,
                ),
              ),
              content: err != null
                  ? Text(
                      'No se pudo completar la actualización:\n$err',
                      style: const TextStyle(
                        fontSize: 13,
                        color: AppColors.dangerSoft,
                      ),
                    )
                  : Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        LinearProgressIndicator(
                          value: p,
                          minHeight: 6,
                          backgroundColor: AppColors.surfaceHighest,
                          color: AppColors.primary,
                        ),
                        const SizedBox(height: 10),
                        Text(
                          '${(p * 100).toStringAsFixed(0)}%',
                          style: const TextStyle(
                            fontSize: 12,
                            color: AppColors.textSecondary,
                          ),
                        ),
                      ],
                    ),
              actions: err != null
                  ? [
                      TvFocusable(
                        borderRadius: BorderRadius.circular(8),
                        onTap: () {
                          done.value = true;
                          Navigator.pop(ctx);
                        },
                        child: TextButton(
                          focusNode: FocusNode(canRequestFocus: false),
                          onPressed: () {
                            done.value = true;
                            Navigator.pop(ctx);
                          },
                          child: const Text(
                            'Cerrar',
                            style: TextStyle(color: AppColors.textMuted),
                          ),
                        ),
                      ),
                    ]
                  : null,
            ),
          ),
        ),
      ),
    );

    try {
      // Windows con ZIP: actualizador independiente con barra de progreso.
      final isWindowsZip = Platform.isWindows &&
          (info.fileName?.toLowerCase().endsWith('.zip') ?? false);
      if (isWindowsZip) {
        final stage = await DesktopUpdateInstaller.downloadAndStage(
          url: info.downloadUrl,
          fileName: info.fileName!,
          version: info.latestVersion,
          checksumsUrl: info.checksumsUrl,
          onProgress: (v) => progress.value = v.clamp(0.0, 1.0),
        );
        progress.value = 1.0;
        done.value = true;

        await DesktopUpdateInstaller.launchUpdater(
          stage: stage,
          target: DesktopUpdateInstaller.installDirectory(),
          executable: Platform.resolvedExecutable,
        );

        // Margen para que cmd lance el actualizador antes de terminar.
        await Future<void>.delayed(const Duration(milliseconds: 900));
        exit(0);
      }

      final path = await downloadFile(
        url: info.downloadUrl,
        fileName: info.fileName,
        onProgress: (v) => progress.value = v.clamp(0.0, 1.0),
      );
      progress.value = 1.0;
      done.value = true;
      // Pedir e instalar (en Android o Windows). La app se cierra al actualizar.
      final launched = await requestInstall(path);
      if (launched) {
        // La app se cierra con la instalación; pequeño margen para el 100%.
        await Future<void>.delayed(const Duration(milliseconds: 500));
      } else {
        // El instalador no se pudo lanzar (permiso/rechazo): notificar.
        if (Platform.isWindows) {
          errorMsg.value = 'No se pudo iniciar el instalador de actualización.';
        } else if (Platform.isLinux) {
          errorMsg.value =
              'No se pudo completar la instalación del paquete. Puedes actualizar con:\nparu -Syu animaple-bin';
        } else {
          errorMsg.value =
              'No se pudo iniciar la instalación. Habilita permitir fuentes desconocidas e inténtalo de nuevo.';
        }
        await cleanupDownloaded();
      }
    } catch (e) {
      errorMsg.value = '$e';
      await cleanupDownloaded();
    } finally {
      // Solo se cierra solo cuando la instalación ya empezó y la app caduca.
      if (done.value && errorMsg.value == null) {
        if (context.mounted) Navigator.of(context, rootNavigator: true).pop();
      }
    }
  }
}

/// Observa el ciclo de vida de la app para detectar cuándo el usuario vuelve
/// de los ajustes de "Instalar apps desconocidas" a la app.
class _ResumeAwaiter extends WidgetsBindingObserver {
  _ResumeAwaiter(this._completer);

  final Completer<void> _completer;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      if (!_completer.isCompleted) _completer.complete();
    }
  }
}

/// Renderiza el markdown de las notas del release como texto legible
/// (headers, lista de puntos, negrita). Sin dependencias externas.
class _MarkdownNotes extends StatelessWidget {
  const _MarkdownNotes(this._text);

  final String _text;

  // Extrae los segmentos de una línea y estilo bold para los `**...**`.
  static List<TextSpan> _inlineSpans(String line) {
    const bold = TextStyle(
      fontSize: 12,
      color: AppColors.text,
      fontWeight: FontWeight.w700,
      height: 1.35,
    );
    final spans = <TextSpan>[];
    final regex = RegExp(r'\*\*(.+?)\*\*');
    var last = 0;
    for (final m in regex.allMatches(line)) {
      if (m.start > last) {
        spans.add(TextSpan(text: line.substring(last, m.start)));
      }
      spans.add(TextSpan(text: m.group(1), style: bold));
      last = m.end;
    }
    if (last < line.length) spans.add(TextSpan(text: line.substring(last)));
    if (spans.isEmpty) spans.add(TextSpan(text: line));
    return spans;
  }

  @override
  Widget build(BuildContext context) {
    final lines = _text.split('\n');
    final children = <Widget>[];

    for (final raw in lines) {
      final line = raw.trimRight();
      if (line.trim().isEmpty) {
        children.add(const SizedBox(height: 6));
        continue;
      }
      // Header nivel 2: "## Título"
      if (line.startsWith('## ')) {
        children.add(
          Padding(
            padding: const EdgeInsets.only(top: 6, bottom: 3),
            child: Text(
              line.substring(3).trim(),
              style: const TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w800,
                color: AppColors.text,
              ),
            ),
          ),
        );
        continue;
      }
      // Header nivel 3: "### Subtítulo"
      if (line.startsWith('### ')) {
        children.add(
          Padding(
            padding: const EdgeInsets.only(top: 6, bottom: 2),
            child: Text(
              line.substring(4).trim(),
              style: const TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w700,
                color: AppColors.primaryBright,
              ),
            ),
          ),
        );
        continue;
      }
      // Lista: "- ítem"
      if (line.trimLeft().startsWith('- ')) {
        children.add(
          RichText(
            text: TextSpan(
              style: const TextStyle(
                fontSize: 12,
                color: AppColors.textSecondary,
                height: 1.35,
              ),
              children: [
                const TextSpan(
                  text: '•  ',
                  style: TextStyle(
                    color: AppColors.primary,
                    fontWeight: FontWeight.w900,
                  ),
                ),
                ..._inlineSpans(line.trimLeft().substring(2)),
              ],
            ),
          ),
        );
        continue;
      }
      // Párrafo plano
      children.add(
        RichText(
          text: TextSpan(
            style: const TextStyle(
              fontSize: 12,
              color: AppColors.textSecondary,
              height: 1.35,
            ),
            children: _inlineSpans(line),
          ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: children,
    );
  }
}
