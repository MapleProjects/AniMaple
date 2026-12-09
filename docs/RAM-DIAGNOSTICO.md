# AniMaple — Diagnóstico de consumo de RAM

Fecha: 2026-12-09
Build medido: `flutter build linux --release` (v2.1.4+61)
Equipo: Dell G15 5511, CachyOS + Hyprland, iGPU Intel + dGPU RTX 3050

> **Nota de alcance.** El problema reportado por el usuario es en **Windows**.
> Las mediciones de este documento son de Linux porque es la plataforma donde
> se puede instrumentar directamente. El fix principal (fuga de libmpv en
> `dispose()`) está en código compartido `MediaKitAppPlayer`, que es la
> implementación que usan Windows y Linux por igual, así que aplica a ambos.
> Falta confirmar la magnitud en Windows con `tools/memprobe.ps1`.

## Resumen ejecutivo

El consumo de ~700 MB en la interfaz principal **no viene del código Dart**.
Viene de que el entorno de Hyprland fuerza PRIME offload a la dGPU NVIDIA
para **todas** las aplicaciones, incluidas las que no renderizan 3D.

Medido en el mismo binario, misma sesión, misma navegación:

| Métrica | Con offload (dGPU) | Sin offload (iGPU) | Delta |
|---|---|---|---|
| RSS al arrancar | 344 MB | 253 MB | **+91 MB** |
| RSS tras navegar | 415 MB | 273 MB | **+142 MB** |
| PSS tras navegar | 264 MB | 222 MB | **+42 MB** |
| Stack NVIDIA (PSS) | 94.6 MB | 37.7 MB | **+56.9 MB** |
| Heap de Dart | 26.4 MB | 26.9 MB | ~0 |
| libapp.so | 8.2 MB | 8.2 MB | 0 |
| Caché de imágenes | 6.7 MB / 60 ent | 6.7 MB / 60 ent | 0 |

El heap de Dart y el código de la app son idénticos en ambos casos. La
diferencia es el driver de GPU.

## Causa raíz

`~/.config/hypr/custom/env.lua` líneas 15-17:

```lua
hl.env("__NV_PRIME_RENDER_OFFLOAD", "1")
hl.env("__GLX_VENDOR_LIBRARY_NAME", "nvidia")
hl.env("__VK_LAYER_NV_optimus", "NVIDIA_only")
```

`hl.env` aplica al **entorno del compositor**, así que todo proceso hijo
hereda el offload. Verificado en `/proc/PID/environ` de AniMaple:

```
__NV_PRIME_RENDER_OFFLOAD=1
__GLX_VENDOR_LIBRARY_NAME=nvidia
__VK_LAYER_NV_optimus=NVIDIA_only
```

Consecuencia: AniMaple carga `libnvidia-eglcore`, `libnvidia-glcore`,
`libnvidia-gpucomp`, `libnvidia-allocator`, `libLLVM` y asigna buffers en
`/dev/nvidiactl`. Eso son ~57 MB de PSS y ~91 MB de RSS que una app de
interfaz no necesita.

Además el consumo **crece más rápido** con la dGPU: cada superficie nueva
(pestaña, carrusel, portada) asigna buffers en `/dev/nvidiactl` que no se
devuelven al sistema. De 344 a 415 MB navegando (+71 MB) frente a 253 a
273 MB en iGPU (+20 MB).

## Por qué no es el código de la app

Verificado con `MAPLE_MINIMAL` (arranca un `MaterialApp` vacío, sin UI):

- Motor Flutter puro + dGPU: **256 MB RSS / 183 MB PSS**
- App completa + dGPU: **344 MB RSS / 242 MB PSS**

La app añade ~88 MB sobre el piso del motor, y de esos la mayor parte es el
stack NVIDIA que ya arrastra el motor.

Componentes descartados con datos:

