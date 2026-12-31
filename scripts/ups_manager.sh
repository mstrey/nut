#!/bin/bash

# Configuração de logs
LOG_DIR="/logs"
LOG_RETENTION_DAYS=7
LEITURAS_RETENTION_DAYS=90
LOG_CLEANUP_INTERVAL_SEC=3600
MINUTES_PER_DAY=1440
LAST_LOG_CLEANUP=0
mkdir -p "$LOG_DIR"

# Leitura do nobreak a cada 5s, o mesmo ritmo do driver
INTERVALO_LEITURA_SEG=5

# Relatorio diario: resumo das 24h encerradas as RELATORIO_HORA
RELATORIO_HORA="07:00"
RELATORIO_CSV="${LOG_DIR}/relatorio_diario.csv"
RELATORIO_ENVIADO="${LOG_DIR}/relatorio_enviado"
RELATORIO_NOVA_TENTATIVA_SEG=600
RELATORIO_PROXIMA_TENTATIVA=0
# Intervalo maior que este entre duas leituras conta como "sem dados"
LACUNA_MAX_SEG=60

# Função para obter o arquivo de log atual (um por hora)
get_log_file() {
    local timestamp=$(date +%Y%m%d%H)
    echo "${LOG_DIR}/${timestamp}.log"
}

# Função de logging que escreve tanto no stdout quanto no arquivo de log
log_message() {
    local level="$1"
    local message="$2"
    local timestamp=$(date '+%Y-%m-%d %H:%M:%S')
    local log_entry="${timestamp} - [${level}] ${message}"
    
    # Escreve no stdout (para compatibilidade com docker logs)
    echo "$log_entry"
    
    # Escreve no arquivo de log da hora atual
    echo "$log_entry" >> "$(get_log_file)"
}

# Remove logs com mais de LOG_RETENTION_DAYS dias. Roda no máximo uma vez por LOG_CLEANUP_INTERVAL_SEC.
limpar_logs_antigos() {
    local agora
    agora=$(date +%s)
    if [ $((agora - LAST_LOG_CLEANUP)) -lt "$LOG_CLEANUP_INTERVAL_SEC" ]; then
        return 0
    fi
    LAST_LOG_CLEANUP=$agora

    local idade_max_min=$((LOG_RETENTION_DAYS * MINUTES_PER_DAY))
    local removidos
    removidos=$(find "$LOG_DIR" -maxdepth 1 -type f -name '*.log' -mmin +"$idade_max_min" -print -delete | wc -l)
    if [ "$removidos" -gt 0 ]; then
        log_message "INFO" "Limpeza de logs: ${removidos} arquivo(s) com mais de ${LOG_RETENTION_DAYS} dias removido(s)."
    fi
    find "$LOG_DIR" -maxdepth 1 -type f -name 'leituras-*.csv' -mmin +"$((LEITURAS_RETENTION_DAYS * MINUTES_PER_DAY))" -delete
}

# Sem bateria no RTC, o Pi liga com a hora errada ate o NTP acertar. Enquanto isso nada vai para
# os CSVs nem para o relatorio; a protecao dos containers nao depende do relogio.
RELOGIO_CERTO=false
RELOGIO_AVISADO=false
# Guarda o id do boot em que o relogio foi acertado: vale ate o proximo boot, mesmo se o NTP cair
RELOGIO_ACERTADO="${LOG_DIR}/relogio_acertado"
BOOT_ID=$(cat /proc/sys/kernel/random/boot_id)

# Pergunta ao kernel (adjtimex, so leitura) se o NTP ja acertou o relogio.
# 0 = acertado, 3 = ainda nao, outro = nao foi possivel saber
consultar_relogio() {
    python3 -I -c '
import ctypes, sys
timex = ctypes.create_string_buffer(512)
if ctypes.CDLL(None).adjtimex(timex) < 0: sys.exit(4)
STA_UNSYNC = 0x40
sys.exit(3 if int.from_bytes(timex.raw[40:44], "little") & STA_UNSYNC else 0)' 2>/dev/null
}

relogio_certo() {
    [ "$RELOGIO_CERTO" = true ] && return 0

    if [ "$(cat "$RELOGIO_ACERTADO" 2>/dev/null)" != "$BOOT_ID" ]; then
        consultar_relogio
        local resultado=$?
        if [ "$resultado" -eq 3 ]; then
            if [ "$RELOGIO_AVISADO" = false ]; then
                log_message "AVISO" "Relogio ainda nao acertado pelo NTP: leituras fora do CSV ate la. A protecao dos containers continua ativa."
                RELOGIO_AVISADO=true
            fi
            return 1
        fi
        if [ "$resultado" -eq 0 ]; then
            echo "$BOOT_ID" > "$RELOGIO_ACERTADO"
        else
            # Melhor arriscar a hora errada do que nunca mais registrar
            log_error "Nao foi possivel consultar o relogio (codigo ${resultado}); registrando leituras mesmo assim"
        fi
    fi
    RELOGIO_CERTO=true
    log_message "INFO" "Relogio confirmado; registrando leituras."
}

