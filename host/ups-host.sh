#!/bin/bash
# Desligamento limpo do Pi com bateria critica, com despertador (RTC) para religar.
# Roda no HOST, nao em container. Fica INATIVO ate "sudo ./ups-host.sh ativar".
#
#   teste-rtc   desliga o Pi e confere se o RTC o religa em 3 min (fique por perto!)
#   resultado   diz se o ultimo teste-rtc passou
#   ativar      instala e liga as unidades do systemd (exige teste aprovado)
#   desativar   remove as unidades
#   status      mostra a situacao
#   pedido | acordar | religar   uso interno das unidades
#
# Fluxo: ups-manager para os containers e grava logs/desligar.pedido -> "pedido"
# confirma a bateria, arma o RTC e desliga -> no boot, "acordar" roda antes do Docker:
# ainda sem luz e bateria critica = rearma e desliga; senao o boot segue e
# "religar" sobe os containers que tinham sido parados.
# Em qualquer duvida (sem leitura, RTC nao arma) o Pi fica LIGADO.
set -uo pipefail

AQUI=$(dirname "$(readlink -f "$0")")
LIB=${UPS_HOST_LIB:-/usr/local/lib/ups-host}
ESTADO=${UPS_HOST_ESTADO:-/var/lib/ups-host}
ALARME=${UPS_HOST_ALARME:-/sys/class/rtc/rtc0/wakealarm}
PEDIDO=${UPS_HOST_PEDIDO:-/home/mstrey/git/nut/logs/desligar.pedido}
CARGA_CRITICA=15          # igual ao THRESHOLD_HALT do ups_manager.sh
SONECA_SEG=600
TESTE_SEG=180   # folga para o desligamento terminar antes do alarme
PEDIDO_VALIDADE_SEG=300
UNIDADES="ups-host-pedido.path ups-host-acordar.service ups-host-religar.service"

log()  { echo "ups-host: $*"; }
erro() { echo "ERRO: $*" >&2; exit 1; }

armar() {
    local seg=$1 antes lido
    echo 0 > "$ALARME" || return 1
    antes=$(date +%s)
    echo "+$seg" > "$ALARME" || return 1
    lido=$(cat "$ALARME" 2>/dev/null)
    # Relogio do RTC e do sistema podem diferir um pouco
    [[ "$lido" =~ ^[0-9]+$ ]] && [ "$lido" -gt $((antes + seg - 60)) ] && [ "$lido" -lt $((antes + seg + 60)) ]
}

desligar() {
    sync
    systemctl --no-block poweroff
}

# Le de stdin a saida do NUT: 0 = critica, 1 = nao critica, 2 = leitura invalida
bateria_critica() {
    local dados status carga carregador
    dados=$(cat)
    status=$(sed -n 's/^ups\.status: *//p' <<< "$dados")
    carga=$(sed -n 's/^battery\.charge: *\([0-9]*\).*/\1/p' <<< "$dados")
    carregador=$(sed -n 's/^battery\.charger\.status: *//p' <<< "$dados")
    [ -n "$status" ] && [ -n "$carga" ] || return 2
    log "nobreak: status=$status carga=$carga% bateria=${carregador:-?}"
    [[ "$status" == *OL* ]] && return 1
    [[ "$status" == *LB* ]] && return 0
    # BYPASS, BOOST e RB escondem o OB: vale o indicador de bateria em uso
    if [[ "$status" != *OB* ]]; then
        case "$carregador" in
            discharging|floating) ;;
            resting|charging) return 1 ;;
            *) return 2 ;;
        esac
    fi
    [ "$carga" -le "$CARGA_CRITICA" ]
}

cmd_pedido() {
    [ -f "$PEDIDO" ] || exit 0
    local idade lista
    idade=$(( $(date +%s) - $(stat -c %Y "$PEDIDO") ))
    lista=$(grep -E '^[a-zA-Z0-9][a-zA-Z0-9_.-]*$' "$PEDIDO")
    rm -f "$PEDIDO"
    if [ "$idade" -gt "$PEDIDO_VALIDADE_SEG" ]; then
        log "pedido antigo (${idade}s) ignorado"; exit 0
    fi
    if ! timeout 15 docker exec nut-server upsc sms@localhost 2>/dev/null | bateria_critica; then
        log "bateria nao confirmada como critica; o Pi continua ligado"; exit 0
    fi
    mkdir -p "$ESTADO"
    # Gravada antes de tudo: vale mesmo se a energia acabar no meio do caminho
    echo "$lista" > "$ESTADO/religar"
    if ! armar "$SONECA_SEG"; then
        log "ERRO: RTC nao armou; o Pi continua ligado"; exit 1
    fi
    touch "$ESTADO/desligado"
    log "bateria critica: desligando; despertador em ${SONECA_SEG}s"
    desligar
}

ler_direto() {
    local porta i
    porta=$(sed -n 's/^ *port *= *//p' "$LIB/ups.conf")
    for i in $(seq 15); do [ -c "$porta" ] && break; sleep 2; done
    mkdir -p /run/ups-host
    NUT_CONFPATH="$LIB" NUT_STATEPATH=/run/ups-host NUT_ALTPIDPATH=/run/ups-host \
        timeout 15 "$LIB/sms_ser" -a sms -u root -d 1 2>/dev/null
}

