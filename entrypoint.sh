#!/bin/bash

# Configura o timezone do sistema baseado na variável de ambiente
if [ ! -z "$TZ" ]; then
    ln -snf /usr/share/zoneinfo/$TZ /etc/localtime && echo $TZ > /etc/timezone
fi

# Desbloqueia o daemon do Debian
echo "MODE=netserver" > /etc/nut/nut.conf

# Injeta a senha do .env
sed -i "s|\${NUT_PASSWORD}|$NUT_PASSWORD|g" /etc/nut/upsd.users

# Injeta a porta serial (caminho fixo em /dev/serial/by-id, definido no docker-compose.yml)
: "${UPS_PORT:?variavel UPS_PORT nao definida}"
sed -i "s|\${UPS_PORT}|$UPS_PORT|g" /etc/nut/ups.conf

encerrar() {
    trap - TERM INT
    kill $(jobs -p) 2>/dev/null
    wait
    exit "$1"
}
trap 'encerrar 0' TERM INT

# Espera o adaptador aparecer (cabo solto, boot em andamento)
until [ -c "$UPS_PORT" ]; do
    echo "AVISO: adaptador nao encontrado em $UPS_PORT. Aguardando..."
    sleep 10 & wait $!
done
DISPOSITIVO=$(readlink -f "$UPS_PORT")
echo "Adaptador encontrado: $UPS_PORT -> $DISPOSITIVO"

# Garante que o hardware mapeado tenha as permissões corretas dentro do container
chmod 660 "$DISPOSITIVO"
chown root:dialout "$DISPOSITIVO"

# Inicia o driver SMS diretamente (evita warning do upsdrvctl em containers sem systemd)
# Usa -a sms para ler a seção [sms] do ups.conf
/lib/nut/sms_ser -a sms -D -u root -g dialout &
DRIVER_PID=$!

# Aguarda o driver inicializar
sleep 2 & wait $!

# Verifica se o driver está rodando
if ! kill -0 $DRIVER_PID 2>/dev/null; then
    echo "ERRO: Driver SMS falhou ao iniciar"
    exit 1
fi

echo "Driver SMS iniciado com PID $DRIVER_PID"

upsd -D &
UPSD_PID=$!

# Vigia: se algo mudar, sai com erro e o "restart: always" sobe tudo de novo na porta certa
while true; do
    sleep 5 & wait $!
    if ! kill -0 $DRIVER_PID 2>/dev/null; then
        echo "ERRO: Driver SMS parou. Reiniciando o container."
        encerrar 1
    fi
    if ! kill -0 $UPSD_PID 2>/dev/null; then
        echo "ERRO: upsd parou. Reiniciando o container."
        encerrar 1
    fi
    if [ ! -c "$UPS_PORT" ] || [ "$(readlink -f "$UPS_PORT")" != "$DISPOSITIVO" ]; then
        echo "ERRO: Adaptador desconectado ou mudou de porta (era $DISPOSITIVO). Reiniciando o container."
        encerrar 1
    fi
done