# Segundos desde o boot: mede duracao sem sofrer com acertos do relogio
segundos_ligado() {
    cut -d. -f1 /proc/uptime
}

# Função para logging de erro com stack trace
log_error() {
    local message="$1"
    local line_number="${2:-$LINENO}"
    local func_name="${3:-${FUNCNAME[1]:-main}}"
    log_message "ERRO" "${message} (função: ${func_name}, linha: ${line_number})"
}

# Simulação de try/catch para bash
# Uso: try { comando; } catch { tratamento_erro; }
try() {
    local try_block="$1"
    local catch_block="$2"
    
    # Executa o bloco try
    eval "$try_block"
    local exit_code=$?
    
    # Se houve erro, executa o bloco catch
    if [ $exit_code -ne 0 ]; then
        # Define variáveis de erro para uso no catch
        TRY_ERROR_CODE=$exit_code
        TRY_ERROR_LINE=$LINENO
        eval "$catch_block"
        return $exit_code
    fi
    return 0
}

# Wrapper para executar comandos com captura de erro
execute_with_error_handling() {
    local command="$1"
    local error_message="$2"
    local line_number="${3:-$LINENO}"
    
    eval "$command"
    local exit_code=$?
    
    if [ $exit_code -ne 0 ]; then
        log_error "${error_message} (código de saída: $exit_code)" "$line_number" "${FUNCNAME[1]}"
        return $exit_code
    fi
    return 0
}

UPS_NAME="sms@nut-server"
# Containers parados por bateria critica. Copia em disco: o Pi pode perder a energia antes de ela voltar
CONTAINERS_STOPPED=()
LISTA_PARADOS="${LOG_DIR}/containers_parados"
RELIGAR_NOVA_TENTATIVA_SEG=300
RELIGAR_PROXIMA_TENTATIVA=0

EMAIL_DESTINO="${EMAIL_DESTINO:-}"
SES_SMTP_USER="${SES_SMTP_USER:-}"
SES_SMTP_PASS="${SES_SMTP_PASS:-}"
SES_SMTP_HOST="${SES_SMTP_HOST:-email-smtp.sa-east-1.amazonaws.com}"
SES_SMTP_PORT="${SES_SMTP_PORT:-587}"
SES_FROM_EMAIL="${SES_FROM_EMAIL:-sms@strey.net.br}"

# Lista de containers que não devem ser interrompidos
IGNORED_CONTAINERS=(
    "nut-server"
    "ups-manager"
    "portainer"
    "traefik"
    "cloudflared"
    "crowdsec"
    "ms-rasp-dc"
)

THRESHOLD_HALT=15
LAST_STATUS=""
LAST_CHARGE=""
EM_QUEDA=false
POWER_FAILURE_START=0
IS_NIVEL_CRITICO=false

formatar_tempo() {
    local segundos=$1
    printf '%02dh %02dm %02ds\n' $((segundos/3600)) $((segundos%3600/60)) $((segundos%60))
}

enviar_email_critical_halt() {
    local charge="$1"
    local duracao="$2"

    local subject="[ALERTA CRÍTICO UPS] Desligando Servidor"
    local body="Bateria atingiu nível crítico após ${duracao} sem energia.\nCarga: ${charge}%.\nDesligando sistema e UPS imediatamente."
    
    try 'enviar_email "$body" "$subject"' 'log_error "Falha ao enviar email de alerta crítico: ${TRY_ERROR_CODE}"'
}

enviar_email_shutdown() {
    local charge_level="$1"

    local subject="[ALERTA UPS] Falta de energia"
    local body="A energia do servidor caiu. O Nobreak está atualmente com a bateria em ${charge_level}%."
    
    try 'enviar_email "$body" "$subject"' 'log_error "Falha ao enviar email de shutdown: ${TRY_ERROR_CODE}"'
}

enviar_email_startup() {
    local charge_level="$1"
    local duracao="$2"

    local subject="[ALERTA UPS] Energia Restaurada"
    local body="A energia retornou. O nobreak ficou sem energia por: ${duracao}.\nBateria atual em ${charge_level}%."
    
    try 'enviar_email "$body" "$subject"' 'log_error "Falha ao enviar email de startup: ${TRY_ERROR_CODE}"'
}