cmd_acordar() {
    [ -f "$ESTADO/desligado" ] || exit 0
    local rc=2 i
    for i in 1 2 3; do
        ler_direto | bateria_critica; rc=${PIPESTATUS[1]}
        [ "$rc" -ne 2 ] && break
        sleep 3
    done
    if [ "$rc" -eq 0 ]; then
        if armar "$SONECA_SEG"; then
            log "ainda sem energia: desligando de novo por ${SONECA_SEG}s"
            desligar
            sleep 90   # segura o Docker enquanto o systemd desliga
            exit 1
        fi
        log "ERRO: RTC nao armou; seguindo o boot"
    fi
    [ "$rc" -eq 2 ] && log "sem leitura do nobreak; seguindo o boot"
    rm -f "$ESTADO/desligado"
    echo 0 > "$ALARME" 2>/dev/null
    log "boot normal"
}

cmd_religar() {
    [ -f "$ESTADO/religar" ] || exit 0
    local c
    while read -r c; do
        [ -n "$c" ] || continue
        docker start "$c" < /dev/null > /dev/null && log "container $c religado" || log "ERRO: container $c nao religou"
    done < "$ESTADO/religar"
    rm -f "$ESTADO/religar"
}

cmd_teste_rtc() {
    local r
    echo "O Pi vai DESLIGAR agora e deve religar sozinho em $((TESTE_SEG / 60)) minutos."
    echo "Se nao religar em 5 minutos, use o botao dele ou tire e recoloque a tomada."
    read -rp "Voce esta perto do Pi? Digite SIM para continuar: " r
    [ "$r" = "SIM" ] || erro "cancelado; nada foi feito"
    mkdir -p "$ESTADO"
    armar "$TESTE_SEG" || erro "RTC nao armou; nada foi desligado"
    cat "$ALARME" > "$ESTADO/teste-rtc"
    log "desligando"
    desligar
}

cmd_resultado() {
    [ -f "$ESTADO/teste-rtc" ] || erro "nenhum teste-rtc foi feito"
    local alvo boot dif
    alvo=$(cat "$ESTADO/teste-rtc")
    boot=$(awk '/^btime/ {print $2}' /proc/stat)
    dif=$((boot - alvo))
    # Uma vez aprovado, continua aprovado depois de outros reboots
    if [ -f "$ESTADO/teste-ok" ] && [ "$ESTADO/teste-ok" -nt "$ESTADO/teste-rtc" ]; then
        log "teste ja aprovado"; return 0
    fi
    log "alarme: $(date -d "@$alvo" +%T); boot: $(date -d "@$boot" +%T) (diferenca ${dif}s)"
    if [ "$dif" -ge -10 ] && [ "$dif" -le 60 ]; then
        touch "$ESTADO/teste-ok"
        log "APROVADO: o RTC religou o Pi (desde que ninguem tenha mexido no botao ou na tomada)"
        return 0
    fi
    log "REPROVADO: o boot nao coincide com o alarme"
    return 1
}

cmd_ativar() {
    cmd_resultado || erro "faca o teste-rtc antes de ativar"
    local porta
    mkdir -p "$LIB" "$ESTADO"
    docker cp -q nut-server:/lib/nut/sms_ser "$LIB/sms_ser" || erro "driver nao copiado do container"
    porta=$(docker exec nut-server printenv UPS_PORT) || erro "UPS_PORT nao encontrada no nut-server"
    printf '[sms]\n    driver = sms_ser\n    port = %s\n' "$porta" > "$LIB/ups.conf"
    install -m 755 "$AQUI/ups-host.sh" "$LIB/ups-host.sh" || erro "script nao instalado"
    install -m 644 "$AQUI"/systemd/ups-host-* /etc/systemd/system/ || erro "unidades nao instaladas"
    rm -f "$PEDIDO"
    systemctl daemon-reload
    # shellcheck disable=SC2086
    systemctl enable $UNIDADES && systemctl start ups-host-pedido.path || erro "falha ao ativar"
    log "ATIVADO"
}

cmd_desativar() {
    # shellcheck disable=SC2086
    systemctl disable --now $UNIDADES 2>/dev/null
    rm -f /etc/systemd/system/ups-host-* "$ESTADO/desligado"
    systemctl daemon-reload
    log "desativado"
}

cmd_status() {
    if [ -f /etc/systemd/system/ups-host-pedido.path ]; then
        log "instalado; gatilho $(systemctl is-active ups-host-pedido.path)"
    else
        log "NAO ativado"
    fi
    [ -f "$ESTADO/teste-ok" ] && log "teste do RTC: aprovado" || log "teste do RTC: pendente"
}

case "${1:-}" in
    status) cmd_status; exit 0 ;;
    teste-rtc|resultado|ativar|desativar|pedido|acordar|religar) ;;
    *) sed -n '2,12p' "$0"; exit 1 ;;
esac
[ "$(id -u)" -eq 0 ] || erro "rode com sudo"
"cmd_${1//-/_}"
