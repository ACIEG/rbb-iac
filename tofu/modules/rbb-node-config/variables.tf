# Módulo AGNÓSTICO de provedor de nuvem.
# Recebe a descrição de um nó RBB e produz (a) o cloud-init que configura o nó
# seguindo o roteiro de adição de nós da RBB e (b) a lista de regras de
# firewall que o provedor deve aplicar. Nenhum recurso de nuvem é criado aqui.

variable "organization" {
  description = "Nome curto da organização (minúsculas, sem espaços). Usado em nomes de hosts e rótulos de monitoração."
  type        = string
  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]{0,30}$", var.organization))
    error_message = "organization deve ter apenas letras minúsculas, números e hífens."
  }
}

variable "organization_name" {
  description = "Nome do partícipe como consta em participantes/<rede>/nodes.json (ex.: BNDES, PUC-Rio). Padrão: organization em maiúsculas."
  type        = string
  default     = null
}

variable "rbb_network" {
  description = "Rede RBB à qual o nó pertence: 'lab' (testnet) ou 'piloto' (mainnet)."
  type        = string
  validation {
    condition     = contains(["lab", "piloto"], var.rbb_network)
    error_message = "rbb_network deve ser 'lab' ou 'piloto'."
  }
}

variable "node" {
  description = "Descrição do nó, conforme o padrão de nomes da RBB (<tipo><sequencial>, ex.: validator01)."
  type = object({
    name         = string
    type         = string # boot | validator | writer | observer-boot | observer | prometheus | app | edge
    p2p_port     = optional(number, 30303)
    rpc_port     = optional(number, 8545)
    metrics_port = optional(number, 9545)
    # true: o endereço P2P anunciado é o IP público e a porta P2P fica aberta
    #       para os demais partícipes (boot, validator, observer-boot).
    # false: o endereço P2P anunciado é o IP privado e a porta P2P só é
    #        alcançável de dentro da VPC (writer de partícipe associado).
    p2p_public = optional(bool)
    # Expor a porta RPC publicamente (somente faz sentido para observer-boot,
    # que já bloqueia transações por permissionamento local de contas).
    rpc_public = optional(bool, false)
    # Nó archive: Forest + sync FULL (guarda estado histórico completo). Só para observer.
    archive = optional(bool, false)
    # Variáveis de ambiente extras do Besu (BESU_*), aplicadas via rbb-cli.
    extra_env = optional(map(string), {})
    # Tipo app: usuário de serviço (sem sudo) que opera a aplicação na VM.
    service_user = optional(string)
    # RPC: aceitar chamadas de toda a VPC (padrão) ou só de rpc_cidrs. Com false, nomeie quem chama em rpc_cidrs
    # ou use rpc_proxy para expor só métodos permitidos a origens específicas.
    rpc_from_vpc = optional(bool, true)
    # Proxy JSON-RPC com lista de métodos permitidos (tools/rbb-rpc-proxy) na frente do RPC do nó.
    rpc_proxy = optional(object({
      enabled    = optional(bool, false)
      port       = optional(number, 8546)
      from_cidrs = optional(list(string), [])              # quem pode chamar o proxy (ex.: IP da VM de aplicação)
      allow      = optional(list(string), [])              # métodos permitidos; vazio = padrão do proxy (leitura eth_/net_ + eth_sendRawTransaction)
      source     = optional(string, "RBBNet/rbb-iac@main") # owner/repo@ref de onde o código do proxy é baixado
    }), {})
  })
  validation {
    condition     = contains(["boot", "validator", "writer", "observer-boot", "observer", "prometheus", "app", "edge"], var.node.type)
    error_message = "node.type deve ser boot, validator, writer, observer-boot, observer, prometheus, app ou edge."
  }
  validation {
    condition     = can(regex("^${var.node.type}[0-9]{2}$", var.node.name))
    error_message = "node.name deve ser <tipo><sequencial> com dois dígitos (ex.: boot01, observer-boot01, observer01)."
  }
  validation {
    condition     = !var.node.archive || var.node.type == "observer"
    error_message = "archive = true só é permitido em nós observer (nós núcleo devem usar Bonsai, o padrão do Besu)."
  }
  validation {
    condition     = !var.node.rpc_public || var.node.type == "observer-boot"
    error_message = "rpc_public = true só é permitido em observer-boot. A porta RPC de boot, validator, writer e observer nunca deve ser exposta à internet (roteiro_adicao_nos.md, 2.1)."
  }
}