# Com o terceiro argumento, envia texto e HTML juntos: o cliente de email escolhe qual mostrar
enviar_email() {
    local body="$1"
    local subject="$2"
    local html="${3:-}"

    log_message "EMAIL" "Tentando enviar: $subject"

    if [ ! -z "$EMAIL_DESTINO" ] && [ ! -z "$SES_SMTP_USER" ] && [ ! -z "$SES_SMTP_PASS" ]; then
        local PROTO="smtp"
        if [ "$SES_SMTP_PORT" = "465" ]; then PROTO="smtps"; fi

        local TIPO_TEXTO="Content-Type: text/plain; charset=UTF-8"
        local CONTEUDO="${TIPO_TEXTO}\n\n${body}"
        if [ -n "$html" ]; then
            local LIMITE="ups-manager-$(date +%s)"
            CONTEUDO="Content-Type: multipart/alternative; boundary=\"${LIMITE}\"\n\n--${LIMITE}\n${TIPO_TEXTO}\n\n${body}\n--${LIMITE}\nContent-Type: text/html; charset=UTF-8\n\n${html}\n--${LIMITE}--"
        fi
        local PAYLOAD="From: ${SES_FROM_EMAIL}\nTo: ${EMAIL_DESTINO}\nSubject: ${subject}\nMIME-Version: 1.0\n${CONTEUDO}"

        try 'RESPONSE=$(echo -e "$PAYLOAD" | curl --url "$PROTO://$SES_SMTP_HOST:$SES_SMTP_PORT" \
            --ssl-reqd --connect-timeout 10 --max-time 30 \
            --mail-from "$SES_FROM_EMAIL" \
            --mail-rcpt "$EMAIL_DESTINO" \
            --user "$SES_SMTP_USER:$SES_SMTP_PASS" \
            -T - 2>&1)' 'log_error "Erro ao executar curl para envio de email: ${TRY_ERROR_CODE}"; return 1'
        
        local EXIT_CODE=$?

        if [ $EXIT_CODE -eq 0 ]; then
            log_message "EMAIL" "Enviado com sucesso."
            return 0
        fi
        log_error "ERRO ao enviar. Código Curl: $EXIT_CODE. Resposta: $RESPONSE"
        return 1
    fi
    log_error "Falha: Variáveis de configuração de e-mail incompletas."
    return 2
}

