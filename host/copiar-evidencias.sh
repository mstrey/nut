#!/bin/bash
# Copia os CSVs e logs/evidencias para o HD externo. Roda no HOST pelo timer nut-evidencias.
# Nunca apaga nada no destino e so grava com o HD montado de verdade.
set -uo pipefail

ORIGEM=${NUT_ORIGEM:-$(dirname "$(readlink -f "$0")")/../logs}
HD=${NUT_HD:-/mnt/storage}
DESTINO="$HD/nut-evidencias"

if ! mountpoint -q "$HD"; then
    echo "AVISO: $HD nao esta montado; nada foi copiado" >&2
    exit 1
fi
cd "$ORIGEM" && mkdir -p "$DESTINO/evidencias" || exit 1

copiados=0
falhas=0
shopt -s nullglob
for f in *.csv evidencias/*; do
    [ -f "$f" ] || continue
    d="$DESTINO/$f"
    [ -f "$d" ] && cmp -s "$f" "$d" && continue
    # Estes arquivos so crescem: origem menor que a copia indica perda de dados no cartao
    if [ -f "$d" ] && [ "$(stat -c %s "$f")" -lt "$(stat -c %s "$d")" ]; then
        echo "AVISO: $f esta menor que a copia; copia mantida" >&2
        falhas=$((falhas + 1))
        continue
    fi
    if cp -p --no-preserve=ownership "$f" "$d.tmp" && mv "$d.tmp" "$d"; then
        copiados=$((copiados + 1))
    else
        echo "AVISO: falha ao copiar $f" >&2
        falhas=$((falhas + 1))
    fi
done
sync -f "$DESTINO"
echo "$copiados arquivo(s) copiado(s), $falhas aviso(s)"
[ "$falhas" -eq 0 ]
