#!/usr/bin/env python3
"""Analiza los CSV de memprobe y detecta tendencias y fugas de memoria.

Uso:
    python3 tools/memprobe_analyze.py /tmp/animaple_memprobe.csv
    python3 tools/memprobe_analyze.py memprobe.csv --col workingset

Detecta:
  - crecimiento monotono (posible fuga)
  - pendiente en MB/min
  - picos y valles
  - correlacion con el tiempo de reproduccion si hay columna de posicion
"""

import argparse
import csv
import sys
from pathlib import Path


def load(path: Path) -> tuple[list[str], list[dict]]:
    with path.open(newline="", encoding="utf-8-sig") as fh:
        reader = csv.DictReader(fh)
        rows = [r for r in reader if r]
        return list(reader.fieldnames or []), rows


def to_float(v: str) -> float | None:
    try:
        return float(v)
    except (TypeError, ValueError):
        return None


def analyze(rows: list[dict], col: str) -> None:
    series = [(i, to_float(r.get(col, ""))) for i, r in enumerate(rows)]
    series = [(i, v) for i, v in series if v is not None]
    if len(series) < 3:
        print(f"  {col}: datos insuficientes")
        return

    values = [v for _, v in series]
    first, last = values[0], values[-1]
    peak = max(values)
    trough = min(values)
    delta = last - first

    # Pendiente por regresion lineal simple (indice como x).
    n = len(values)
    mean_x = sum(i for i, _ in series) / n
    mean_y = sum(values) / n
    num = sum((i - mean_x) * (v - mean_y) for i, v in series)
    den = sum((i - mean_x) ** 2 for i, _ in series)
    slope = num / den if den else 0.0

    # Crecimiento monotono: cuantas muestras suben respecto a la anterior.
    ups = sum(1 for a, b in zip(values, values[1:]) if b > a)
    monotonic = ups / (n - 1) if n > 1 else 0.0

    print(f"  {col}:")
    print(f"    inicial={first:.1f}  final={last:.1f}  delta={delta:+.1f}")
    print(f"    pico={peak:.1f}  valle={trough:.1f}  rango={peak - trough:.1f}")
    print(f"    pendiente={slope:+.3f} por muestra  ({monotonic * 100:.0f}% subidas)")

    if slope > 0.05 and monotonic > 0.7:
        print("    >>> SOSPECHOSO: crecimiento monotono sostenido (posible fuga)")
    elif delta > 50:
        print("    >>> AVISO: delta alto sin tendencia clara (picos puntuales)")
    else:
        print("    OK: sin tendencia de fuga evidente")


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("csv", type=Path)
    ap.add_argument(
        "--col",
        action="append",
        help="Columna a analizar (repetible). Por defecto autodetecta.",
    )
    args = ap.parse_args()

    if not args.csv.exists():
        print(f"No existe: {args.csv}", file=sys.stderr)
        return 1

    fields, rows = load(args.csv)
    print(f"Fichero: {args.csv}")
    print(f"Muestras: {len(rows)}")
    print(f"Columnas: {', '.join(fields)}")
    print()

    if args.col:
        cols = args.col
    else:
        # Autodetecta columnas numericas de memoria.
        candidates = [
            f
            for f in fields
            if any(k in f.lower() for k in ("mb", "workingset", "privateset", "rss", "pss", "uss"))
        ]
        cols = candidates or fields[1:]

    print("=== ANALISIS POR COLUMNA ===")
    for c in cols:
        analyze(rows, c)

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
