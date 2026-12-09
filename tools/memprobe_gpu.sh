#!/usr/bin/env bash
# memprobe_gpu.sh - Compara el consumo de AniMaple con y sin PRIME offload.
#
# Por qué existe: en un portátil híbrido (iGPU Intel + dGPU NVIDIA) el
# compositor puede estar forzando __NV_PRIME_RENDER_OFFLOAD=1 para TODAS las
# aplicaciones. Una app Flutter de interfaz no necesita la dGPU, y renderizar
# ahí carga todo el stack del driver NVIDIA (~150 MB) más buffers en
# /dev/nvidiactl que crecen con cada superficie nueva.
#
# Este script arranca la app dos veces (con y sin offload), navega las
# pestañas y compara RSS/PSS. Si la diferencia es grande, el entorno es el
# culpable, no el código Dart.
#
# Uso:
#   ./tools/memprobe_gpu.sh                    # usa el bundle release
#   ./tools/memprobe_gpu.sh -b build/linux/x64/profile/bundle
#   ./tools/memprobe_gpu.sh -n 3               # 3 rondas de navegación

set -uo pipefail

BUNDLE="build/linux/x64/release/bundle"
ROUNDS=2
TAB_DELAY=3

while getopts "b:n:h" opt; do
  case $opt in
    b) BUNDLE=$OPTARG ;;
    n) ROUNDS=$OPTARG ;;
    h) sed -n '2,20p' "$0"; exit 0 ;;
    *) exit 1 ;;
  esac
done

if [[ ! -x "$BUNDLE/animaple" ]]; then
  echo "No existe $BUNDLE/animaple. Compila primero:" >&2
  echo "  flutter build linux --release" >&2
  exit 1
fi

OFFLOAD_VARS=(__NV_PRIME_RENDER_OFFLOAD __GLX_VENDOR_LIBRARY_NAME __VK_LAYER_NV_optimus)

rss() { awk '/^VmRSS:/{printf "%d", $2/1024}' "/proc/$1/status" 2>/dev/null; }
pss() { awk '/^Pss:/{printf "%d", $2/1024}' "/proc/$1/smaps_rollup" 2>/dev/null; }
cat_pss() {
  awk -v want="$1" '
    /^[0-9a-f]+-[0-9a-f]+ /{ n=$6; for(i=7;i<=NF;i++) n=n" "$i; if(n=="") n="anon"; cur=n }
    /^Pss:/{ if (want=="dart" && cur=="[anon:dart-heap]") s+=$2;
             else if (want=="gpu" && (cur ~ /nvidia|dri|dmabuf|memfd/)) s+=$2 }
    END{printf "%d", s/1024}' "/proc/$1/smaps" 2>/dev/null
}

# Localiza la ventana de AniMaple y devuelve "x y w h".
geometry() {
  hyprctl clients -j 2>/dev/null | python3 -c "
import json,sys
try:
    d=json.load(sys.stdin)
except Exception:
    sys.exit(1)
for c in d:
    if 'animaple' in c.get('class',''):
        x,y=c['at']; w,h=c['size']; print(x,y,w,h); break
" 2>/dev/null
}

click() { ydotool mousemove --absolute -x "$1" -y "$2" >/dev/null 2>&1; sleep 0.2; ydotool click 0xC0 >/dev/null 2>&1; sleep 0.2; }

# Navega las 5 pestañas del rail lateral. Requiere que la ventana esté en
# layout ancho (>800 px), donde el rail sustituye a la barra inferior.
navigate_tabs() {
  local geo
  geo=$(geometry)
  if [[ -z $geo ]]; then
    echo "  (no encuentro la ventana; salto la navegación)" >&2
    return
  fi
  read -r X Y W H <<< "$geo"
  local rail_x=$((X + 50))
  local first_y=$((Y + 190))
  local step=$(( (H - 380) / 4 ))
  local i
  for ((i = 0; i < 5; i++)); do
    click "$rail_x" $((first_y + step * i))
    sleep "$TAB_DELAY"
  done
}

run_case() {
  local label=$1
  shift
  pkill -x animaple 2>/dev/null
  sleep 2

  ( cd "$BUNDLE" && setsid env "$@" ./animaple >"/tmp/animaple_${label}.log" 2>&1 & )
  sleep 14

  local pid
  pid=$(pgrep -x animaple | head -1)
  if [[ -z ${pid:-} ]]; then
    echo "  $label: no arrancó" >&2
    return
  fi

  local r0 p0 d0 g0
  r0=$(rss "$pid"); p0=$(pss "$pid"); d0=$(cat_pss "$pid" dart); g0=$(cat_pss "$pid" gpu)
  printf "  %-10s inicio   rss=%4s pss=%4s dart=%3s gpu=%3s\n" "$label" "$r0" "$p0" "$d0" "$g0"

  local round
  for ((round = 1; round <= ROUNDS; round++)); do
    navigate_tabs
    printf "  %-10s ronda%-2s  rss=%4s pss=%4s dart=%3s gpu=%3s\n" \
      "$label" "$round" "$(rss "$pid")" "$(pss "$pid")" "$(cat_pss "$pid" dart)" "$(cat_pss "$pid" gpu)"
  done

  pkill -x animaple 2>/dev/null
  sleep 1
}

echo "=== AniMaple: dGPU (PRIME offload) vs iGPU ==="
echo "Bundle: $BUNDLE"
echo

echo "[1/2] Con PRIME offload (dGPU NVIDIA):"
run_case dgpu

echo
echo "[2/2] Sin PRIME offload (iGPU Intel):"
run_case igpu -u "${OFFLOAD_VARS[0]}" -u "${OFFLOAD_VARS[1]}" -u "${OFFLOAD_VARS[2]}"

echo
echo "Interpretación:"
echo "  Si 'dgpu' crece mucho más que 'igpu' al navegar, el culpable es el"
echo "  entorno (env.lua / variables PRIME), no el código de la app."
echo "  Revisa: ~/.config/hypr/custom/env.lua"
