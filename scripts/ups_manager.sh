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
CONTAINERS_STOPPED=()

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

enviar_email() {
    local body="$1"
    local subject="$2"

    log_message "EMAIL" "Tentando enviar: $subject"

    if [ ! -z "$EMAIL_DESTINO" ] && [ ! -z "$SES_SMTP_USER" ] && [ ! -z "$SES_SMTP_PASS" ]; then
        local PROTO="smtp"
        if [ "$SES_SMTP_PORT" = "465" ]; then PROTO="smtps"; fi

        local PAYLOAD="From: ${SES_FROM_EMAIL}\nTo: ${EMAIL_DESTINO}\nSubject: ${subject}\nMIME-Version: 1.0\nContent-Type: text/plain; charset=UTF-8\n\n${body}"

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

encerrar_sistemas() {
    log_message "STOP" "Parando containers..."
    CONTAINERS_STOPPED=()
    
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
            CONTAINERS_STOPPED+=("$c")
        fi
    done

    if [ ${#CONTAINERS_STOPPED[@]} -gt 0 ]; then
        log_message "STOP" "Containers a serem parados: ${CONTAINERS_STOPPED[*]}"
        try 'docker stop "${CONTAINERS_STOPPED[@]}"' 'log_error "Falha ao parar containers: ${TRY_ERROR_CODE}"'
    else
        log_message "STOP" "Nenhum container adicional para parar."
    fi
    
    log_message "FS" "Sincronizando discos e desmontando /mnt/storage"
    try 'sync && umount /mnt/storage' 'log_error "Falha ao sincronizar/desmontar discos: ${TRY_ERROR_CODE}"'
}

# Pede ao host que desligue o Pi. So tem efeito se host/ups-host.sh estiver ativado.
# A lista de containers vai junto para o host religa-los no proximo boot.
pedir_desligamento() {
    printf '%s\n' "${CONTAINERS_STOPPED[@]}" > "$LOG_DIR/desligar.tmp" \
        && mv "$LOG_DIR/desligar.tmp" "$LOG_DIR/desligar.pedido"
}

reiniciar_containers() {
    log_message "START" "Montando /mnt/storage"
    try 'mount -a' 'log_error "Falha ao montar /mnt/storage: ${TRY_ERROR_CODE}"'

    if [ ${#CONTAINERS_STOPPED[@]} -gt 0 ]; then
        log_message "START" "Reiniciando containers que foram suspensos: ${CONTAINERS_STOPPED[*]}"
        try 'docker start "${CONTAINERS_STOPPED[@]}"' 'log_error "Falha ao reiniciar containers: ${TRY_ERROR_CODE}"'
        CONTAINERS_STOPPED=()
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

# Resume as leituras entre dois instantes. Primeira linha: registro do CSV diario; o resto: texto do email.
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
        function dur(s) { return sprintf("%02dh %02dm %02ds", int(s/3600), int(s%3600/60), s%60) }
        function pct(a, b,   x) { x = sprintf("%.2f", b ? 100*a/b : 0); sub(/\./, ",", x); return x }
        function med(k) { return cont[k] ? sprintf("%.0f", soma[k]/cont[k]) : "" }
        function medir(k, x) {
            if (x == "") return
            x += 0
            if (!cont[k] || x < min[k]) min[k] = x
            if (!cont[k] || x > max[k]) max[k] = x
            soma[k] += x; cont[k]++
        }
        function faixa(k, u) { return cont[k] ? "min " min[k] u " | media " med(k) u " | max " max[k] u : "sem dados" }
        # Fecha o evento em andamento
        function fechar() {
            if (ev_st == "") return
            if (ev_dur > maior) maior = ev_dur
            if (eventos <= 50)
                lista = lista sprintf("  %s | %s | %s | entrada %s-%sV | saida %s-%sV | bateria min %s%%%s\n", ev_ini, dur(ev_dur), ev_st, ev_emin, ev_emax, ev_smin, ev_smax, ev_bat, ev_q ? " | SEM ENERGIA" : "")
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

            print "Relatório do nobreak: " ini_txt " até " fim_txt "\n"
            print "Tempo monitorado: " dur(total)
            print "Sem dados: " dur(sem)
            print "Em OL (normal): " dur(ol) " (" pct(ol, total) "%)"
            print "Fora de OL: " dur(fora) " (" pct(fora, total) "%), " eventos+0 " evento(s), maior de " dur(maior)
            print "Falta de energia: " dur(t_queda) ", " quedas+0 " queda(s)"
            print "\nTempo por status fora de OL:"
            for (s in vezes) if (vezes[s]) { print "  " s ": " dur(tempo[s]) ", " vezes[s] " evento(s)"; algum = 1 }
            if (!algum) print "  nenhum"
            print "\nTensão de entrada: " faixa("ent", "V")
            print "Tensão de saída: " faixa("sai", "V")
            print "Temperatura: " faixa("temp", "°C")
            print "Uso da potência: " faixa("uso", "%")
            print "Carga da bateria: " faixa("bat", "%")
            print "\nEventos fora de OL (início | duração | status):"
            printf "%s", lista == "" ? "  nenhum\n" : lista
            if (eventos > 50) print "  ... e mais " eventos - 50 " evento(s); veja os arquivos leituras-*.csv"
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

    local resumo linha body subject
    resumo=$(resumir_leituras "$ini" "$fim")
    linha=$(head -n 1 <<< "$resumo")
    body=$(tail -n +2 <<< "$resumo")
    if [ -z "$linha" ] || [ -z "$body" ]; then
        log_error "Falha ao gerar o relatório diário"
        return 1
    fi

    if ! grep -q "^${hoje};" "$RELATORIO_CSV" 2>/dev/null; then
        [ -s "$RELATORIO_CSV" ] || echo "data;inicio;fim;monitorado_seg;sem_dados_seg;ol_seg;fora_ol_seg;fora_ol_pct;fora_ol_eventos;maior_evento_seg;bypass_eventos;bypass_seg;boost_eventos;boost_seg;rb_eventos;rb_seg;bateria_eventos;bateria_seg;quedas;queda_seg;entrada_min_v;entrada_media_v;entrada_max_v;saida_min_v;saida_media_v;saida_max_v;bateria_min_pct;uso_max_pct;temperatura_media_c;temperatura_max_c" > "$RELATORIO_CSV"
        echo "$linha" >> "$RELATORIO_CSV"
        log_message "RELATORIO" "Resumo de ${hoje} gravado em ${RELATORIO_CSV}"
    fi

    subject="[UPS] Relatorio diario ${hoje}"
    if enviar_email "$body" "$subject"; then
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
        [ "$EM_QUEDA" = true ] || relatorio_diario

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
        registrar_leitura

        if [ "$STATUS" != "$LAST_STATUS" ] || [ "$CHARGE" != "$LAST_CHARGE" ]; then
            log_message "STATUS" "Status: $STATUS | Carga: $CHARGE% | Bateria: ${CARREGADOR:-?} | Entrada: $(campo input.voltage)V | Saida: $(campo output.voltage)V | Temp: $(campo ups.temperature)C"
            if [ "$STATUS" != "$LAST_STATUS" ] && [ "$EM_QUEDA" = false ] && [[ "$STATUS" != *"OL"* ]]; then
                log_message "AVISO" "Nobreak em $STATUS, mas com energia da rede."
            fi
            LAST_STATUS="$STATUS"
            LAST_CHARGE="$CHARGE"
        fi

        if [ "$ESTAVA_EM_QUEDA" = false ] && [ "$EM_QUEDA" = true ]; then
            POWER_FAILURE_START=$(date +%s)
            log_message "POWER" "Queda de energia detectada. Iniciando contagem de tempo."
            try 'enviar_email_shutdown "$CHARGE" "$STATUS"' 'log_error "Falha ao notificar queda de energia: ${TRY_ERROR_CODE}"'
            continue
        fi
        
        if [ "$ESTAVA_EM_QUEDA" = true ] && [ "$EM_QUEDA" = false ]; then
            SEC_DIFF=$(( $(date +%s) - POWER_FAILURE_START ))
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

        if [ "$IS_NIVEL_CRITICO" = true ]; then
            continue
        fi
        
        if [ "$EM_QUEDA" = true ]; then
            if atigiu_nivel_critico "$CHARGE" "$STATUS"; then
                DURACAO_TOTAL="Desconhecida"
                if [ "$POWER_FAILURE_START" -ne 0 ]; then
                    SEC_DIFF=$(( $(date +%s) - POWER_FAILURE_START ))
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

# Inicia o monitoramento
try 'monitor_ups' 'log_error "Erro fatal no monitoramento: ${TRY_ERROR_CODE}"; exit 1'
