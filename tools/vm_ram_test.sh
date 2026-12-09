#!/usr/bin/env bash
# vm_ram_test.sh - Prueba de fuga de RAM de AniMaple en la VM Windows11.
#
# Mide WorkingSet / PrivateSet / Handles / Threads tras cada ciclo de
# abrir-cerrar episodio. La fuga esperada (sin el fix de dispose) es un
# crecimiento lineal de PrivateSet de ~30-40 MB por ciclo.
#
# Requiere: VM Windows11 corriendo, usuario logueado, qemu-guest-agent activo.
#
# Uso:
#   ./vm_ram_test.sh              # 3 ciclos
#   ./vm_ram_test.sh 5            # 5 ciclos

set -uo pipefail

VM=Windows11
CYCLES=${1:-3}
URI=qemu:///system
OUT=/tmp/animaple_vm_ram.csv

agent() {
  sudo -n virsh -c "$URI" qemu-agent-command "$VM" "$1" 2>/dev/null
}

# Ejecuta PowerShell en la VM y devuelve stdout.
winps() {
  local ps=$1 pid res done
  pid=$(agent "$(python3 -c '
import json,sys
ps=sys.argv[1]
print(json.dumps({"execute":"guest-exec","arguments":{
  "path":"C:\\\\Windows\\\\System32\\\\WindowsPowerShell\\\\v1.0\\\\powershell.exe",
  "arg":["-NoProfile","-NonInteractive","-Command",ps],
  "capture-output":True}}))
' "$ps")" | python3 -c 'import json,sys; print(json.load(sys.stdin)["return"]["pid"])' 2>/dev/null)
  [[ -z ${pid:-} ]] && return 1
  for _ in $(seq 1 120); do
    sleep 1
    res=$(agent "{\"execute\":\"guest-exec-status\",\"arguments\":{\"pid\":$pid}}")
    done=$(echo "$res" | python3 -c 'import json,sys; print(json.load(sys.stdin)["return"].get("exited",False))' 2>/dev/null)
    if [[ $done == True ]]; then
      echo "$res" | python3 -c '
import json,sys,base64
d=json.load(sys.stdin)["return"]
o=d.get("out-data","")
e=d.get("err-data","")
if o: print(base64.b64decode(o).decode("utf-8","replace"),end="")
if e: print("[stderr]",base64.b64decode(e).decode("utf-8","replace"),end="")
'
      return 0
    fi
  done
  return 1
}

# Devuelve "ws priv handles threads" del proceso animaple.
snapshot() {
  winps 'Get-Process animaple -ErrorAction SilentlyContinue | ForEach-Object { "{0} {1} {2} {3}" -f [math]::Round($_.WorkingSet64/1MB,1), [math]::Round($_.PrivateMemorySize64/1MB,1), $_.HandleCount, $_.Threads.Count }' | tr -d '\r' | head -1
}

# Envía una tecla a la VM.
sendkey() {
  sudo -n virsh -c "$URI" send-key "$VM" "$@" >/dev/null 2>&1
}

# Clic en coordenadas absolutas de la pantalla de la VM (1024x768).
# Usa la API de Windows para mover el ratón y hacer clic.
click_at() {
  local x=$1 y=$2
  winps "Add-Type -TypeDefinition 'using System;using System.Runtime.InteropServices;public class M{[DllImport(\"user32.dll\")]public static extern bool SetCursorPos(int x,int y);[DllImport(\"user32.dll\")]public static extern void mouse_event(uint f,uint dx,uint dy,uint d,int e);public static void Click(int x,int y){SetCursorPos(x,y);System.Threading.Thread.Sleep(150);mouse_event(0x02,0,0,0,0);System.Threading.Thread.Sleep(80);mouse_event(0x04,0,0,0,0);}}'; [M]::Click($x,$y)" >/dev/null
}

echo "=== AniMaple RAM test en VM $VM ==="
echo "ciclos: $CYCLES"
echo

# --- Estado inicial ---------------------------------------------------------
echo "[0] Asegurando que AniMaple está corriendo..."
if ! snapshot | grep -q .; then
  winps "Start-Process 'C:\\Users\\Maple\\AppData\\Local\\AniMaple\\animaple.exe'" >/dev/null
  sleep 14
fi

BASE=$(snapshot)
if [[ -z $BASE ]]; then
  echo "ERROR: AniMaple no está corriendo en la VM." >&2
  exit 1
fi
echo "  baseline: ws=$(echo "$BASE"|cut -d' ' -f1) priv=$(echo "$BASE"|cut -d' ' -f2) handles=$(echo "$BASE"|cut -d' ' -f3) threads=$(echo "$BASE"|cut -d' ' -f4)"
echo "timestamp,ciclo,ws_mb,priv_mb,handles,threads" > "$OUT"
echo "$(date -Iseconds),0,$(echo "$BASE"|tr ' ' ',')" >> "$OUT"

# --- Ciclos -----------------------------------------------------------------
for ((i = 1; i <= CYCLES; i++)); do
  echo
  echo "[$i] Abriendo episodio..."
  # Coordenadas del primer episodio en la lista (ajustar si cambia el layout).
  click_at 512 400
  sleep 12

  S=$(snapshot)
  echo "  con video: ws=$(echo "$S"|cut -d' ' -f1) priv=$(echo "$S"|cut -d' ' -f2)"
  echo "$(date -Iseconds),$i-video,$(echo "$S"|tr ' ' ',')" >> "$OUT"

  echo "  Cerrando episodio..."
  sendkey KEY_ESC
  sleep 6

  S=$(snapshot)
  echo "  cerrado:   ws=$(echo "$S"|cut -d' ' -f1) priv=$(echo "$S"|cut -d' ' -f2) handles=$(echo "$S"|cut -d' ' -f3) threads=$(echo "$S"|cut -d' ' -f4)"
  echo "$(date -Iseconds),$i-cerrado,$(echo "$S"|tr ' ' ',')" >> "$OUT"
done

echo
echo "=== RESUMEN ==="
python3 - "$OUT" <<'PY'
import csv, sys
rows = list(csv.DictReader(open(sys.argv[1])))
closed = [r for r in rows if r['ciclo'].endswith('cerrado')]
base = [r for r in rows if r['ciclo'] == '0']
if base and closed:
    b = float(base[0]['priv_mb'])
    print(f"PrivateSet baseline: {b:.1f} MB")
    for r in closed:
        v = float(r['priv_mb'])
        print(f"  tras {r['ciclo']}: {v:.1f} MB  (delta {v-b:+.1f})")
    last = float(closed[-1]['priv_mb'])
    print()
    if last - b > 60:
        print(f">>> FUGA CONFIRMADA: +{last-b:.1f} MB en {len(closed)} ciclos")
    elif last - b > 20:
        print(f">>> Posible fuga leve: +{last-b:.1f} MB")
    else:
        print(">>> Sin fuga significativa")
PY
echo
echo "CSV: $OUT"