- **Caché de imágenes**: 60 entradas / 6.7 MB, límite 60 ent / 32 MB.
  `liveImageCount` entre 10 y 26, sin crecimiento sostenido. No hay fuga.
- **Heap de Dart**: 26 MB estable. No crece al navegar.
- **`CoverPaletteStore`**: cachea por URL, sin fugas.
- **`AmbientBackdrop`**: rasteriza la aurora una vez a 480x270 y la reusa.
  El grano es una textura de 256x256 compartida estáticamente.
- **`IndexedStack`**: ya usa `_visitedTabs` para no construir pestañas no
  visitadas, y `TickerMode` para detener animaciones ocultas.

## Herramientas de diagnóstico disponibles

### `tools/memprobe.sh` (Linux)

Mide RSS/PSS/USS y desglosa por mapping vía `/proc/PID/smaps`. Es la
herramienta que reveló el problema: agrupa por nombre de mapping y muestra
que `/dev/nvidiactl` y las libs `nvidia*` dominan el consumo.

```bash
./tools/memprobe.sh                 # mide el proceso en curso
./tools/memprobe.sh -d 300 -i 2     # 300 s cada 2 s
./tools/memprobe.sh -l              # lanza la app y mide
```

Salida: `/tmp/animaple_memprobe.csv` y `/tmp/animaple_memprobe_smaps.txt`.

### `tools/memprobe_gpu.sh` (nuevo)

Compara el mismo binario con y sin PRIME offload, navegando las pestañas.
Es el test que aísla entorno vs código.

```bash
./tools/memprobe_gpu.sh             # 2 rondas de navegación
./tools/memprobe_gpu.sh -n 3        # 3 rondas
```

### `tools/memprobe.ps1` (Windows)

Equivalente para Windows: WorkingSet/PrivateSet/PagedMemory + desglose por
módulo cargado. Útil para ver si el problema se replica con ANGLE/D3D.

### `tools/memprobe_analyze.py`

Analiza el CSV de memprobe y detecta fugas por pendiente de regresión y
crecimiento monótono.

```bash
python3 tools/memprobe_analyze.py /tmp/animaple_memprobe.csv
```

### `MemoryTelemetry` (`lib/services/memory_telemetry.dart`)

Telemetría en proceso, escribe a `player.log` con prefijo `[MEM]`.

Antes solo se activaba al crear el reproductor, así que el consumo de la
interfaz principal no quedaba registrado. Ahora arranca en `main()`.

Qué registra:

- `[MEM][START]` — arranque, modo de build
- `[MEM][MARK]` — puntos de control con etiqueta libre (`mark('tab 1 montada')`)
- `[MEM]` — muestreo periódico con RSS, delta y pico por fase
- `[MEM][PHASE]` — cambio de fase (`startup`, `playback`, `idle`)
- `[MEM][SUMMARY]` — resumen por fase

Métricas del motor incluidas en cada línea:

- `imgCache=Nent/NKB` — entradas y bytes en la caché de imágenes
- `live=N` — imágenes vivas ahora mismo (detecta ImageStreams sin liberar)
- `pending=N` — decodificaciones en curso
- `limit=Nent/NKB` — presupuesto configurado
- `frames=true/false` — si el scheduler está produciendo frames

Activar en release:

```bash
flutter build linux --release --dart-define=MAPLE_MEMPROBE=true
```

En debug y profile se activa sola.

### `MAPLE_MINIMAL`

Arranca un `MaterialApp` vacío para medir el piso del motor Flutter sin la
interfaz. Sirve para saber cuánto pesa la app sobre el motor.

```bash
flutter build linux --release --dart-define=MAPLE_MINIMAL=true
```

### VM Service (build profile)

Para separar heap de Dart de memoria externa:

```bash
flutter build linux --profile
./build/linux/x64/profile/bundle/animaple
# anota la URL del VM service del log
curl -s "http://127.0.0.1:PORT/TOKEN/getMemoryUsage?isolateId=isolates/N" | python3 -m json.tool
```

