# 🔋 Infraestrutura Raspberry Pi + Nobreak SMS (Alerta Brasil)

Este projeto implementa uma arquitetura conteinerizada (Docker) para gerenciar e monitorar nobreaks da marca SMS conectados via cabo Serial/USB a um Raspberry Pi. 

Possui uma arquitetura de dois containers (Sidecar Pattern):
1. **nut-server:** Compila o driver nativo `sms_ser` a partir do código-fonte e extrai a telemetria do hardware.
2. **ups-manager:** Ouve o `nut-server` e gerencia a vida dos demais containers do host comunicando-se via Docker Socket.

## 📌 Lógica de Sobrevivência (Graceful Degradation)
- **Host (Raspberry Pi):** Permanece sempre ligado. Opcionalmente, pode desligar de forma limpa e religar sozinho pelo despertador RTC (`host/ups-host.sh`, desativado por padrão).
- **Queda de energia:** Um e-mail de alerta é enviado; os containers continuam rodando.
- **Bateria crítica (<= 15% ou aviso de bateria baixa do nobreak):** Os containers de aplicação são interrompidos automaticamente, isolando a energia para o sistema operacional. Os essenciais (lista `IGNORED_CONTAINERS` em `scripts/ups_manager.sh`) continuam no ar.
- **Energia restaurada:** Os containers interrompidos são reiniciados assim que a energia volta, sem esperar a bateria carregar, e um e-mail é enviado.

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