variable "ssh_authorized_keys" {
  description = "Chaves públicas SSH adicionais autorizadas no usuário administrador da VM (ex.: chave institucional da organização, além da chave do operador). Rotação posterior: scripts/rbb-ssh-keys.sh."
  type        = list(string)
  default     = []
}

variable "private_ip" {
  description = "IP privado (interno à VPC) do nó."
  type        = string
}

variable "public_ip" {
  description = "IP público do nó, se houver. Obrigatório quando p2p_public = true."
  type        = string
  default     = null
}

variable "vpc_cidr" {
  description = "CIDR da rede interna. Usado para liberar RPC/métricas/P2P interno apenas entre os nós da própria organização."
  type        = string
}

variable "admin_ssh_cidrs" {
  description = "CIDRs com permissão de SSH (porta 22) nos nós."
  type        = list(string)
}

variable "participant_cidrs" {
  description = "CIDRs dos demais partícipes (fallback para P2P dos nós núcleo e Prometheus 8443). Use ['0.0.0.0/0'] para qualquer origem."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "peer_cidrs" {
  description = <<-EOT
    CIDRs por papel, conforme o passo 9 do roteiro (gerados por rbb-sync-participantes.sh em network/participants.json):
      validators: origem permitida no P2P dos validators (validators das outras organizações)
      boots:      origem permitida no P2P dos boots (boots, writers de parceiros e observer-boots das outras organizações)
      prometheus: origem permitida em 8443 do Prometheus (Prometheus das outras organizações)
    Quando um papel é nulo, usa participant_cidrs.
  EOT
  type = object({
    validators = optional(list(string))
    boots      = optional(list(string))
    prometheus = optional(list(string))
  })
  default = {}
}

variable "hostname_public" {
  description = "Nome DNS público do nó (opcional; entra em hostNames do nodes.json). Ex.: rbb-validator01.exemplo.org.br"
  type        = string
  default     = null
}

variable "rpc_cidrs" {
  description = "CIDRs com acesso à porta RPC (além da VPC). Ex.: rede das aplicações da organização."
  type        = list(string)
  default     = []
}

variable "genesis_json" {
  description = "Conteúdo do genesis.json da rede (obtido em RBBNet/participantes/<rede>/genesis.json). Se nulo, o nó é preparado mas o Besu não é iniciado."
  type        = string
  default     = null
  sensitive   = false
}

variable "compose_template" {
  description = "Conteúdo de um docker-compose.yml.hbs específico da rede (ex.: participantes/piloto/docker-compose.yml.hbs). Nulo = usa o do start-network."
  type        = string
  default     = null
}

variable "start_network_version" {
  description = "Tag do repositório RBBNet/start-network (rbb-cli) a ser usada."
  type        = string
  default     = "v1.2.0"
}

variable "besu_image" {
  description = "Imagem do Besu. A RBB exige <= 25.5.0 (permissionamento on chain nativo)."
  type        = string
  default     = "hyperledger/besu:25.5.0"
}

variable "rbb_cli_image" {
  description = "Imagem docker do rbb-cli."
  type        = string
  default     = "bndes/rbb:latest"
}

variable "container_cpus" {
  description = "Limite de CPUs do contêiner Besu (CPUS_LIMIT_BESU_CONTAINER)."
  type        = number
  default     = 2
}

variable "container_memory" {
  description = "Limite de memória do contêiner Besu (MEMORY_LIMIT_BESU_CONTAINER), ex.: 6G."
  type        = string
  default     = "6G"
}

variable "jvm_heap" {
  description = "Teto de heap da JVM do Besu (-Xmx), ex.: 1536m, 3g. Nulo = metade de container_memory. Sem teto, a JVM cresce até o limite do contêiner e é morta por falta de memória (OOM), reiniciando o nó em loop."
  type        = string
  default     = null
}

variable "data_mount" {
  description = "Ponto de montagem do volume de dados (onde ficam start-network/ e volumes/)."
  type        = string
  default     = "/srv/rbb"
}

variable "data_volume" {
  description = "Se true, o bootstrap procura um disco extra não formatado, formata (ext4) e monta em data_mount."
  type        = bool
  default     = true
}

variable "timezone" {
  type    = string
  default = "America/Sao_Paulo"
}

variable "prometheus_targets" {
  description = "Somente para nós prometheus: alvos locais a coletar (nós Besu da organização)."
  type = list(object({
    name = string
    ip   = string
    port = number
  }))
  default = []
}

variable "prometheus_federation_targets" {
  description = "Somente para nós prometheus: Prometheus de outras organizações (host:8443, mTLS) e nome da organização."
  type = list(object({
    organization = string
    target       = string
  }))
  default = []
}

variable "ssh_user" {
  description = "Usuário padrão da imagem (usado apenas em mensagens de ajuda)."
  type        = string
  default     = "ubuntu"
}

variable "ssh_cidrs_override" {
  description = "Se definido, substitui as origens de SSH (admin_ssh_cidrs + VPC). Usado no tipo app: só o nó de salto."
  type        = list(string)
  default     = null
}

variable "metrics_from_cidrs" {
  description = "Origens permitidas nas portas de métricas (Besu 9545, exportador 9546, node_exporter 9100). Nulo = VPC inteira; o stack passa o IP do Prometheus da organização."
  type        = list(string)
  default     = null
}

variable "prometheus_app_targets" {
  description = "Somente para nós prometheus: VMs de aplicação (tipo app) a coletar no job app (node_exporter)."
  type = list(object({
    name = string
    ip   = string
    port = number
  }))
  default = []
}

variable "validator_monitor" {
  description = <<-EOT
    Monitoração automática de validators (RBBNet/monitoracao-validadores), instalada nos nós validator quando enabled = true.
    A cada interval_seconds consulta qbft_getSignerMetrics dos últimos block_interval blocos no próprio validator e vota
    (qbft_proposeValidatorVote) pela exclusão de quem não propôs nenhum bloco, como a rede espera de cada partícipe.
    repo é owner/repo no GitHub e ref uma branch, tag ou commit (o código é baixado como tarball, sem git).
  EOT
  type = object({
    enabled          = optional(bool, false)
    repo             = optional(string, "RBBNet/monitoracao-validadores")
    ref              = optional(string, "main")
    block_interval   = optional(number, 2000)
    interval_seconds = optional(number, 300)
    image            = optional(string, "node:24-alpine")
  })
  default = {}
}

variable "permissioning_plugin" {
  description = <<-EOT
    Plugin de permissionamento on-chain da RBB (RBBNet/besu-permissioning-plugin), que substitui o permissionamento
    nativo removido do Besu a partir da 25.6. Versões fixadas: imagem do Besu compatível, URL do jar do release e seu SHA-256.
    enabled liga o plugin nos nós (pode ser sobreposto por nó em nodes[*].permissioning_plugin). A instalação troca a
    imagem do Besu e monta o jar via docker-compose.override.yml, mantendo chave e banco (rbb-node plugin install).
    Só para nós já sincronizados: um nó novo sobe com a imagem padrão e recebe o plugin depois de sincronizar.
  EOT
  type = object({
    enabled    = optional(bool, false)
    besu_image = optional(string, "hyperledger/besu:25.12.0@sha256:4ef9e934bb321d916ff245981fd65100dc41446b26b2bed47a2b7d09139a3cbe")
    jar_url    = optional(string, "https://github.com/RBBNet/besu-permissioning-plugin/releases/download/v1.0.0-rc.2/besu-plugin-permissioning.jar")
    jar_sha256 = optional(string, "adcf767aa6583877b123a6f726757123d50200b202ab83ea403591e10ea9deed")
  })
  default = {}
}

variable "observer_boot_p2p_public" {
  description = <<-EOT
    Se true (padrão, como no roteiro), o P2P dos observer-boots aceita qualquer origem da internet, para observadores
    externos. Se false, aceita só a VPC (os observers próprios): parceiros não se conectam ao observer-boot de outra
    organização, então não há regra por parceiro, o que também poupa a cota de regras de firewall da conta. Mitigação
    temporária quando há vulnerabilidade sem correção na JVM do Besu e não existem observadores externos.
  EOT
  type        = bool
  default     = true
}

variable "edge" {
  description = <<-EOT
    VM de borda (tipo edge): Traefik com TLS automático (Let's Encrypt, desafio HTTP) na frente de serviços internos
    da organização (Grafana, página de consulta pública etc.). acme_email recebe os avisos de expiração do Let's Encrypt;
    traefik_image fixa a versão do Traefik. As rotas são criadas no próprio nó com 'rbb-node edge add <host> <url>'.
  EOT
  type = object({
    acme_email    = optional(string, "")
    traefik_image = optional(string, "traefik:v3.3")
  })
  default = {}
}

variable "prometheus_ui_cidrs" {
  description = "Origens extras (CIDR) autorizadas na porta 443 do nó prometheus (interface do Prometheus e Grafana), além de admin_ssh_cidrs. Ex.: a VM de borda que publica o Grafana."
  type        = list(string)
  default     = []
}