Devuelve `heapUsage`, `heapCapacity` y `externalUsage`. En las mediciones
`externalUsage` fue 0 y `heapUsage` 17-26 MB, confirmando que el heap de
Dart no es el problema.

## Fix aplicado

El escritorio ya sigue el patrón "offload global + wrappers `intel-run` por
app". La configuración del 2026-09-20 lo deja explícito:

```
~/.local/bin/Telegram  → intel-run /usr/bin/Telegram
~/.local/bin/vivaldi   → iHD + flags de aceleración
~/.local/bin/zapzap    → intel-run
Steam                  → intel-run (steam-exfat-fix-launch)
Caelestia Shell        → intel-run
```

**AniMaple era la única app de escritorio sin wrapper.** Ese era el hueco.

Añadido:

- `~/.local/bin/animaple` → `exec ~/.local/bin/intel-run /usr/bin/animaple "$@"`
- `~/.local/share/applications/animaple.desktop` → `Exec` apunta al wrapper,
  `PrefersNonDefaultGPU=false`

No se tocó `env.lua`: el offload global se mantiene para juegos y emuladores,
que es para lo que se diseñó.

### Resultado medido

| Escenario | RSS arranque | RSS tras navegar |
|---|---|---|
| Antes (dGPU por offload global) | 344 MB | 415 MB |
| Después (iGPU por wrapper) | 258 MB | 259 MB |

Reducción: **-86 MB al arrancar, -156 MB tras navegar**. El crecimiento al
navegar pasa de +71 MB a +1 MB.

## Bug de video encontrado y corregido

Síntoma: el video "no cargaba". En realidad decodificaba bien
(`[PLAYING] true`, `1920x1080`) pero la pantalla quedaba negra.

Causa: la sesión del 2026-12-08 19:09 cambió `hwdec` de `auto-safe` a `vaapi`
fijo en `app_player.dart`. Con el offload global activo, VAAPI decodifica en
la iGPU Intel pero el contexto GL renderiza en la NVIDIA. No hay interop entre
ambas rutas, así que la textura sale negra.

Corregido: `hwdec` vuelve a `auto-safe` en Linux. mpv elige la ruta válida
según la GPU activa:

| GPU | pixelformat elegido | Video |
|---|---|---|
| iGPU Intel | `vaapi` | se ve |
| dGPU NVIDIA | `cuda` | se ve |

Verificado con capturas en ambos casos.

## FUGA PRINCIPAL: libmpv nunca se liberaba

Esta es la causa del consumo alto en la interfaz principal, y aplica a
Windows y Linux por igual.

### El bug

`MediaKitAppPlayer.dispose()` solo hacía:

```dart
_player.pause();
_player.stop();
```

Nunca llamaba a `_player.dispose()`, y `_instance` (el singleton) nunca se
anulaba. Consecuencia: al cerrar un episodio, libmpv seguía vivo con todo lo
que había reservado — caché de demuxer, contextos de decodificación y el pool
de superficies de video.

En Windows esas superficies son texturas D3D11 de varios MB cada una, así que
el coste por ciclo es mayor que en Linux.

Esto explica exactamente el síntoma reportado: *"consume mucha RAM incluso en
la interfaz principal, si no tiene un reproductor cargado no debería pasar"*.
El reproductor **sí seguía cargado**: era un singleton que nunca se liberaba.

### Prueba

Test de 3 ciclos abrir episodio → cerrar, midiendo RSS tras cada cierre:

| Ciclo | Sin fix | Con fix |
|---|---|---|
| inicio | 256 MB | 253 MB |
| 1 cerrado | 374 MB | 357 MB |
| 2 cerrado | **419 MB** | 356 MB |
| 3 cerrado | **485 MB** | 361 MB |

Sin fix: **+111 MB en 3 ciclos**, crecimiento lineal (~37 MB por ciclo).
Con fix: estable en ~357-361 MB.

