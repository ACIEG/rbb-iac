#!/usr/bin/env bash
# Bootstrap de um nó RBB (executado uma vez pelo cloud-init, como root).
# Implementa, de forma automatizada, os passos 1 a 4 do roteiro_adicao_nos.md:
#   - prepara volume de dados, Docker e usuário de serviço
#   - baixa o start-network (rbb-cli) na versão fixada
#   - cria o nó (chaves), configura portas/endereço/variáveis via rbb-cli
#   - copia o genesis.json, prepara static-nodes.json e permissionamento local (observer-boot)
#   - renderiza os templates e inicia o Besu (versão fixada) com docker compose
# É idempotente: pode ser reexecutado com segurança (rbb-node-setup).
set -euo pipefail

log() { printf '[rbb-setup %s] %s\n' "$(date -Is)" "$*"; }

# shellcheck disable=SC1091
source /etc/rbb/node.env
export DEBIAN_FRONTEND=noninteractive

RBB_USER=rbb
RBB_UID=1100
SN_DIR="${DATA_MOUNT}/start-network"

# ---------------------------------------------------------------------------
# 1. Volume de dados
# ---------------------------------------------------------------------------
find_data_device() {
  # Disco extra: tipo disk, sem partições, sem filesystem, diferente do disco raiz;
  # ou disco já rotulado rbbdata (reprovisionamento da VM mantendo o volume).
  local root_disk d
  root_disk="$(lsblk -no PKNAME "$(findmnt -no SOURCE /)" 2>/dev/null || true)"
  if blkid -L rbbdata >/dev/null 2>&1; then blkid -L rbbdata; return; fi
  for d in $(lsblk -dnpo NAME,TYPE | awk '$2=="disk"{print $1}'); do
    [[ "$(basename "$d")" == "${root_disk}" ]] && continue
    [[ -n "$(lsblk -no NAME "$d" | tail -n +2)" ]] && continue
    [[ -n "$(blkid -p -o value -s TYPE "$d" 2>/dev/null)" ]] && continue
    echo "$d"; return
  done
}

mount_data_volume() {
  mkdir -p "${DATA_MOUNT}"
  if mountpoint -q "${DATA_MOUNT}"; then
    log "volume já montado em ${DATA_MOUNT}"
    return
  fi
  if [[ "${DATA_VOLUME}" != "true" ]]; then
    log "DATA_VOLUME=false: usando disco raiz em ${DATA_MOUNT}"
    return
  fi

  # O volume é anexado pela infra depois de a VM existir; espera até 20 minutos.
  local dev=""
  for _ in $(seq 1 240); do
    dev="$(find_data_device)"
    [[ -n "${dev}" ]] && break
    sleep 5
  done
  if [[ -z "${dev}" ]]; then
    log "AVISO: nenhum volume de dados encontrado; usando disco raiz em ${DATA_MOUNT}. Reexecute rbb-node-setup após anexar o volume."
    return
  fi
  if [[ "$(blkid -p -o value -s TYPE "${dev}" 2>/dev/null || true)" == "" ]]; then
    log "formatando ${dev} (ext4, rótulo rbbdata)"
    mkfs.ext4 -q -L rbbdata "${dev}"
  fi
  grep -q 'LABEL=rbbdata' /etc/fstab || printf 'LABEL=rbbdata %s ext4 defaults,nofail 0 2\n' "${DATA_MOUNT}" >> /etc/fstab

  if [[ -n "$(ls -A "${DATA_MOUNT}" 2>/dev/null)" ]]; then
    # Volume chegou depois de o bootstrap ter usado o disco raiz: migra os dados.
    log "migrando ${DATA_MOUNT} do disco raiz para ${dev}"
    if [[ -f "${SN_DIR}/docker-compose.yml" ]]; then
      (cd "${SN_DIR}" && docker compose down >/dev/null 2>&1 || true)
    fi
    if [[ -f "${DATA_MOUNT}/prometheus/docker-compose.yml" ]]; then
      (cd "${DATA_MOUNT}/prometheus" && docker compose down >/dev/null 2>&1 || true)
    fi
    mkdir -p /mnt/rbbdata && mount "${dev}" /mnt/rbbdata
    cp -a "${DATA_MOUNT}/." /mnt/rbbdata/
    umount /mnt/rbbdata
    mv "${DATA_MOUNT}" "${DATA_MOUNT}.root-disk.bak"
    mkdir -p "${DATA_MOUNT}"
  fi
  mount "${DATA_MOUNT}"
  log "volume ${dev} montado em ${DATA_MOUNT}"
}

