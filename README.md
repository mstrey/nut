# 🔋 Infraestrutura Raspberry Pi + Nobreak SMS (Alerta Brasil)

Este projeto implementa uma arquitetura conteinerizada (Docker) para gerenciar e monitorar nobreaks da marca SMS conectados via cabo Serial/USB a um Raspberry Pi. 

Possui uma arquitetura de dois containers (Sidecar Pattern):
1. **nut-server:** Compila o driver nativo `sms_ser` a partir do código-fonte e extrai a telemetria do hardware.
2. **ups-manager:** Ouve o `nut-server` e gerencia a vida dos demais containers do host comunicando-se via Docker Socket.

## 📌 Lógica de Sobrevivência (Graceful Degradation)
- **Host (Raspberry Pi):** Permanece sempre ligado. Opcionalmente, pode desligar de forma limpa e religar sozinho pelo despertador RTC (`host/ups-host.sh`, desativado por padrão).
- **Queda de energia:** Um e-mail de alerta é enviado; os containers continuam rodando. `BYPASS`, `BOOST` e `RB` só contam como queda se o nobreak indicar uso da bateria; caso contrário, ficam apenas no log e no relatório.
- **Bateria crítica (<= 15% ou aviso de bateria baixa do nobreak):** Os containers de aplicação são interrompidos automaticamente, isolando a energia para o sistema operacional. Os essenciais (lista `IGNORED_CONTAINERS` em `scripts/ups_manager.sh`) continuam no ar.
- **Energia restaurada:** Os containers interrompidos são reiniciados assim que a energia volta, sem esperar a bateria carregar, e um e-mail é enviado. A lista deles fica em `logs/containers_parados`: se o próprio Pi desligar durante a queda, eles são religados no boot seguinte, assim que houver energia da rede.

## 🚀 Como Implantar

### 1. Clonar e Configurar
Clone o repositório, crie o arquivo de credenciais seguro:
```bash
cp .env.example .env
```
Edite o .env inserindo uma senha forte.

A porta serial é identificada pelo número de série do adaptador. Se o seu for outro, defina `UPS_PORT` no `.env` com o caminho listado em `/dev/serial/by-id/`.

2. Permissões de Hardware
Permite que o usuário do host tenha acesso à porta serial (necessário para o mapeamento do device no Docker).

```bash
sudo usermod -a -G dialout $USER
```

3. Build e Execução
Como o projeto compila o driver nativo, a primeira execução exigirá o build da imagem (leva cerca de 2 minutos no Raspberry Pi 5):

```bash
docker compose up -d --build
```

O serviço `ups-manager` iniciará sozinho assim que o `nut-server` passar no healthcheck e comunicar com o Nobreak. Nenhuma configuração de cron no host é necessária.

🛠️ Monitoramento
Para verificar os logs de decisão de energia em tempo real:

```bash
docker logs ups-manager -f
```

### Relatório diário
Todo dia às 7h é enviado um e-mail com o resumo das 24h anteriores. O assunto e o destaque no topo já dizem se faltou energia, se o nobreak saiu do modo normal ou se faltaram leituras; abaixo vêm tensões, temperatura, carga da bateria e a lista de eventos. Os dados ficam em `logs/` (CSV separado por `;`):

- `relatorio_diario.csv`: uma linha por dia, nunca apagado.
- `leituras-AAAAMMDD.csv`: todas as leituras (a cada 5s, aproximadamente), guardadas por 90 dias.

Depois de um boot, as leituras só são gravadas quando o NTP acerta o relógio; até lá, o período aparece como "sem dados". A proteção dos containers não espera.

Eventos mais curtos que o intervalo de leitura podem não aparecer. O driver trunca as casas decimais (59,9 Hz aparece como 59).

Todo dia às 7h15 o timer `nut-evidencias` do host copia os CSVs e `logs/evidencias/` para `/mnt/storage/nut-evidencias`, sem nunca apagar nada lá. Para instalar:

```bash
sudo install -m 644 host/systemd/nut-evidencias.* /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable --now nut-evidencias.timer
journalctl -u nut-evidencias   # resultado das cópias
```
