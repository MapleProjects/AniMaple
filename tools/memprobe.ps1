# memprobe.ps1 - Instrumentador de memoria para AniMaple en Windows.
#
# Mide el consumo del proceso AniMaple desglosado por tipo de memoria y por
# modulo cargado, para localizar de donde sale el consumo.
#
# Uso:
#   powershell -NoProfile -ExecutionPolicy Bypass -File memprobe.ps1
#   powershell ... -File memprobe.ps1 -DurationSecs 300 -IntervalSecs 2
#   powershell ... -File memprobe.ps1 -Launch          # lanza la app primero
#
# Salida: CSV en %LOCALAPPDATA%\AniMaple\memprobe.csv
#         Resumen por modulo en %LOCALAPPDATA%\AniMaple\memprobe_modules.txt

param(
    [int]$DurationSecs = 180,
    [int]$IntervalSecs = 2,
    [switch]$Launch,
    [string]$ExePath = ""
)

$ErrorActionPreference = 'SilentlyContinue'

if ([string]::IsNullOrEmpty($ExePath)) {
    $ExePath = Join-Path $env:LOCALAPPDATA 'AniMaple\animaple.exe'
}
$outDir = Split-Path $ExePath -Parent
$csv = Join-Path $outDir 'memprobe.csv'
$modTxt = Join-Path $outDir 'memprobe_modules.txt'

function Get-ProcSnapshot {
    param([System.Diagnostics.Process]$P)
    $P.Refresh()
    [PSCustomObject]@{
        Timestamp   = (Get-Date).ToString('o')
        Pid         = $P.Id
        WorkingSet  = [math]::Round($P.WorkingSet64 / 1MB, 1)
        PrivateSet  = [math]::Round($P.PrivateMemorySize64 / 1MB, 1)
        PagedMemory = [math]::Round($P.PagedMemorySize64 / 1MB, 1)
        Virtual     = [math]::Round($P.VirtualMemorySize64 / 1MB, 1)
        Handles     = $P.HandleCount
        Threads     = $P.Threads.Count
        GdiObjects  = 0
        UserObjects = 0
        CpuSecs     = [math]::Round($P.TotalProcessorTime.TotalSeconds, 2)
    }
}

# --- Arranque opcional -------------------------------------------------------
if ($Launch) {
    if (-not (Test-Path $ExePath)) {
        Write-Error "No existe el ejecutable: $ExePath"
        exit 1
    }
    Write-Host "Lanzando $ExePath"
    Start-Process -FilePath $ExePath | Out-Null
    Start-Sleep -Seconds 4
}

$proc = Get-Process -Name animaple -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $proc) {
    Write-Error "AniMaple no esta en ejecucion. Usa -Launch o arrancalo a mano."
    exit 1
}

Write-Host "Midiendo PID $($proc.Id) durante $DurationSecs s cada $IntervalSecs s"
Write-Host "CSV: $csv"

# --- Bucle de muestreo -------------------------------------------------------
$rows = @()
$deadline = (Get-Date).AddSeconds($DurationSecs)
$first = $null
$peak = 0.0

while ((Get-Date) -lt $deadline) {
    $p = Get-Process -Id $proc.Id -ErrorAction SilentlyContinue
    if (-not $p) {
        Write-Host "El proceso termino."
        break
    }
    $snap = Get-ProcSnapshot -P $p
    if ($null -eq $first) { $first = $snap }
    if ($snap.WorkingSet -gt $peak) { $peak = $snap.WorkingSet }
    $rows += $snap
    Start-Sleep -Seconds $IntervalSecs
}

$rows | Export-Csv -Path $csv -NoTypeInformation -Encoding UTF8

# --- Resumen -----------------------------------------------------------------
$last = $rows[-1]
Write-Host ""
Write-Host "=== RESUMEN ==="
Write-Host ("Muestras          : {0}" -f $rows.Count)
Write-Host ("WorkingSet inicial: {0} MB" -f $first.WorkingSet)
Write-Host ("WorkingSet final  : {0} MB" -f $last.WorkingSet)
Write-Host ("WorkingSet pico   : {0} MB" -f $peak)
Write-Host ("PrivateSet final  : {0} MB" -f $last.PrivateSet)
Write-Host ("Virtual final     : {0} MB" -f $last.Virtual)
Write-Host ("Handles final     : {0}" -f $last.Handles)
Write-Host ("Threads final     : {0}" -f $last.Threads)
Write-Host ("Delta WorkingSet  : {0} MB" -f [math]::Round($last.WorkingSet - $first.WorkingSet, 1))

# --- Desglose por modulo cargado --------------------------------------------
# Los modulos con mayor delta de memoria privada suelen ser los culpables
# (libmpv, ANGLE, DLLs de Flutter, drivers de GPU).
$modLines = @()
$modLines += "=== MODULOS CARGADOS (ordenados por tamano en memoria) ==="
$modLines += ("{0,-45} {1,10} {2,10}" -f 'Modulo', 'SizeMB', 'BaseAddr')
$mods = $proc.Modules | Sort-Object -Property ModuleMemorySize -Descending
foreach ($m in $mods) {
    $mb = [math]::Round($m.ModuleMemorySize / 1MB, 2)
    $modLines += ("{0,-45} {1,10} {2,10}" -f $m.ModuleName, $mb, $m.BaseAddress)
}
$modLines += ""
$modLines += "=== TOP 10 POR MEMORIA ==="
foreach ($m in ($mods | Select-Object -First 10)) {
    $modLines += ("{0,-45} {1,10} MB" -f $m.ModuleName, [math]::Round($m.ModuleMemorySize / 1MB, 2))
}
$modLines | Out-File -FilePath $modTxt -Encoding UTF8
Write-Host ""
Write-Host "Desglose por modulo: $modTxt"
Get-Content $modTxt | Select-Object -First 20