### El fix

En `lib/services/app_player.dart`:

```dart
try {
  unawaited(_player.dispose());
} catch (_) {}
_cleanDiskCache();
if (identical(_instance, this)) _instance = null;
```

`Player.dispose()` dispara `platform.release`, que es lo que hace que el
`VideoController` quite sus listeners y libere la textura. Anular `_instance`
es obligatorio porque los campos son `late final`: tras liberar libmpv la
instancia queda inservible y `create()` debe construir una nueva.

También se cambió `_videoWidgetKey` de `static` a campo de instancia. Con la
clave compartida, si la página anterior aún no se había desmontado cuando
montaba la siguiente, Flutter lanzaba "Duplicate GlobalKey".

### Coste

Cada apertura de episodio ahora inicializa libmpv (~200-500 ms). Es el precio
de liberar 100-400 MB por sesión.

## Corrección de una afirmación errónea

Durante el diagnóstico afirmé que la versión instalada (`/usr/lib/animaple/`,
2026-11-07) mostraba video negro. **Es falso.** Verificado lanzándola con
`intel-run`: el video se ve correctamente.

| | Instalado (7-nov) | Build actual (9-dic) |
|---|---|---|
| Video | se ve | se ve |
| Decodificación | `yuv420p10` (software) | `vaapi` (hardware) |
| RSS en reposo | 258 MB | 258 MB |

La captura que tomé antes parecía negra porque se hizo antes de que el video
empezara a renderizar. El error fue de método: no esperé suficiente.

La diferencia real entre ambas versiones es la ruta de decodificación
(software vs hardware), no la visibilidad.

## Sobre el "bug de layout"

También lo describí como bug y **no lo es**. La página de episodio ocupa
~500 px de una ventana de 1078 px porque el contenido es corto: video 16:9,
botones de navegación, selector de servidores, sinopsis y lista de episodios.
El resto es espacio vacío sobre el fondo de la app, no un fallo de render.

Cambio aplicado igualmente en `_buildWideLayout`: `CrossAxisAlignment.start`
→ `stretch`. No cambia nada visualmente con contenido corto, pero evita un
desbordamiento real cuando la sinopsis o la lista de episodios superan el
alto de la ventana (con `start` el `Row` crecía con el contenido y podía
exceder el `Scaffold`; con `stretch` la columna derecha hace scroll).

## Pendiente

- Reinstalar el build actual para tener decodificación por hardware
  (`vaapi`) en lugar de software (`yuv420p10`). No es un bug, es rendimiento.
- Medir en Windows con `memprobe.ps1` para confirmar que el patrón de RAM
  no se repite con ANGLE/D3D.

## Verificación del fix

```bash
# 1. Aplicar el cambio en env.lua y recargar Hyprland
hyprctl reload

# 2. Confirmar que el proceso ya no hereda el offload
pgrep -x animaple | head -1 | xargs -I{} tr '\0' '\n' < /proc/{}/environ | grep -i nvidia
# (no debe devolver nada)

# 3. Medir
./tools/memprobe_gpu.sh
```

Objetivo: RSS en reposo por debajo de 280 MB y crecimiento menor a 25 MB
al navegar todas las pestañas.

## Pendiente / siguientes pasos

- Aplicar el cambio de `env.lua` (requiere confirmación: afecta a todo el
  escritorio, no solo a AniMaple).
- Revisar si el `raster cache` de Flutter se puede acotar. La memoria `anon`
  crece de 34 a 44 MB al navegar; es caché de rasterizado de Skia.
- Medir en Windows con `memprobe.ps1` para ver si el patrón se repite con
  ANGLE/D3D (esperado: no, porque no hay PRIME ahí).

## Hallazgos específicos de Windows

Analizado el log real de la instalación Windows
(`C:\Users\Maple\AppData\Local\AniMaple\player.log`, 2026-11-08):

