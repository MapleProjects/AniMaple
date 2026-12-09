#!/usr/bin/env bash
# memprobe.sh - Instrumentador de memoria para AniMaple en Linux.
#
# Mide RSS/PSS/USS del proceso y desglosa por mapping (/proc/PID/smaps), que es
# lo que permite ver de donde sale el consumo: heap de Dart, libmpv, buffers de
# GPU, texturas, etc.
#
# Uso:
#   ./tools/memprobe.sh                 # mide el proceso animaple en curso
#   ./tools/memprobe.sh -d 300 -i 2     # 300 s cada 2 s
#   ./tools/memprobe.sh -l              # lanza la app y mide
#
# Salida:
#   /tmp/animaple_memprobe.csv          serie temporal
#   /tmp/animaple_memprobe_smaps.txt    desglose por mapping al final

set -uo pipefail

DURATION=180
INTERVAL=2
LAUNCH=0
OUT_CSV=/tmp/animaple_memprobe.csv
OUT_SMAPS=/tmp/animaple_memprobe_smaps.txt

while getopts "d:i:lh" opt; do
  case $opt in
    d) DURATION=$OPTARG ;;
    i) INTERVAL=$OPTARG ;;
    l) LAUNCH=1 ;;
    h) sed -n '2,20p' "$0"; exit 0 ;;
    *) exit 1 ;;
  esac
done

find_pid() {
  # Solo procesos cuyo ejecutable sea realmente animaple (evita capturar el
  # shell que contiene la cadena en su linea de comandos).
  local pid
  for pid in $(pgrep -x animaple); do
    local exe
    exe=$(readlink -f "/proc/$pid/exe" 2>/dev/null)
    if [[ $exe == *animaple* ]]; then
      echo "$pid"
      return
    fi
  done
}

if [[ $LAUNCH -eq 1 ]]; then
  APP=$(command -v animaple || echo "$HOME/.local/bin/animaple")
  if [[ ! -x $APP ]]; then
    echo "No encuentro el binario animaple. Compila o pasa la ruta." >&2
    exit 1
  fi
  echo "Lanzando $APP"
  nohup "$APP" >/tmp/animaple_stdout.log 2>&1 &
  sleep 5
fi

PID=$(find_pid)
if [[ -z ${PID:-} ]]; then
  echo "AniMaple no esta en ejecucion. Usa -l o arrancalo a mano." >&2
  exit 1
fi

echo "Midiendo PID $PID durante ${DURATION}s cada ${INTERVAL}s"
echo "timestamp,rss_mb,pss_mb,uss_mb,swap_mb,threads,fds" > "$OUT_CSV"

read_mem() {
  local pid=$1
  local rss pss uss swap
  rss=$(awk '/^VmRSS:/{print $2}' "/proc/$pid/status" 2>/dev/null)
  swap=$(awk '/^VmSwap:/{print $2}' "/proc/$pid/status" 2>/dev/null)
  # PSS y USS requieren smaps_rollup (kernel >= 4.14)
  if [[ -r /proc/$pid/smaps_rollup ]]; then
    pss=$(awk '/^Pss:/{print $2}' "/proc/$pid/smaps_rollup" 2>/dev/null)
    uss=$(awk '/^Private_Clean:|^Private_Dirty:/{s+=$2} END{print s+0}' "/proc/$pid/smaps_rollup" 2>/dev/null)
  else
    pss=0; uss=0
  fi
  echo "${rss:-0} ${pss:-0} ${uss:-0} ${swap:-0}"
}

FIRST=""
PEAK=0
END=$((SECONDS + DURATION))
while (( SECONDS < END )); do
  if [[ ! -d /proc/$PID ]]; then
    echo "El proceso termino."
    break
  fi
  read -r rss pss uss swap <<< "$(read_mem "$PID")"
  threads=$(ls "/proc/$PID/task" 2>/dev/null | wc -l)
  fds=$(ls "/proc/$PID/fd" 2>/dev/null | wc -l)
  rss_mb=$(awk -v k="$rss" 'BEGIN{printf "%.1f", k/1024}')
  pss_mb=$(awk -v k="$pss" 'BEGIN{printf "%.1f", k/1024}')
  uss_mb=$(awk -v k="$uss" 'BEGIN{printf "%.1f", k/1024}')
  swap_mb=$(awk -v k="$swap" 'BEGIN{printf "%.1f", k/1024}')
  [[ -z $FIRST ]] && FIRST=$rss_mb
  awk -v a="$rss_mb" -v b="$PEAK" 'BEGIN{exit !(a>b)}' && PEAK=$rss_mb
  echo "$(date +%FT%T),$rss_mb,$pss_mb,$uss_mb,$swap_mb,$threads,$fds" >> "$OUT_CSV"
  sleep "$INTERVAL"
done

echo
echo "=== RESUMEN ==="
echo "RSS inicial : ${FIRST} MB"
echo "RSS pico    : ${PEAK} MB"
tail -1 "$OUT_CSV" | awk -F, '{printf "RSS final   : %s MB\nPSS final   : %s MB\nUSS final   : %s MB\nSwap final  : %s MB\nThreads     : %s\nFDs         : %s\n", $2,$3,$4,$5,$6,$7}'

# --- Desglose por mapping ----------------------------------------------------
# Agrupa smaps por nombre de mapping y suma PSS. Esto revela si el consumo esta
# en el heap anonimo (Dart), en libmpv, en buffers de GPU o en ficheros mapeados.
if [[ -r /proc/$PID/smaps ]]; then
  {
    echo "=== PSS POR MAPPING (top 30) ==="
    awk '
      /^[0-9a-f]+-[0-9a-f]+ / {
        name = $6
        for (i = 7; i <= NF; i++) name = name " " $i
        if (name == "") name = "[anon]"
        cur = name
      }
      /^Pss:/ { pss[cur] += $2 }
      END { for (n in pss) printf "%10.1f MB  %s\n", pss[n]/1024, n }
    ' "/proc/$PID/smaps" | sort -rn | head -30

    echo
    echo "=== PSS POR CATEGORIA ==="
    awk '
      /^[0-9a-f]+-[0-9a-f]+ / {
        name = $6
        for (i = 7; i <= NF; i++) name = name " " $i
        if (name ~ /^\[heap\]$/) cat = "heap_anon"
        else if (name ~ /^\[/) cat = "anon_otros"
        else if (name ~ /\.so/) cat = "librerias_so"
        else if (name ~ /\.(ttf|otf|ttc)$/) cat = "fuentes"
        else if (name ~ /\.(png|jpg|jpeg|webp|ico)$/) cat = "imagenes"
        else if (name ~ /^\/dev\/dri|drm|gpu/) cat = "gpu_driver"
        else if (name ~ /^\/memfd|dmabuf/) cat = "dmabuf_gpu"
        else if (name == "") cat = "anon_sin_nombre"
        else cat = "ficheros_otros"
        cur = cat
      }
      /^Pss:/ { pss[cur] += $2 }
      END { for (c in pss) printf "%10.1f MB  %s\n", pss[c]/1024, c }
    ' "/proc/$PID/smaps" | sort -rn
  } > "$OUT_SMAPS"
  echo
  echo "Desglose por mapping: $OUT_SMAPS"
  head -20 "$OUT_SMAPS"
fi
