locals {
  is_besu = !contains(["prometheus", "app", "edge"], var.node.type)
  is_app  = var.node.type == "app"
  is_edge = var.node.type == "edge"

  organization_name = coalesce(var.organization_name, upper(var.organization))

  # Regra do roteiro: boot, validator e observer-boot são alcançáveis
  # externamente; writer de partícipe associado e observer interno (archive) são internos.
  p2p_public = coalesce(var.node.p2p_public, contains(["boot", "validator", "observer-boot"], var.node.type))

  # Observer archive (instanciar_observer.md + explorador do TCU): Forest + FULL.
  archive_env = var.node.archive ? { BESU_DATA_STORAGE_FORMAT = "FOREST", BESU_SYNC_MODE = "FULL" } : {}

  # Teto de heap da JVM: metade do limite de memória do contêiner (o restante fica para o RocksDB,
  # que aloca fora do heap). Sem isso o processo estoura o cgroup e é morto (OOM) em loop.
  mem_match = regex("^([0-9]+)([GgMm])$", var.container_memory)
  mem_mb    = tonumber(local.mem_match[0]) * (lower(local.mem_match[1]) == "g" ? 1024 : 1)
  jvm_heap  = coalesce(var.jvm_heap, "${floor(local.mem_mb / 2)}m")
  jvm_env   = local.is_besu ? { BESU_OPTS = "-Xmx${local.jvm_heap}" } : {}
  extra_env = merge(local.jvm_env, local.archive_env, var.node.extra_env)

  p2p_host    = local.p2p_public ? var.public_ip : var.private_ip
  p2p_address = local.is_besu ? "${local.p2p_host}:${var.node.p2p_port}" : null

  hostname = "${var.organization}-${var.rbb_network}-${var.node.name}"

  # Passo 9 do roteiro: validators aceitam validators; boots aceitam boots e writers de parceiros;
  # observer-boot é público para qualquer observer; writer de associado só na VPC.
  peer_cidrs = {
    validator = coalesce(var.peer_cidrs.validators, var.participant_cidrs)
    boot      = coalesce(var.peer_cidrs.boots, var.participant_cidrs)
    prom      = coalesce(var.peer_cidrs.prometheus, var.participant_cidrs)
  }
  # A VPC entra sempre: as conexões internas da organização (writer -> boot, validator -> boot,
  # observer-boot -> boot, observer -> observer-boot) usam IP interno (roteiro, passo 9).
  p2p_cidrs = distinct(concat([var.vpc_cidr], (
    var.node.type == "observer-boot" ? (var.observer_boot_p2p_public ? ["0.0.0.0/0"] : []) :
    !local.p2p_public ? [] :
    var.node.type == "validator" ? local.peer_cidrs.validator :
    var.node.type == "boot" ? local.peer_cidrs.boot :
    var.participant_cidrs # writer de parceiro (p2p_public = true): boots das outras organizações
  )))

  rpc_cidrs    = distinct(concat(var.node.rpc_from_vpc ? [var.vpc_cidr] : [], var.rpc_cidrs, var.node.rpc_public ? ["0.0.0.0/0"] : []))
  metrics_from = coalesce(var.metrics_from_cidrs, [var.vpc_cidr])

  # SSH: dos administradores e de dentro da VPC (salto por um nó com IP público para nós privados)
  ssh_rules = [
    for cidr in(var.ssh_cidrs_override != null ? var.ssh_cidrs_override : distinct(concat(var.admin_ssh_cidrs, [var.vpc_cidr]))) : {
      key         = "ssh-${cidr}"
      description = "SSH administrativo"
      direction   = "ingress"
      protocol    = "tcp"
      port_min    = 22
      port_max    = 22
      cidr        = cidr
    }
  ]

  # UDP (discovery) só onde o roteiro manda (passo 9): boots e observer-boots. Validators, writers e
  # observers rodam com discovery desligado; abrir UDP neles não é recomendado.
  p2p_udp = contains(["boot", "observer-boot"], var.node.type)

  besu_rules = local.is_besu ? concat(
    flatten([
      for cidr in local.p2p_cidrs : concat(
        [{
          key         = "p2p-tcp-${cidr}"
          description = "Besu P2P RLPx TCP"
          direction   = "ingress"
          protocol    = "tcp"
          port_min    = var.node.p2p_port
          port_max    = var.node.p2p_port
          cidr        = cidr
        }],
        local.p2p_udp ? [{
          key         = "p2p-udp-${cidr}"
          description = "Besu P2P discovery UDP"
          direction   = "ingress"
          protocol    = "udp"
          port_min    = var.node.p2p_port
          port_max    = var.node.p2p_port
          cidr        = cidr
        }] : []
      )
    ]),
    [
      for cidr in local.rpc_cidrs : {
        key         = "rpc-${cidr}"
        description = "Besu JSON-RPC HTTP"
        direction   = "ingress"
        protocol    = "tcp"
        port_min    = var.node.rpc_port
        port_max    = var.node.rpc_port
        cidr        = cidr
      }
    ],
    flatten([
      for cidr in local.metrics_from : [{
        key         = "metrics-${cidr}"
        description = "Metricas Besu para o Prometheus da organizacao"
        direction   = "ingress"
        protocol    = "tcp"
        port_min    = var.node.metrics_port
        port_max    = var.node.metrics_port
        cidr        = cidr
        }, {
        key         = "exporter-${cidr}"
        description = "Exportador rbb-peers (peers, disco, memoria) para o Prometheus da organizacao"
        direction   = "ingress"
        protocol    = "tcp"
        port_min    = 9546
        port_max    = 9546
        cidr        = cidr
      }]
    ]),
    [
      for cidr in var.node.rpc_proxy.enabled ? var.node.rpc_proxy.from_cidrs : [] : {
        key         = "rpc-proxy-${cidr}"
        description = "Proxy JSON-RPC com metodos permitidos (rbb-rpc-proxy)"
        direction   = "ingress"
        protocol    = "tcp"
        port_min    = var.node.rpc_proxy.port
        port_max    = var.node.rpc_proxy.port
        cidr        = cidr
      }
    ]
  ) : []

  prometheus_rules = var.node.type == "prometheus" ? concat(
    [
      for cidr in local.peer_cidrs.prom : {
        key         = "prom-mtls-${cidr}"
        description = "Prometheus federado NGINX mTLS"
        direction   = "ingress"
        protocol    = "tcp"
        port_min    = 8443
        port_max    = 8443
        cidr        = cidr
      }
    ],
    [
      for cidr in distinct(concat(var.admin_ssh_cidrs, var.prometheus_ui_cidrs)) : {
        key         = "prom-ui-${cidr}"
        description = "Interface web do Prometheus TLS e senha"
        direction   = "ingress"
        protocol    = "tcp"
        port_min    = 443
        port_max    = 443
        cidr        = cidr
      }
    ],
    [
      {
        key         = "prom-vpc"
        description = "Prometheus interno"
        direction   = "ingress"
        protocol    = "tcp"
        port_min    = 9090
        port_max    = 9090
        cidr        = var.vpc_cidr
      }
    ]
  ) : []

  egress_rules = [
    {
      key         = "egress-all"
      description = "Saida irrestrita"
      direction   = "egress"
      protocol    = null
      port_min    = null
      port_max    = null
      cidr        = "0.0.0.0/0"
    }
  ]

  # VM de aplicação: só o node_exporter (9100) para o Prometheus da organização
  app_rules = local.is_app ? [
    for cidr in local.metrics_from : {
      key         = "node-exporter-${cidr}"
      description = "node_exporter da VM de aplicacao para o Prometheus da organizacao"
      direction   = "ingress"
      protocol    = "tcp"
      port_min    = 9100
      port_max    = 9100
      cidr        = cidr
    }
  ] : []

  # VM de borda: HTTP/HTTPS da internet (Traefik) e node_exporter (9100) para o Prometheus da organização
  edge_rules = local.is_edge ? concat(
    [
      for port in [80, 443] : {
        key         = "edge-${port}"
        description = port == 80 ? "Traefik HTTP redirecionamento e desafio ACME" : "Traefik HTTPS"
        direction   = "ingress"
        protocol    = "tcp"
        port_min    = port
        port_max    = port
        cidr        = "0.0.0.0/0"
      }
    ],
    [
      for cidr in local.metrics_from : {
        key         = "node-exporter-${cidr}"
        description = "node_exporter da VM de borda para o Prometheus da organizacao"
        direction   = "ingress"
        protocol    = "tcp"
        port_min    = 9100
        port_max    = 9100
        cidr        = cidr
      }
    ]
  ) : []

  firewall_rules = concat(local.ssh_rules, local.besu_rules, local.prometheus_rules, local.app_rules, local.edge_rules, local.egress_rules)

  node_env = {
    NODE_NAME             = var.node.name
    NODE_TYPE             = var.node.type
    ORGANIZATION          = var.organization
    ORGANIZATION_NAME     = local.organization_name
    RBB_NETWORK           = var.rbb_network
    HOSTNAME_FQDN         = local.hostname
    HOSTNAME_PUBLIC       = var.hostname_public == null ? "" : var.hostname_public
    P2P_PORT              = var.node.p2p_port
    RPC_PORT              = var.node.rpc_port
    METRICS_PORT          = var.node.metrics_port
    P2P_ADDRESS           = local.p2p_address == null ? "" : local.p2p_address
    P2P_PUBLIC            = local.p2p_public
    PRIVATE_IP            = var.private_ip
    PUBLIC_IP             = var.public_ip == null ? "" : var.public_ip
    START_NETWORK_VERSION = var.start_network_version
    BESU_IMAGE            = var.besu_image
    RBB_CLI_IMAGE         = var.rbb_cli_image
    CONTAINER_CPUS        = var.container_cpus
    CONTAINER_MEMORY      = var.container_memory
    DATA_MOUNT            = var.data_mount
    DATA_VOLUME           = var.data_volume
    HAS_GENESIS           = var.genesis_json != null
    ARCHIVE               = var.node.archive
    APP_SERVICE_USER      = var.node.service_user == null ? "" : var.node.service_user
    RPC_PROXY_ENABLED     = var.node.rpc_proxy.enabled
    RPC_PROXY_PORT        = var.node.rpc_proxy.port
    RPC_PROXY_ALLOW       = join(",", var.node.rpc_proxy.allow)
    RPC_PROXY_SOURCE      = var.node.rpc_proxy.source
    # Monitoração automática de validators (só tem efeito em nós validator; ver rbb-node validator-monitor)
    VALIDATOR_MONITOR_ENABLED          = var.validator_monitor.enabled
    VALIDATOR_MONITOR_REPO             = var.validator_monitor.repo
    VALIDATOR_MONITOR_REF              = var.validator_monitor.ref
    VALIDATOR_MONITOR_BLOCK_INTERVAL   = var.validator_monitor.block_interval
    VALIDATOR_MONITOR_INTERVAL_SECONDS = var.validator_monitor.interval_seconds
    VALIDATOR_MONITOR_IMAGE            = var.validator_monitor.image
    # VM de borda (ver rbb-node edge)
    EDGE_ACME_EMAIL    = var.edge.acme_email
    EDGE_TRAEFIK_IMAGE = var.edge.traefik_image
    # Plugin de permissionamento (ver rbb-node plugin)
    PLUGIN_ENABLED    = var.permissioning_plugin.enabled
    PLUGIN_BESU_IMAGE = var.permissioning_plugin.besu_image
    PLUGIN_JAR_URL    = var.permissioning_plugin.jar_url
    PLUGIN_JAR_SHA256 = var.permissioning_plugin.jar_sha256
  }

  node_env_file = join("\n", concat(
    [for k, v in local.node_env : "${k}=${jsonencode(tostring(v))}"],
    # Objeto JSON (valores podem ter espaços e "=", ex.: BESU_OPTS="-Xmx3g -XX:..."); aplicado com jq no infra.json
    ["EXTRA_ENV=${jsonencode(jsonencode(local.extra_env))}"]
  ))

  prometheus_config = templatefile("${path.module}/templates/prometheus.yml.tftpl", {})

  # Alvos em formato file_sd do Prometheus
  prometheus_local_targets = jsonencode([
    for t in var.prometheus_targets : {
      targets = ["${t.ip}:${t.port}"]
      labels  = { node = t.name, organization = local.organization_name, network = "rbb${var.rbb_network == "lab" ? "-lab" : ""}" }
    }
  ])
  prometheus_federation_targets = jsonencode([
    for f in var.prometheus_federation_targets : {
      targets = [f.target]
      labels  = { organization = f.organization }
    }
  ])
  prometheus_app_targets = jsonencode([
    for t in var.prometheus_app_targets : {
      targets = ["${t.ip}:${t.port}"]
      labels  = { node = t.name, organization = local.organization_name, network = "rbb${var.rbb_network == "lab" ? "-lab" : ""}" }
    }
  ])

  user_data = templatefile("${path.module}/templates/cloud-init.yaml.tftpl", {
    hostname                      = local.hostname
    timezone                      = var.timezone
    ssh_authorized_keys           = var.ssh_authorized_keys
    node_env_b64                  = base64gzip(local.node_env_file)
    setup_b64                     = base64gzip(file("${path.module}/files/rbb-node-setup.sh"))
    cli_b64                       = base64gzip(file("${path.module}/files/rbb-node"))
    genesis_b64                   = var.genesis_json == null ? null : base64gzip(var.genesis_json)
    compose_template_b64          = var.compose_template == null ? null : base64gzip(var.compose_template)
    is_prometheus                 = var.node.type == "prometheus"
    prometheus_b64                = base64gzip(local.prometheus_config)
    prometheus_rules              = base64gzip(file("${path.module}/files/prometheus-rules.yml"))
    prometheus_local_targets      = base64gzip(local.prometheus_local_targets)
    prometheus_federation_targets = base64gzip(local.prometheus_federation_targets)
    prometheus_app_targets        = base64gzip(local.prometheus_app_targets)
    prometheus_nginx              = base64gzip(file("${path.module}/files/prometheus-nginx.conf"))
    prometheus_setup              = base64gzip(file("${path.module}/files/prometheus-setup.sh"))
    prometheus_docker             = base64gzip(file("${path.module}/files/prometheus-compose.yml"))
    exporter_b64                  = base64gzip(file("${path.module}/files/rbb-peers-exporter.py"))
    prometheus_blackbox           = base64gzip(file("${path.module}/files/prometheus-blackbox.yml"))
    grafana_datasources           = base64gzip(file("${path.module}/files/grafana-datasources.yml"))
    grafana_dashboards            = base64gzip(file("${path.module}/files/grafana-dashboards.yml"))
    grafana_dashboard_nos         = base64gzip(file("${path.module}/files/grafana-dashboard-nos.json"))
    grafana_dashboard_consenso    = base64gzip(file("${path.module}/files/grafana-dashboard-consenso.json"))
  })
}