# ---------------------------------------------------------------------------
# 2. Docker (repositório oficial) + shim docker-compose (o rbb-cli/roteiro usam docker-compose)
# ---------------------------------------------------------------------------
install_docker() {
  if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
    log "docker já instalado"
  else
    log "instalando docker"
    install -m 0755 -d /etc/apt/keyrings
    if [[ ! -f /etc/apt/keyrings/docker.asc ]]; then
      curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
      chmod a+r /etc/apt/keyrings/docker.asc
    fi
    # shellcheck disable=SC1091
    . /etc/os-release
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu ${VERSION_CODENAME} stable" \
      > /etc/apt/sources.list.d/docker.list
    apt-get update -q
    apt-get install -y -q docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  fi
  systemctl enable --now docker
  if [[ ! -x /usr/local/bin/docker-compose ]]; then
    printf '#!/usr/bin/env bash\nexec docker compose "$@"\n' > /usr/local/bin/docker-compose
    chmod 0755 /usr/local/bin/docker-compose
  fi
}

# ---------------------------------------------------------------------------
# 3. Usuário de serviço
# ---------------------------------------------------------------------------
create_user() {
  if ! id "${RBB_USER}" >/dev/null 2>&1; then
    useradd --uid "${RBB_UID}" --create-home --shell /bin/bash "${RBB_USER}"
  fi
  usermod -aG docker "${RBB_USER}"
  chown "${RBB_USER}:${RBB_USER}" "${DATA_MOUNT}"
  cat > /etc/profile.d/rbb.sh <<PROFILE
# Ambiente RBB (gerado pelo bootstrap)
export RBB_HOME="${DATA_MOUNT}"
export IMAGE_BESU="${BESU_IMAGE}"
export RBB_IMAGE="${RBB_CLI_IMAGE}"
PROFILE
}

as_rbb() { sudo -u "${RBB_USER}" -H env IMAGE_BESU="${BESU_IMAGE}" RBB_IMAGE="${RBB_CLI_IMAGE}" bash -c "cd '${SN_DIR}' && $*"; }

# ---------------------------------------------------------------------------
# 4. start-network (rbb-cli) na versão fixada — passo 1.2 do roteiro
# ---------------------------------------------------------------------------
install_start_network() {
  if [[ -x "${SN_DIR}/rbb-cli" ]]; then
    log "start-network já presente em ${SN_DIR}"
  else
    local ver="${START_NETWORK_VERSION#v}"
    log "baixando start-network ${START_NETWORK_VERSION}"
    curl -#SL "https://github.com/RBBNet/start-network/archive/refs/tags/${START_NETWORK_VERSION}.tar.gz" | tar xz -C "${DATA_MOUNT}"
    mv "${DATA_MOUNT}/start-network-${ver}" "${SN_DIR}"
  fi
  # Template de compose específico da rede (ex.: participantes/piloto/docker-compose.yml.hbs)
  if [[ -f /etc/rbb/docker-compose.yml.hbs ]]; then
    cp -f /etc/rbb/docker-compose.yml.hbs "${SN_DIR}/docker-compose.yml.hbs"
  fi
  # O template usa {{.}} (escape HTML) nos valores de environment: "=" vira &#x3D; e opções da JVM
  # como -XX:MaxDirectMemorySize=512m chegam quebradas ao Besu. Triple-stash preserva o valor.
  sed -i 's/{{@key}}: "{{\.}}"/{{@key}}: "{{{.}}}"/' "${SN_DIR}/docker-compose.yml.hbs"
  # .env é lido pelo docker compose (IMAGE_BESU fixado — CAUTION do roteiro, passo 4)
  cat > "${SN_DIR}/.env" <<ENV
IMAGE_BESU=${BESU_IMAGE}
CPUS_LIMIT_BESU_CONTAINER=${CONTAINER_CPUS}
MEMORY_LIMIT_BESU_CONTAINER=${CONTAINER_MEMORY}
ENV
  chown -R "${RBB_USER}:${RBB_USER}" "${SN_DIR}"
  # Pré-carrega imagens (rbb-cli e Besu)
  docker pull -q "${RBB_CLI_IMAGE}" || true
  docker pull -q "${BESU_IMAGE}" || true
}