### 1. Aceleración por hardware rota

```
[MPV][libmpv_render/dxva2-egl][error] Failed to create EGL surface
[VIDEO_PARAMS] ... pixelformat=p010
```

`p010` es decodificación **por software** de 10 bits. Si `d3d11va` funcionara,
el pixelformat sería `d3d11`. La creación de la superficie EGL falla, así que
mpv cae a software: más CPU y más RAM por frame decodificado.

Causa probable: conflicto entre el contexto ANGLE que usa Flutter
(`libEGL.dll` / `libGLESv2.dll`) y el que intenta crear libmpv para su
render. Es un problema conocido de media_kit en Windows.

### 2. Log por frame (ya corregido en el código actual)

El log de Windows tiene 189 líneas, de las cuales **161 son
`MediaKitAppPlayer.buildView`** — el 85%. `buildView()` se invoca en cada
rebuild del árbol, y cada línea hacía `writeAsStringSync(flush: true)`, es
decir I/O síncrono en el hilo de UI en cada frame.

El código actual ya no registra en `buildView()` (ver el comentario en
`app_player.dart`), y `_log()` ahora acumula en un buffer y vuelca cada 2 s.

### 3. DLLs cargadas

| DLL | Tamaño |
|---|---|
| `libmpv-2.dll` | 29.7 MB |
| `flutter_windows.dll` | 21.3 MB |
| `libGLESv2.dll` (ANGLE) | 7.4 MB |
| `d3dcompiler_47.dll` | 4.9 MB |
| `vk_swiftshader.dll` | 4.8 MB |

`vk_swiftshader.dll` es un renderizador Vulkan **por software**. Su presencia
no implica que se use, pero si Flutter cae a él el consumo se dispara.

## Cómo medir en Windows

```powershell
# 1. Compilar
flutter build windows --release

# 2. Medir la app en ejecución (interfaz principal, sin video)
powershell -NoProfile -ExecutionPolicy Bypass -File tools\memprobe.ps1 -DurationSecs 120

# 3. Medir con ciclos de video para reproducir la fuga
#    Abrir un episodio, cerrarlo, repetir 3 veces y comparar WorkingSet
```

Métricas a vigilar en el CSV:

- `WorkingSet` — lo que ve el Administrador de tareas
- `PrivateSet` — memoria privada real (la que importa para fugas)
- `Handles` — si crece sin parar hay handles sin cerrar
- `Threads` — si crece, hay hilos de decodificación sin liberar

Criterio de éxito: tras 3 ciclos abrir/cerrar episodio, `PrivateSet` debe
volver al valor inicial ±20 MB.

## Medición en la VM Windows 11 (2026-12-09)