# Grava CONTAINERS_STOPPED em um arquivo, um nome por linha. O sync garante que a lista
# sobreviva a um corte de energia logo em seguida.
gravar_lista() {
    local arquivo="$1"
    { [ ${#CONTAINERS_STOPPED[@]} -eq 0 ] || printf '%s\n' "${CONTAINERS_STOPPED[@]}"; } > "$arquivo.tmp" \
        && sync "$arquivo.tmp" \
        && mv "$arquivo.tmp" "$arquivo" \
        && sync "$LOG_DIR"
}

# Recupera a lista deixada por uma execucao anterior (reboot ou reinicio do container)
carregar_lista_parados() {
    [ -f "$LISTA_PARADOS" ] || return 0
    mapfile -t CONTAINERS_STOPPED < <(grep -aE '^[a-zA-Z0-9][a-zA-Z0-9_.-]*$' "$LISTA_PARADOS")
    if [ ${#CONTAINERS_STOPPED[@]} -gt 0 ]; then
        log_message "INFO" "Containers parados antes do reinicio, a religar com energia da rede: ${CONTAINERS_STOPPED[*]}"
    fi
}

encerrar_sistemas() {
    log_message "STOP" "Parando containers..."
    local a_parar=()
    
    try 'CONTAINERS_LIST=$(docker ps --format "{{.Names}}")' 'log_error "Falha ao listar containers: ${TRY_ERROR_CODE}"; return 1'
    
    for c in $CONTAINERS_LIST; do
        local ignored=false
        for ic in "${IGNORED_CONTAINERS[@]}"; do
            if [ "$c" = "$ic" ]; then
                ignored=true
                break
            fi
        done
        if [ "$ignored" = false ]; then
            a_parar+=("$c")
            # Soma a lista em vez de substituir: ela pode ter containers ja parados antes de um reboot
            [[ " ${CONTAINERS_STOPPED[*]} " == *" $c "* ]] || CONTAINERS_STOPPED+=("$c")
        fi
    done

    if [ ${#a_parar[@]} -gt 0 ]; then
        log_message "STOP" "Containers a serem parados: ${a_parar[*]}"
        # Antes do docker stop, que pode levar mais de um minuto
        gravar_lista "$LISTA_PARADOS" || log_error "Falha ao gravar ${LISTA_PARADOS}"
        try 'docker stop "${a_parar[@]}"' 'log_error "Falha ao parar containers: ${TRY_ERROR_CODE}"'
    else
        log_message "STOP" "Nenhum container adicional para parar."
    fi
    
    log_message "FS" "Sincronizando discos e desmontando /mnt/storage"
    try 'sync && umount /mnt/storage' 'log_error "Falha ao sincronizar/desmontar discos: ${TRY_ERROR_CODE}"'
}

# Pede ao host que desligue o Pi. So tem efeito se host/ups-host.sh estiver ativado.
# A lista de containers vai junto para o host religa-los no proximo boot.
pedir_desligamento() {
    gravar_lista "$LOG_DIR/desligar.pedido"
}

reiniciar_containers() {
    log_message "START" "Montando /mnt/storage"
    try 'mount -a' 'log_error "Falha ao montar /mnt/storage: ${TRY_ERROR_CODE}"'

    if [ ${#CONTAINERS_STOPPED[@]} -gt 0 ]; then
        log_message "START" "Reiniciando containers que foram suspensos: ${CONTAINERS_STOPPED[*]}"
        local c saida falharam=()
        for c in "${CONTAINERS_STOPPED[@]}"; do
            saida=$(docker start "$c" 2>&1) && continue
            log_error "Falha ao reiniciar ${c}: ${saida}"
            # Container removido nesse meio tempo: nao adianta insistir
            [[ "$saida" == *"No such container"* ]] || falharam+=("$c")
        done
        CONTAINERS_STOPPED=("${falharam[@]}")
        gravar_lista "$LISTA_PARADOS" || log_error "Falha ao gravar ${LISTA_PARADOS}"
        if [ ${#CONTAINERS_STOPPED[@]} -gt 0 ]; then
            RELIGAR_PROXIMA_TENTATIVA=$(( $(date +%s) + RELIGAR_NOVA_TENTATIVA_SEG ))
            log_message "START" "Nova tentativa em ${RELIGAR_NOVA_TENTATIVA_SEG}s: ${CONTAINERS_STOPPED[*]}"
        fi
    else
        log_message "START" "Nenhum container registrado para reiniciar."
    fi
}

# Le um campo da ultima leitura (DATA)
campo() {
    sed -n "s/^$1: *//p" <<< "$DATA"
}

# 0 = sem energia da rede (nobreak usando a bateria).
# O driver publica um status so, e BYPASS, BOOST e RB escondem o OB. Nesses casos vale
# battery.charger.status, que vem direto do indicador de bateria em uso do nobreak.
sem_energia() {
    local status="$1"
    local carregador="$2"

    [[ "$status" == *"OL"* ]] && return 1
    [[ "$status" == *"OB"* || "$status" == *"LB"* ]] && return 0
    [[ "$carregador" == "resting" || "$carregador" == "charging" ]] && return 1
    return 0
}

# Guarda toda leitura em um CSV por dia: base do relatorio e evidencia para o fabricante
registrar_leitura() {
    local queda=0
    [ "$EM_QUEDA" = true ] && queda=1

    local arquivo agora
    agora=$(date +%s)
    arquivo="${LOG_DIR}/leituras-$(date -d "@$agora" +%Y%m%d).csv"
    [ -s "$arquivo" ] || echo "epoch;data_hora;status;carregador;queda;bateria_pct;entrada_v;saida_v;uso_pct;frequencia_hz;temperatura_c" > "$arquivo"
    awk -F': *' -v OFS=';' -v t="$agora" -v dh="$(date -d "@$agora" '+%Y-%m-%d %H:%M:%S')" -v q="$queda" '
        { v[$1] = $2 }
        function n(c) { return (c in v) ? int(v[c]) : "" }
        END { print t, dh, v["ups.status"], v["battery.charger.status"], q, n("battery.charge"),
              n("input.voltage"), n("output.voltage"), n("ups.load"), n("output.frequency"), n("ups.temperature") }
    ' <<< "$DATA" >> "$arquivo"
}

# Resume as leituras entre dois instantes. Primeira linha: registro do CSV diario. Depois, para o email:
#   ST;status;eventos;segundos
#   EV;inicio;segundos;status;entrada_min;entrada_max;saida_min;saida_max;bateria_min;sem_energia (ate 50)
resumir_leituras() {
    local ini="$1"
    local fim="$2"
    local arquivos=() dia
    for dia in "$(date -d "@$ini" +%Y%m%d)" "$(date -d "@$fim" +%Y%m%d)"; do
        [ -f "${LOG_DIR}/leituras-${dia}.csv" ] && arquivos+=("${LOG_DIR}/leituras-${dia}.csv")
    done

    cat /dev/null "${arquivos[@]}" | awk -F';' -v ini="$ini" -v fim="$fim" -v lacuna="$LACUNA_MAX_SEG" \
        -v dia="$(date -d "@$fim" +%Y-%m-%d)" \
        -v ini_txt="$(date -d "@$ini" '+%Y-%m-%d %H:%M')" -v fim_txt="$(date -d "@$fim" '+%Y-%m-%d %H:%M')" '
        function pct(a, b,   x) { x = sprintf("%.2f", b ? 100*a/b : 0); sub(/\./, ",", x); return x }
        function med(k) { return cont[k] ? sprintf("%.0f", soma[k]/cont[k]) : "" }
        function medir(k, x) {
            if (x == "") return
            x += 0
            if (!cont[k] || x < min[k]) min[k] = x
            if (!cont[k] || x > max[k]) max[k] = x
            soma[k] += x; cont[k]++
        }
        # Fecha o evento em andamento
        function fechar() {
            if (ev_st == "") return
            if (ev_dur > maior) maior = ev_dur
            if (eventos <= 50)
                lista = lista sprintf("EV;%s;%d;%s;%s;%s;%s;%s;%s;%d\n", ev_ini, ev_dur, ev_st, ev_emin, ev_emax, ev_smin, ev_smax, ev_bat, ev_q)
            ev_st = ""
        }
        # Atribui o tempo ate a leitura seguinte ao status da leitura atual
        function passar(dt) {
            if (dt > lacuna) { sem += dt; fechar(); em_queda = 0; return }
            tempo[st] += dt; total += dt
            if (q) t_queda += dt
            if (ev_st != "") ev_dur += dt
        }
        $1 !~ /^[0-9]+$/ || NF < 11 || $1 < ini || $1 >= fim { next }
        {
            if (n++) passar($1 - t)
            else if ($1 - ini > lacuna) sem += $1 - ini
            else { st = $3; tempo[st] += $1 - ini; total += $1 - ini; inicial = $1 - ini }
            t = $1; st = $3; q = $5 + 0
            if (q && !em_queda) quedas++
            em_queda = q
            if (st == "OL") fechar()
            else {
                if (st != ev_st) {
                    fechar()
                    ev_st = st; ev_ini = $2; ev_dur = (n == 1) ? inicial : 0; ev_q = 0
                    ev_emin = ev_emax = $7; ev_smin = ev_smax = $8; ev_bat = $6
                    eventos++; vezes[st]++
                }
                if ($7+0 < ev_emin+0) ev_emin = $7
                if ($7+0 > ev_emax+0) ev_emax = $7
                if ($8+0 < ev_smin+0) ev_smin = $8
                if ($8+0 > ev_smax+0) ev_smax = $8
                if ($6+0 < ev_bat+0) ev_bat = $6
                if (q) ev_q = 1
            }
            medir("bat", $6); medir("ent", $7); medir("sai", $8); medir("uso", $9); medir("temp", $11)
        }
        END {
            if (n) passar(fim - t); else sem = fim - ini
            fechar()
            ol = tempo["OL"] + 0; fora = total - ol
            bat_t = tempo["OB"] + tempo["LB"]; bat_n = vezes["OB"] + vezes["LB"]

            printf "%s;%s;%s;%d;%d;%d;%d;%s;%d;%d", dia, ini_txt, fim_txt, total, sem, ol, fora, pct(fora, total), eventos, maior
            printf ";%d;%d;%d;%d;%d;%d;%d;%d", vezes["BYPASS"], tempo["BYPASS"], vezes["BOOST"], tempo["BOOST"], vezes["RB"], tempo["RB"], bat_n, bat_t
            printf ";%d;%d", quedas, t_queda
            printf ";%s;%s;%s;%s;%s;%s", min["ent"], med("ent"), max["ent"], min["sai"], med("sai"), max["sai"]
            printf ";%s;%s;%s;%s\n", min["bat"], max["uso"], med("temp"), max["temp"]

            for (s in vezes) if (vezes[s]) printf "ST;%s;%d;%d\n", s, vezes[s], tempo[s]
            printf "%s", lista
        }'
}

# Monta o email a partir da saida de resumir_leituras.
# Formato: "assunto" (uma linha, sem acentos por causa do cabecalho), "texto" ou "html".
formatar_relatorio() {
    awk -F';' -v formato="$1" '
        function dur(s) {
            s = int(s)
            if (s >= 3600) return sprintf("%dh %02dmin", int(s/3600), int(s%3600/60))
            if (s >= 60) return int(s/60) "min" (s%60 ? sprintf(" %02ds", s%60) : "")
            return s "s"
        }
        function plural(n, um, varios) { return n+0 " " (n+0 == 1 ? um : varios) }
        # 2026-12-25 07:00:00 -> 25/12 07:00:00
        function data(x) { return substr(x, 9, 2) "/" substr(x, 6, 2) substr(x, 11) }
        function nome(st) { return (st in nomes) ? nomes[st] " (" st ")" : st }
        function faixa(a, b, u) { return a == "" ? "sem dados" : (a == b ? a " " u : a " a " b " " u) }
        function media(m, u) { return m == "" ? "" : " (média " m " " u ")" }

        function secao(t) {
            if (html) print "<h3 style=\"margin:24px 0 8px;font-size:15px\">" t "</h3>"
            else print "\n" t
        }
        function abrir() { if (html) print "<table style=\"border-collapse:collapse;width:100%;font-size:14px\">" }
        function fechar() { if (html) print "</table>" }
        function linha(rotulo, valor) {
            if (html) print "<tr><td style=\"" CEL "color:#666\">" rotulo "</td>\n<td style=\"" CEL "text-align:right\">" valor "</td></tr>"
            else print "  " rotulo ": " valor
        }

        BEGIN {
            html = (formato == "html")
            CEL = "padding:6px 4px;border-bottom:1px solid #ddd;"
            nomes["OL"] = "Normal"
            nomes["OB"] = "Na bateria"
            nomes["LB"] = "Bateria fraca"
            nomes["RB"] = "Trocar bateria"
            nomes["BOOST"] = "Elevando a tensão"
        }
        NR == 1 { for (i = 1; i <= NF; i++) c[i] = $i; next }
        $1 == "ST" { st[++nst] = $2; st_n[nst] = $3; st_t[nst] = $4; next }
        $1 == "EV" { ev[++nev] = $0; next }
        END {
            total = c[4]; sem = c[5]; ol = c[6]; fora = c[7]; eventos = c[9]
            quedas = c[19]; t_queda = c[20]

            # Assunto e destaque: o que importa saber sem ler o resto
            if (total == 0) {
                cor = "#757575"; icone = "⚪"; assunto = "sem dados do nobreak"
                frase = "Não houve nenhuma leitura do nobreak no período."
            } else if (quedas > 0 || t_queda > 0) {
                cor = "#c62828"; icone = "🔴"
                assunto = "faltou energia (" dur(t_queda) ")"
                frase = "Faltou energia " (quedas > 0 ? plural(quedas, "vez", "vezes") ", " : "") "num total de " dur(t_queda) "."
            } else if (eventos > 0) {
                cor = "#b26a00"; icone = "🟡"
                assunto = "sem queda, " plural(eventos, "evento", "eventos") " fora do normal"
                frase = "Não faltou energia, mas o nobreak saiu do modo normal " plural(eventos, "vez", "vezes") "."
            } else if (sem >= 600) {
                cor = "#b26a00"; icone = "🟡"; assunto = "sem ocorrencias"
                frase = "Nenhuma ocorrência no tempo monitorado."
            } else {
                cor = "#2e7d32"; icone = "🟢"; assunto = "tudo normal"
                frase = "Tudo normal: não faltou energia."
            }
            # O aviso evita ler "tudo normal" como se valesse para as 24h
            if (total > 0 && sem > 0) {
                assunto = assunto ", " dur(sem) " sem dados"
                aviso = "Atenção: " dur(sem) " sem leituras. O resumo não cobre esse tempo."
            }
            if (formato == "assunto") { print "[UPS] Relatorio diario " data(c[1]) ": " assunto; exit }

            periodo = data(c[2]) " até " data(c[3])
            if (html) {
                print "<!DOCTYPE html>\n<html lang=\"pt-BR\"><head><meta charset=\"utf-8\"></head>"
                print "<body style=\"margin:0;padding:16px;font-family:Arial,sans-serif;color:#222;background:#fff\">"
                print "<div style=\"max-width:600px;margin:0 auto\">"
                print "<h2 style=\"margin:0;font-size:20px\">Relatório do nobreak</h2>"
                print "<p style=\"margin:4px 0 16px;color:#666;font-size:14px\">" periodo "</p>"
                print "<div style=\"padding:14px 16px;border-radius:6px;background:" cor ";color:#fff;font-size:16px\"><b>" frase "</b>"
                if (aviso != "") print "<br><span style=\"font-size:14px\">" aviso "</span>"
                print "</div>"
            } else {
                print "Relatório do nobreak\n" periodo "\n\n" icone " " frase
                if (aviso != "") print aviso
            }

            if (total > 0) {
                secao("Resumo"); abrir()
                linha("Falta de energia", quedas > 0 || t_queda > 0 ? plural(quedas, "queda", "quedas") ", " dur(t_queda) : "nenhuma")
                linha("Em modo normal", dur(ol))
                linha("Fora do normal", fora > 0 ? dur(fora) " (" c[8] "% do tempo)" : "nada")
                if (eventos > 1) linha("Evento mais longo", dur(c[10]))
                linha("Tempo monitorado", dur(total))
                fechar()

                secao("Medições"); abrir()
                linha("Tensão de entrada", faixa(c[21], c[23], "V") media(c[22], "V"))
                linha("Tensão de saída", faixa(c[24], c[26], "V") media(c[25], "V"))
                linha("Menor carga da bateria", c[27] == "" ? "sem dados" : c[27] "%")
                linha("Maior uso da potência", c[28] == "" ? "sem dados" : c[28] "%")
                linha("Temperatura máxima", c[30] == "" ? "sem dados" : c[30] " °C" media(c[29], "°C"))
                fechar()
            }

            if (nst) {
                secao("Tempo em cada modo fora do normal"); abrir()
                for (i = 1; i <= nst; i++) linha(nome(st[i]), dur(st_t[i]) ", " plural(st_n[i], "vez", "vezes"))
                fechar()
            }
            if (nev) {
                secao("Eventos"); abrir()
                for (i = 1; i <= nev; i++) {
                    split(ev[i], e, ";")
                    detalhe = "entrada " faixa(e[5], e[6], "V") ", saída " faixa(e[7], e[8], "V") ", bateria mín. " (e[9] == "" ? "?" : e[9] "%")
                    titulo = nome(e[4]) " por " dur(e[3])
                    if (html) print "<tr><td style=\"" CEL "color:#666;white-space:nowrap;vertical-align:top\">" data(e[2]) "</td>\n<td style=\"" CEL "\"><b>" titulo "</b>" (e[10] ? " <b style=\"color:#c62828\">sem energia</b>" : "") "<br>\n<span style=\"color:#666;font-size:13px\">" detalhe "</span></td></tr>"
                    else print "  " data(e[2]) " - " titulo (e[10] ? " - SEM ENERGIA" : "") "\n      " detalhe
                }
                fechar()
                if (eventos > nev) {
                    resto = "E mais " plural(eventos - nev, "evento", "eventos") ". A lista completa está nos arquivos leituras-*.csv."
                    print html ? "<p style=\"color:#666;font-size:13px\">" resto "</p>" : "  " resto
                }
            }
            if (html) print "</div></body></html>"
        }'
}

# Uma vez por dia, a partir de RELATORIO_HORA: grava o resumo no CSV e envia por email.
# Se o container estava parado nessa hora, faz isso assim que voltar.
relatorio_diario() {
    local agora fim ini hoje
    agora=$(date +%s)
    [ "$agora" -ge "$RELATORIO_PROXIMA_TENTATIVA" ] || return 0
    fim=$(date -d "today $RELATORIO_HORA" +%s)
    [ "$agora" -ge "$fim" ] || return 0
    hoje=$(date -d "@$fim" +%Y-%m-%d)
    [ "$(cat "$RELATORIO_ENVIADO" 2>/dev/null)" = "$hoje" ] && return 0

    # Recem-instalado: ainda nao ha leitura anterior ao fim do periodo
    local primeira
    primeira=$(cat /dev/null "$LOG_DIR"/leituras-*.csv 2>/dev/null | awk -F';' '$1 ~ /^[0-9]+$/ { print $1; exit }')
    [ -n "$primeira" ] && [ "$primeira" -lt "$fim" ] || return 0

    RELATORIO_PROXIMA_TENTATIVA=$((agora + RELATORIO_NOVA_TENTATIVA_SEG))
    ini=$(date -d "yesterday $RELATORIO_HORA" +%s)

    local resumo linha body html subject
    resumo=$(resumir_leituras "$ini" "$fim")
    linha=$(head -n 1 <<< "$resumo")
    body=$(formatar_relatorio texto <<< "$resumo")
    html=$(formatar_relatorio html <<< "$resumo")
    subject=$(formatar_relatorio assunto <<< "$resumo")
    if [ -z "$linha" ] || [ -z "$body" ] || [ -z "$html" ] || [ -z "$subject" ]; then
        log_error "Falha ao gerar o relatório diário"
        return 1
    fi

    if ! grep -q "^${hoje};" "$RELATORIO_CSV" 2>/dev/null; then
        [ -s "$RELATORIO_CSV" ] || echo "data;inicio;fim;monitorado_seg;sem_dados_seg;ol_seg;fora_ol_seg;fora_ol_pct;fora_ol_eventos;maior_evento_seg;bypass_eventos;bypass_seg;boost_eventos;boost_seg;rb_eventos;rb_seg;bateria_eventos;bateria_seg;quedas;queda_seg;entrada_min_v;entrada_media_v;entrada_max_v;saida_min_v;saida_media_v;saida_max_v;bateria_min_pct;uso_max_pct;temperatura_media_c;temperatura_max_c" > "$RELATORIO_CSV"
        echo "$linha" >> "$RELATORIO_CSV"
        log_message "RELATORIO" "Resumo de ${hoje} gravado em ${RELATORIO_CSV}"
    fi

    if enviar_email "$body" "$subject" "$html"; then
        echo "$hoje" > "$RELATORIO_ENVIADO"
    else
        log_error "Relatório diário não enviado; nova tentativa em ${RELATORIO_NOVA_TENTATIVA_SEG}s"
    fi
}

atigiu_nivel_critico() {
    local charge="$1"
    local status="$2"
    
    if [[ "$status" == *"OL"* ]]; then
        return 1
    fi

    if [[ "$status" == *"LB"* ]]; then
        log_message "FATAL" "Status LOW BATTERY atingido: Charge=${charge}%"
        IS_NIVEL_CRITICO=true
        return 0
    fi

    if [ ! -z "$charge" ]; then
        if [ "$charge" -le "$THRESHOLD_HALT" ]; then
            log_message "FATAL" "Limite de carga atingido! Motivo: Charge=${charge}%"
            IS_NIVEL_CRITICO=true
            return 0
        fi
    fi

    return 1
}

# Função principal de monitoramento
monitor_ups() {
    log_message "INFO" "Iniciando monitoramento contínuo do Nobreak SMS..."
    
    while true; do
        limpar_logs_antigos
        # Durante uma queda o relatorio espera: nada deve atrasar a parada dos containers
        [ "$EM_QUEDA" = true ] || ! relogio_certo || relatorio_diario

        # Tenta obter dados do UPS com tratamento de erro
        try 'DATA=$(upsc $UPS_NAME 2>/dev/null)' 'log_error "Falha ao comunicar com nut-server. Tentando novamente..."; sleep 5; continue'
        
        sleep "$INTERVALO_LEITURA_SEG"
        
        try 'DATA=$(upsc $UPS_NAME 2>/dev/null)' 'log_error "Falha ao comunicar com nut-server. Tentando novamente..."; sleep 5; continue'
        
        if [ -z "$DATA" ]; then
            log_error "Falha ao comunicar com nut-server. Tentando novamente..."
            sleep 5
            continue
        fi
        
        try 'CHARGE=$(echo "$DATA" | grep "battery.charge:" | awk "{print \$2}" | cut -d. -f1)' 'log_error "Falha ao extrair carga da bateria: ${TRY_ERROR_CODE}"; sleep 5; continue'
        try 'STATUS=$(echo "$DATA" | grep "ups.status:" | cut -d" " -f2-)' 'log_error "Falha ao extrair status do UPS: ${TRY_ERROR_CODE}"; sleep 5; continue'

        # Sem status nao ha como decidir nada: nao confundir com queda de energia
        if [ -z "$STATUS" ]; then
            log_error "nut-server respondeu sem ups.status. Tentando novamente..."
            sleep 5
            continue
        fi

        CARREGADOR=$(campo battery.charger.status)
        ESTAVA_EM_QUEDA="$EM_QUEDA"
        if sem_energia "$STATUS" "$CARREGADOR"; then EM_QUEDA=true; else EM_QUEDA=false; fi
        relogio_certo && registrar_leitura

        if [ "$STATUS" != "$LAST_STATUS" ] || [ "$CHARGE" != "$LAST_CHARGE" ]; then
            log_message "STATUS" "Status: $STATUS | Carga: $CHARGE% | Bateria: ${CARREGADOR:-?} | Entrada: $(campo input.voltage)V | Saida: $(campo output.voltage)V | Temp: $(campo ups.temperature)C"
            if [ "$STATUS" != "$LAST_STATUS" ] && [ "$EM_QUEDA" = false ] && [[ "$STATUS" != *"OL"* ]]; then
                log_message "AVISO" "Nobreak em $STATUS, mas com energia da rede."
            fi
            LAST_STATUS="$STATUS"
            LAST_CHARGE="$CHARGE"
        fi

        if [ "$ESTAVA_EM_QUEDA" = false ] && [ "$EM_QUEDA" = true ]; then
            POWER_FAILURE_START=$(segundos_ligado)
            log_message "POWER" "Queda de energia detectada. Iniciando contagem de tempo."
            try 'enviar_email_shutdown "$CHARGE" "$STATUS"' 'log_error "Falha ao notificar queda de energia: ${TRY_ERROR_CODE}"'
            continue
        fi
        
        if [ "$ESTAVA_EM_QUEDA" = true ] && [ "$EM_QUEDA" = false ]; then
            SEC_DIFF=$(( $(segundos_ligado) - POWER_FAILURE_START ))
            DURACAO_TOTAL=$(formatar_tempo $SEC_DIFF)
            
            log_message "POWER" "Energia restaurada após $DURACAO_TOTAL."
            
            POWER_FAILURE_START=0
            if [ "$IS_NIVEL_CRITICO" = true ]; then
                IS_NIVEL_CRITICO=false
                try 'reiniciar_containers' 'log_error "Falha ao reiniciar containers após restauração de energia: ${TRY_ERROR_CODE}"'
            fi
            
            try 'enviar_email_startup "$CHARGE" "$DURACAO_TOTAL"' 'log_error "Falha ao notificar restauração de energia: ${TRY_ERROR_CODE}"'
            
            continue
        fi

        # Lista herdada de antes de um reboot, ou containers que falharam ao religar
        if [ "$EM_QUEDA" = false ] && [ ${#CONTAINERS_STOPPED[@]} -gt 0 ] && [ "$(date +%s)" -ge "$RELIGAR_PROXIMA_TENTATIVA" ]; then
            reiniciar_containers
        fi

        if [ "$IS_NIVEL_CRITICO" = true ]; then
            continue
        fi
        
        if [ "$EM_QUEDA" = true ]; then
            if atigiu_nivel_critico "$CHARGE" "$STATUS"; then
                DURACAO_TOTAL="Desconhecida"
                if [ "$POWER_FAILURE_START" -ne 0 ]; then
                    SEC_DIFF=$(( $(segundos_ligado) - POWER_FAILURE_START ))
                    DURACAO_TOTAL=$(formatar_tempo $SEC_DIFF)
                fi
                try 'enviar_email_critical_halt "$CHARGE" "$DURACAO_TOTAL"' 'log_error "Falha ao enviar alerta crítico: ${TRY_ERROR_CODE}"'
                try 'encerrar_sistemas' 'log_error "Falha ao encerrar sistemas: ${TRY_ERROR_CODE}"'
                try 'pedir_desligamento' 'log_error "Falha ao gravar pedido de desligamento: ${TRY_ERROR_CODE}"'
            fi
        fi
    done
}

# Captura sinais para cleanup
cleanup() {
    log_message "INFO" "Recebido sinal de término. Finalizando monitoramento..."
    exit 0
}

trap cleanup SIGTERM SIGINT

carregar_lista_parados

# Inicia o monitoramento
try 'monitor_ups' 'log_error "Erro fatal no monitoramento: ${TRY_ERROR_CODE}"; exit 1'