# ---------------------------------------------------------------------------
# 5. Criação e configuração do nó — passo 2.5 do roteiro
# ---------------------------------------------------------------------------
node_ref() {
  # Nomes com hífen precisam de nodes["nome"] (guia_rbb-cli.md)
  if [[ "${NODE_NAME}" == *-* ]]; then printf 'nodes["%s"]' "${NODE_NAME}"; else printf 'nodes.%s' "${NODE_NAME}"; fi
}

configure_node() {
  local ref; ref="$(node_ref)"
  local infra="${SN_DIR}/infra.json"

  if [[ ! -f "${SN_DIR}/.env.configs/nodes/${NODE_NAME}/key" ]]; then
    log "criando nó ${NODE_NAME} (chaves)"
    as_rbb "./rbb-cli node create ${NODE_NAME}"
  fi

  if [[ -f "${infra}" ]] && jq -e --arg n "${NODE_NAME}" '.nodes[$n].address? // empty' "${infra}" >/dev/null 2>&1; then
    log "nó ${NODE_NAME} já configurado no infra.json (mantendo)"
  else
    log "configurando ${NODE_NAME} via rbb-cli"
    as_rbb "./rbb-cli config set '${ref}.ports=[\"${RPC_PORT}:8545\",\"${METRICS_PORT}:9545\"]'"
    as_rbb "./rbb-cli config set '${ref}.address=\"${P2P_ADDRESS}\"'"
    if [[ "${NODE_TYPE}" == "validator" || "${NODE_TYPE}" == "writer" || "${NODE_TYPE}" == "observer" ]]; then
      as_rbb "./rbb-cli config set '${ref}.environment.BESU_DISCOVERY_ENABLED=false'"
    fi
    if [[ "${NODE_TYPE}" == "observer" ]]; then
      # instanciar_observer.md: observer interno (satélite) sem permissionamento on chain de nós;
      # conecta-se apenas aos observer-boots da própria organização (static-nodes, IP interno).
      as_rbb "./rbb-cli config set '${ref}.environment.BESU_PERMISSIONS_NODES_CONTRACT_ENABLED=false'"
      sed -i '/BESU_PERMISSIONS_NODES_CONTRACT_ENABLED/d' "${SN_DIR}/docker-compose.yml.hbs"
    fi
    if [[ "${NODE_TYPE}" == "observer-boot" ]]; then
      # Passo 2.5.4: sem permissionamento on chain; permissionamento local de contas com lista vazia
      as_rbb "./rbb-cli config set '${ref}.environment.BESU_PERMISSIONS_ACCOUNTS_CONTRACT_ENABLED=false'"
      as_rbb "./rbb-cli config set '${ref}.environment.BESU_PERMISSIONS_NODES_CONTRACT_ENABLED=false'"
      as_rbb "./rbb-cli config set '${ref}.environment.BESU_PERMISSIONS_ACCOUNTS_CONFIG_FILE_ENABLED=true'"
      as_rbb "./rbb-cli config set '${ref}.environment.BESU_PERMISSIONS_ACCOUNTS_CONFIG_FILE=\"/var/lib/besu/permissioned-accounts.toml\"'"
      # Evita chaves duplicadas no compose (instanciar_observer-boot.md, passo 5)
      sed -i '/BESU_PERMISSIONS_ACCOUNTS_CONTRACT_ENABLED/d;/BESU_PERMISSIONS_NODES_CONTRACT_ENABLED/d' "${SN_DIR}/docker-compose.yml.hbs"
    fi
  fi
  # Variáveis extras (BESU_OPTS, Forest etc.) são reaplicadas a cada execução: permite atualizar nós
  # existentes com 'rbb-update-tools.sh --rerun-setup' (o 'docker compose up -d' recria o contêiner se mudou).
  # Aplicadas direto no infra.json com jq: o 'rbb-cli config set' não aceita valores com espaço.
  if [[ -n "${EXTRA_ENV}" ]]; then
    local extra_json
    if [[ "${EXTRA_ENV}" == \{* ]]; then
      extra_json="${EXTRA_ENV}"
    else
      # Formato antigo: "CHAVE=valor CHAVE2=valor2" (sem espaços nos valores)
      extra_json="$(printf '%s\n' ${EXTRA_ENV} | jq -R 'capture("^(?<k>[^=]+)=(?<v>.*)$") | {(.k): .v}' | jq -s 'add // {}')"
    fi
    jq --arg n "${NODE_NAME}" --argjson e "${extra_json}" '.nodes[$n].environment = ((.nodes[$n].environment // {}) + $e)' "${infra}" > "${infra}.tmp" \
      && install -o "${RBB_USER}" -g "${RBB_USER}" -m 0644 "${infra}.tmp" "${infra}" && rm -f "${infra}.tmp"
  fi

  local vol="${SN_DIR}/volumes/${NODE_NAME}"
  mkdir -p "${vol}"
  if [[ "${NODE_TYPE}" == "observer-boot" && ! -f "${vol}/permissioned-accounts.toml" ]]; then
    printf 'accounts-allowlist=[]\n' > "${vol}/permissioned-accounts.toml"
  fi
  # static-nodes.json vazio: os peers são definidos depois com 'rbb-node peers set' (passo 3 do roteiro)
  if [[ "${NODE_TYPE}" != "boot" && ! -f "${vol}/static-nodes.json" ]]; then
    printf '[]\n' > "${vol}/static-nodes.json"
  fi

  # Genesis (passo 3): fornecido pela infra ou copiado depois manualmente
  if [[ -f /etc/rbb/genesis.json && ! -f "${SN_DIR}/.env.configs/genesis.json" ]]; then
    cp /etc/rbb/genesis.json "${SN_DIR}/.env.configs/genesis.json"
  fi
  chown -R "${RBB_USER}:${RBB_USER}" "${SN_DIR}"

  as_rbb "./rbb-cli config render-templates" >/dev/null
  # Remove chaves duplicadas no environment (template da rede x sobrescritas do nó); ver rbb-node dedupe_compose
  /usr/local/bin/rbb-node render >/dev/null 2>&1 || true
}

# ---------------------------------------------------------------------------
# 6. Início do nó — passo 4 do roteiro
# ---------------------------------------------------------------------------
start_node() {
  if [[ ! -f "${SN_DIR}/.env.configs/genesis.json" ]]; then
    log "genesis.json ausente: Besu NÃO iniciado. Copie o genesis para ${SN_DIR}/.env.configs/ e execute 'rbb-node up'."
    return
  fi
  log "iniciando Besu (${BESU_IMAGE})"
  as_rbb "docker compose up -d"
  # Limpeza horária das gravações do Java Flight Recorder que o Besu deixa em /tmp do contêiner (ver rbb-node jfr-clean)
  cat > /etc/cron.hourly/rbb-jfr-clean <<CRON
#!/bin/sh
/usr/local/bin/rbb-node jfr-clean >/dev/null 2>&1
CRON
  chmod 0755 /etc/cron.hourly/rbb-jfr-clean
  install_peers_exporter
  # Vigia de peers: a cada 5 min; reinicia o Besu se ficar sem peers em 2 verificações seguidas (ver rbb-node watchdog)
  printf '*/5 * * * * root /usr/local/bin/rbb-node watchdog >/dev/null 2>&1\n' > /etc/cron.d/rbb-watchdog
  chmod 0644 /etc/cron.d/rbb-watchdog
  # Proxy JSON-RPC com métodos permitidos (opcional; ver rbb-node rpc-proxy)
  if [[ "${RPC_PROXY_ENABLED:-false}" == "true" ]]; then
    log "instalando o proxy JSON-RPC (${RPC_PROXY_SOURCE:-RBBNet/rbb-iac@main}, porta ${RPC_PROXY_PORT:-8546})"
    /usr/local/bin/rbb-node rpc-proxy install || log "rpc-proxy: falha na instalação (rode 'rbb-node rpc-proxy install' depois)"
  fi
  # Plugin de permissionamento (opcional; ver rbb-node plugin). Só em nó com banco já sincronizado:
  # um nó novo com o plugin não sincroniza do gênesis, então o bootstrap de uma VM nova sobe com a imagem padrão.
  if [[ "${PLUGIN_ENABLED:-false}" == "true" ]]; then
    if [[ -d "${SN_DIR}/volumes/${NODE_NAME}/database" && ! -f "${SN_DIR}/docker-compose.override.yml" ]]; then
      log "instalando o plugin de permissionamento (${PLUGIN_BESU_IMAGE})"
      /usr/local/bin/rbb-node plugin install || log "plugin: falha na instalação (rode 'rbb-node plugin install' depois)"
    elif [[ ! -d "${SN_DIR}/volumes/${NODE_NAME}/database" ]]; then
      log "plugin habilitado, mas o nó ainda não tem banco: sincronize com a imagem padrão e rode 'rbb-node plugin install'"
    fi
  fi
  # Monitoração automática de validators (opcional; ver rbb-node validator-monitor)
  if [[ "${NODE_TYPE}" == "validator" && "${VALIDATOR_MONITOR_ENABLED:-false}" == "true" ]]; then
    log "instalando a monitoração automática de validators (${VALIDATOR_MONITOR_REPO:-RBBNet/monitoracao-validadores}@${VALIDATOR_MONITOR_REF:-main})"
    /usr/local/bin/rbb-node validator-monitor install || log "monitoração de validators: falha na instalação (rode 'rbb-node validator-monitor install' depois)"
  fi
}

# Exportador de peers/disco/memória (porta 9546, só VPC) para o Prometheus da organização.
# O arquivo /usr/local/bin/rbb-peers-exporter vem do cloud-init (ou do rbb-update-tools.sh).
install_peers_exporter() {
  [[ -x /usr/local/bin/rbb-peers-exporter ]] || { log "rbb-peers-exporter ausente; pulando"; return; }
  [[ -f /etc/rbb/peers-map.json ]] || printf '[]\n' > /etc/rbb/peers-map.json
  cat > /etc/systemd/system/rbb-peers-exporter.service <<UNIT
[Unit]
Description=RBB peers/disk/memory exporter (Prometheus, porta 9546)
After=docker.service
[Service]
ExecStart=/usr/bin/python3 /usr/local/bin/rbb-peers-exporter
Restart=always
RestartSec=5
[Install]
WantedBy=multi-user.target
UNIT
  systemctl daemon-reload
  systemctl enable --now rbb-peers-exporter >/dev/null 2>&1
  systemctl restart rbb-peers-exporter
}

write_node_info() {
  rbb-node info > "${DATA_MOUNT}/node-info.json" 2>/dev/null || true
  chown "${RBB_USER}:${RBB_USER}" "${DATA_MOUNT}/node-info.json" 2>/dev/null || true
}

# VM de aplicação (tipo app): sem Besu. Usuário de serviço sem sudo e sem docker (pode usar serviços
# de usuário do systemd, com linger), node_exporter na 9100 para o Prometheus da organização e
# atualizações de segurança automáticas sem reinício automático.
# node_exporter (9100) e correções de segurança automáticas, comuns às VMs sem Besu (app e edge)
install_host_basics() {
  DEBIAN_FRONTEND=noninteractive apt-get install -y -q prometheus-node-exporter unattended-upgrades >/dev/null
  systemctl enable --now prometheus-node-exporter >/dev/null 2>&1
  cat > /etc/apt/apt.conf.d/52-rbb-unattended <<APT
// Gerado pelo bootstrap do rbb-iac: só correções de segurança, sem reinício automático
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
Unattended-Upgrade::Automatic-Reboot "false";
APT
  systemctl enable --now unattended-upgrades >/dev/null 2>&1 || true
}

setup_app_host() {
  local user="${APP_SERVICE_USER:-app}"
  if ! id "${user}" >/dev/null 2>&1; then
    useradd --create-home --shell /bin/bash "${user}"
    log "usuário de serviço ${user} criado (sem sudo, sem docker)"
  fi
  mkdir -p /srv/app && chown "${user}:${user}" /srv/app
  loginctl enable-linger "${user}" >/dev/null 2>&1 || true
  install_host_basics
  log "VM de aplicação pronta: usuário ${user}, /srv/app, node_exporter 9100, atualizações de segurança automáticas"
}

# VM de borda: Traefik (80/443) com certificados Let's Encrypt por desafio HTTP e rotas em arquivos
# (ver rbb-node edge). Roda como o usuário rbb em ${DATA_MOUNT}/edge; sem Besu.
setup_edge_host() {
  local dir="${DATA_MOUNT}/edge"
  install_host_basics
  install -d -o "${RBB_USER}" -g "${RBB_USER}" "${dir}" "${dir}/dynamic" "${dir}/acme"
  [[ -f "${dir}/acme/acme.json" ]] || { install -o "${RBB_USER}" -g "${RBB_USER}" -m 0600 /dev/null "${dir}/acme/acme.json"; }
  cat > "${dir}/traefik.yml" <<TRAEFIK
# Gerado pelo bootstrap do rbb-iac. Rotas: ${dir}/dynamic/*.yml (rbb-node edge add|remove)
entryPoints:
  web:
    address: ":80"
    http:
      redirections:
        entryPoint:
          to: websecure
          scheme: https
  websecure:
    address: ":443"
    http:
      tls:
        certResolver: le
providers:
  file:
    directory: /etc/traefik/dynamic
    watch: true
certificatesResolvers:
  le:
    acme:
      email: "${EDGE_ACME_EMAIL}"
      storage: /etc/traefik/acme/acme.json
      httpChallenge:
        entryPoint: web
api:
  dashboard: false
ping: {}
log:
  level: INFO
accessLog:
  filePath: /dev/stdout
TRAEFIK
  cat > "${dir}/docker-compose.yml" <<COMPOSE
services:
  traefik:
    image: ${EDGE_TRAEFIK_IMAGE}
    restart: unless-stopped
    ports:
      - "80:80"
      - "443:443"
    volumes:
      - ./traefik.yml:/etc/traefik/traefik.yml:ro
      - ./dynamic:/etc/traefik/dynamic:ro
      - ./acme:/etc/traefik/acme
    healthcheck:
      test: ["CMD", "traefik", "healthcheck", "--ping"]
      interval: 30s
      timeout: 5s
      retries: 3
    logging:
      driver: json-file
      options: { max-size: "20m", max-file: "5" }
COMPOSE
  chown "${RBB_USER}:${RBB_USER}" "${dir}/traefik.yml" "${dir}/docker-compose.yml"
  sudo -u "${RBB_USER}" -H bash -c "cd '${dir}' && docker compose up -d" >/dev/null 2>&1 || log "edge: falha ao subir o Traefik (rode 'rbb-node edge status')"
  log "VM de borda pronta: Traefik ${EDGE_TRAEFIK_IMAGE} em 80/443, rotas em ${dir}/dynamic, node_exporter 9100"
}

main() {
  log "bootstrap ${NODE_NAME} (${NODE_TYPE}) org=${ORGANIZATION} rede=${RBB_NETWORK}"
  install_docker
  mount_data_volume
  if [[ "${NODE_TYPE}" == "app" ]]; then
    setup_app_host
    log "bootstrap concluído"
    return
  fi
  create_user
  if [[ "${NODE_TYPE}" == "edge" ]]; then
    setup_edge_host
    log "bootstrap concluído"
    return
  fi
  install_start_network
  if [[ "${NODE_TYPE}" == "prometheus" ]]; then
    /usr/local/sbin/rbb-prometheus-setup
  else
    configure_node
    start_node
    write_node_info
  fi
  log "bootstrap concluído"
}

main "$@"