VM `Windows11` (qemu:///system), 16 GB RAM, 8 vCPU, Windows 11 build 26100.
Control por: SSH sin contraseña (192.168.122.237, usuario Maple) y
qemu-guest-agent. Arranque de apps en la sesión interactiva vía
`schtasks /ru Maple /it`. Capturas por `virsh screenshot`. Clics por
`virsh qemu-monitor-command input-send-event` (sin parámetro `device`, que
falla con "not bound to a QemuConsole").

### Escenario: interfaz principal, sin video

| Página | WorkingSet | PrivateSet | CPU |
|---|---|---|---|
| Catálogo (sin carrusel) | 471-473 MB estable | 569 MB | 0 ms/s |
| Inicio (con carrusel) | 500-871 MB, picos | 570-985 MB | **2700-4300 ms/s** |

Los picos del Inicio ocurren **cada 9 s exactos**, que es el
`Timer.periodic(_rotation)` del `_HeroCarousel`. Cada rotación añade
~145-215 MB de WorkingSet temporal y consume ~3 segundos de CPU por segundo.

En Catálogo (mismo `AmbientBackdrop`, mismo grano, pero sin carrusel) el
consumo es plano y la CPU es 0. El coste está en la animación del carrusel.

### El mismo código en Linux

| Página | RSS |
|---|---|
| Catálogo | 256 MB plano |
| Inicio (carrusel rotando) | 244-257 MB plano |

Sin picos y sin consumo de CPU apreciable. El mismo Dart, el mismo
`PageView`, el mismo `AmbientBackdrop`.

### Factor diferencial: la VM no tiene GPU

```
Adaptador: Red Hat QXL controller
AdapterRAM: 0
```

Con `AdapterRAM=0` Windows no tiene aceleración: usa `d3d10warp.dll`
(rasterizador por software). Se confirma que el proceso carga
`d3d10warp.dll` (5.69 MB) y que el coste de la animación se paga en CPU.

**Conclusión provisional:** los picos del carrusel son, al menos en buena
parte, un artefacto del rasterizado por software de la VM. No se puede
afirmar que ocurran igual en un Windows con GPU real.

### Intento descartado: RepaintBoundary

Se probó añadir `RepaintBoundary` al `AmbientBackdrop` y al carrusel para
aislar capas. **No funcionó y empeoró el consumo en este entorno:**

| Estado | Catálogo | Inicio |
|---|---|---|
| Sin RepaintBoundary | 234 MB | 500-871 MB (picos) |
| Con RepaintBoundary | 473 MB | 723-871 MB (picos) |

Cada `RepaintBoundary` crea una superficie offscreen; con rasterizado por
software esa superficie es un bitmap en RAM. Revertido.

### Pendiente de confirmar en Windows con GPU

1. Medir el mismo escenario con `tools\memprobe.ps1` en el equipo real.
   Si los picos cada 9 s también aparecen, el carrusel necesita cambios
   (por ejemplo, precargar las 5 imágenes del hero antes de rotar, o
   reducir `fadeInDuration`).
2. La fuga de `dispose()` (sección FUGA PRINCIPAL) sí está confirmada por
   código y medida en Linux; falta su magnitud exacta en Windows.

## CAUSA PRINCIPAL EN WINDOWS: el grano de papel del fondo

Medido en la VM Windows 11 con instrumentación por componente
(`MemoryProbe` + `DiagFlags`), build release, interfaz principal sin video.

### Desglose del arranque

```
main() tras ensureInitialized      →  63 MB
DL: tras _ensureRoot              → 132 MB   (+69, path_provider)
DownloadService.init completo     → 137 MB   (+74)
[3 s después, UI construida]      → 615 MB   (+478)  ← el salto real
```

### Aislamiento por componente

| Configuración | WorkingSet estable |
|---|---|
| Motor Flutter vacío (`MAPLE_MINIMAL`) | **89 MB** |
| App completa (baseline) | 459-481 MB |
| Sin `AmbientBackdrop` completo | 255 MB |
| **Sin grano de papel** | **264 MB** |
| Sin aurora | 404 MB |
| Home vacío (solo shell) | 278 MB |

**El grano de papel cuesta ~200 MB.** La aurora solo ~60 MB.

### Por qué

`_GrainPainter` pintaba un `CustomPaint` a pantalla completa con:

```dart
Paint()
  ..blendMode = BlendMode.overlay
  ..shader = ui.ImageShader(grain, TileMode.repeated, TileMode.repeated, matrix)
```

Un `ImageShader` repetido con `BlendMode.overlay` sobre toda la ventana obliga
al compositor a crear una superficie del tamaño de la pantalla y mezclar
píxel a píxel. Sin `RepaintBoundary`, eso ocurre en **cada frame**. Con
rasterizado por software (la VM no tiene GPU: `AdapterRAM=0`, usa
`d3d10warp.dll`) el coste es memoria y CPU reales.

### Fix aplicado

El grano se hornea dentro de la misma textura de la aurora, en
`_renderAurora()`. Se dibuja una sola vez al generar la textura, no en el
bucle de render. Se eliminó `_GrainPainter` y el `CustomPaint`.

Resultado medido:

| | Antes | Después |
|---|---|---|
| WorkingSet estable | 459-481 MB | **270-284 MB** |
| PrivateSet | 570 MB | 270 MB |

**-190 MB.** El aspecto visual se mantiene (verificado con captura).

### Lo que NO se pudo eliminar: picos del carrusel

El `_HeroCarousel` rota cada 9 s con `animateToPage`. En la VM eso produce
picos de +200-400 MB que vuelven al valor base:

| Configuración | Pico |
|---|---|
| Con animación | 665-707 MB |
| Sin animación (`jumpToPage`) | 294 MB |
| Sin carrusel | sin picos |

Probado y descartado como causa: `ClipRRect` del carrusel (665-707 con y sin),
`RepaintBoundary` en el carrusel, `RepaintBoundary` en los pósters.

Es la composición de dos páginas del `PageView` durante 520 ms con
rasterizado por software. **No se puede confirmar que ocurra en un Windows
con GPU real**; en Linux el mismo código no tiene picos (248-254 MB plano).

### Herramientas añadidas

- `lib/services/memory_probe.dart` — `GetProcessMemoryInfo` por FFI en
  Windows (WorkingSet, PrivateUsage, PagefileUsage) + estadísticas de la
  caché de imágenes.
- `lib/services/diag_flags.dart` — banderas en `diag_flags.json` para apagar
  componentes sin recompilar: `disableBackdrop`, `disableGrain`,
  `disableAurora`, `disableCarousel`, `carouselNoAnimation`,
  `carouselNoClip`, `disablePosterRepaintBoundary`, `emptyHome`.
- `MemoryTelemetry` ahora arranca en `main()` y marca cada paso del arranque
  (`DL: tras _ensureRoot`, etc.) con el consumo exacto.
- `tools/vm_ram_test.sh` — ciclos automatizados en la VM.

Para diagnosticar en el equipo real:

```powershell
flutter build windows --release --dart-define=MAPLE_MEMPROBE=true
# instalar, luego:
powershell -File tools\memprobe.ps1 -DurationSecs 120
# y revisar %LOCALAPPDATA%\AniMaple\player.log (líneas [MEM])
```

## Estado final (2026-12-09)

### Verificado en la VM Windows 11

| Métrica | Antes | Después |
|---|---|---|
| WorkingSet estable (interfaz) | 459-481 MB | **270-284 MB** |
| PrivateSet | 570 MB | 270 MB |
| Picos del carrusel | 665-707 MB | 448-507 MB |

### Verificado en Linux

| Métrica | Valor |
|---|---|
| RSS estable (interfaz, carrusel rotando) | 252-258 MB |
| Picos | ninguno |

### Fixes aplicados

1. **Fuga de libmpv** (`app_player.dart`): `dispose()` ahora llama a
   `_player.dispose()` y anula el singleton. Probado: sin fix +111 MB en 3
   ciclos abrir/cerrar episodio; con fix estable.
2. **Grano de papel** (`ambient_backdrop.dart`): horneado en la textura de la
   aurora en vez de pintarse por frame. -190 MB en Windows.
3. **Video negro con dGPU** (`app_player.dart`): `hwdec` de `vaapi` a
   `auto-safe`. Con offload NVIDIA, VAAPI decodificaba en Intel y GL
   renderizaba en NVIDIA, sin interop.
4. **AniMaple en iGPU** (`~/.local/bin/animaple` + desktop override): sigue el
   patrón del resto de apps de escritorio. -156 MB en Linux.

### Pendiente de verificar en hardware real

Los picos del carrusel cada 9 s. En la VM son un artefacto del rasterizado
por software (sin GPU: `AdapterRAM=0`, `d3d10warp.dll`). En Linux no ocurren.
Requiere medir con `tools\memprobe.ps1` en un Windows con GPU.
