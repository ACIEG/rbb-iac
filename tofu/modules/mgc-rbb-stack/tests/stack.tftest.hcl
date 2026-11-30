# Testes sem credenciais: o provider mgc é simulado (mock_provider).
# Executar: tofu test  (dentro de modules/mgc-rbb-stack)

mock_provider "mgc" {
  mock_resource "mgc_network_public_ips" {
    defaults = {
      public_ip = "200.1.2.3"
    }
  }
}

variables {
  organization         = "exemplo"
  rbb_network          = "lab"
  availability_zone    = "br-se1-a"
  default_machine_type = "BV2-4-20"
  ssh_public_key       = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITESTKEYTESTKEYTESTKEYTESTKEYTESTKEYTESTKEY teste"
  ssh_authorized_keys  = ["ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIINSTITUCIONALINSTITUCIONALINSTITUCIONAL admin@org"]
  admin_ssh_cidrs      = ["203.0.113.0/24"]
  genesis_json         = "{\"config\":{\"chainId\":648629}}"
  nodes = {
    boot01          = { type = "boot" }
    validator01     = { type = "validator" }
    writer01        = { type = "writer" }
    observer-boot01 = { type = "observer-boot", rpc_public = true }
    observer01      = { type = "observer", archive = true }
    prometheus01    = { type = "prometheus", data_volume_size = 0 }
  }
}

run "topologia_associado" {
  command = plan

  assert {
    condition     = length(mgc_virtual_machine_instances.node) == 6
    error_message = "Deveriam existir 6 VMs."
  }
  assert {
    condition     = length(mgc_block_storage_volumes.data) == 5 && length(mgc_block_storage_volumes.data_protected) == 0
    error_message = "Prometheus não deve ter volume de dados; os 5 nós Besu devem (sem proteção em lab)."
  }
  assert {
    condition     = length(mgc_network_public_ips.this) == 6
    error_message = "Todos os nós têm IP público por padrão."
  }
  assert {
    condition     = length(mgc_network_nat_gateway.this) == 0
    error_message = "Sem nós privados, não deve haver NAT gateway."
  }
  assert {
    condition     = output.nodes["writer01"].p2p_public == false && output.nodes["writer01"].p2p_address == "10.120.1.31:30303"
    error_message = "Writer de associado anuncia o IP interno."
  }
  assert {
    condition     = output.nodes["validator01"].p2p_public == true && output.nodes["validator01"].p2p_address == "200.1.2.3:30303"
    error_message = "Validator anuncia o IP público."
  }
  assert {
    condition     = output.nodes["boot01"].private_ip == "10.120.1.11" && output.nodes["observer-boot01"].private_ip == "10.120.1.41" && output.nodes["prometheus01"].private_ip == "10.120.1.61"
    error_message = "IPs privados devem derivar do tipo e do sequencial (estáveis ao adicionar/remover nós)."
  }
  # Firewall: writer sem P2P público; observer-boot com P2P e RPC públicos; prometheus com 443
  assert {
    condition     = !contains([for r in module.node_config["writer01"].firewall_rules : r.cidr if r.protocol == "tcp" && r.port_min == 30303], "0.0.0.0/0")
    error_message = "Writer não pode expor P2P para a internet."
  }
  assert {
    condition     = contains([for r in module.node_config["observer-boot01"].firewall_rules : r.cidr if r.port_min == 8545], "0.0.0.0/0")
    error_message = "observer-boot com rpc_public deve liberar RPC público."
  }
  assert {
    condition     = contains([for r in module.node_config["prometheus01"].firewall_rules : r.port_min], 8443) && contains([for r in module.node_config["prometheus01"].firewall_rules : r.port_min], 443)
    error_message = "Prometheus deve liberar 8443 (mTLS federado) e 443 (UI)."
  }
  assert {
    condition     = alltrue([for k in keys(var.nodes) : module.node_config[k].user_data_size < 65000])
    error_message = "cloud-init acima do limite."
  }
  assert {
    condition     = alltrue([for k in keys(var.nodes) : startswith(module.node_config[k].user_data, "#cloud-config")])
    error_message = "user_data deve ser cloud-config."
  }
  assert {
    condition     = alltrue([for k in keys(var.nodes) : strcontains(module.node_config[k].user_data, "ssh_authorized_keys:")])
    error_message = "Chaves SSH adicionais devem entrar no cloud-init de todos os nós."
  }
  assert {
    condition     = length(output.prometheus_targets) == 5
    error_message = "Prometheus deve coletar os 5 nós Besu (incluindo o observer)."
  }
  assert {
    condition     = output.nodes["observer01"].p2p_public == false && tolist([for r in module.node_config["observer01"].firewall_rules : r.cidr if r.port_min == 30303]) == tolist(["10.120.0.0/16"])
    error_message = "Observer interno: P2P só na VPC e só TCP (discovery desligado)."
  }
  assert {
    condition     = module.node_config["observer01"].archive_env["BESU_DATA_STORAGE_FORMAT"] == "FOREST" && module.node_config["observer01"].archive_env["BESU_SYNC_MODE"] == "FULL"
    error_message = "archive = true deve configurar Forest + sync FULL."
  }
  assert {
    condition     = module.node_config["boot01"].jvm_heap == "3072m" && module.node_config["prometheus01"].jvm_heap == null
    error_message = "Heap padrão = metade de container_memory (6G -> 3072m); prometheus não tem JVM."
  }
}

run "piloto_protege_volumes" {
  command = plan

  variables {
    rbb_network = "piloto"
  }

  assert {
    condition     = length(mgc_block_storage_volumes.data_protected) == 5 && length(mgc_block_storage_volumes.data) == 0
    error_message = "Em piloto os volumes devem usar prevent_destroy."
  }
  assert {
    condition     = length(mgc_block_storage_volume_attachment.data) == 5
    error_message = "Todos os volumes devem ser anexados."
  }
}

run "firewall_por_papel" {
  command = plan

  variables {
    peer_cidrs = {
      validators = ["198.51.100.1/32", "198.51.100.2/32"]
      boots      = ["198.51.100.3/32"]
      prometheus = ["198.51.100.4/32"]
    }
    dns_domain = "exemplo.org.br"
  }

  assert {
    condition     = tolist(sort([for r in module.node_config["validator01"].firewall_rules : r.cidr if r.port_min == 30303 && r.protocol == "tcp"])) == tolist(["10.120.0.0/16", "198.51.100.1/32", "198.51.100.2/32"])
    error_message = "P2P do validator deve aceitar a VPC (boot próprio) e os validators das outras organizações."
  }
  assert {
    condition     = tolist(sort([for r in module.node_config["boot01"].firewall_rules : r.cidr if r.port_min == 30303 && r.protocol == "udp"])) == tolist(["10.120.0.0/16", "198.51.100.3/32"])
    error_message = "P2P (UDP) do boot deve aceitar a VPC (nós internos) e os boots/writers parceiros."
  }
  assert {
    condition     = length([for r in module.node_config["validator01"].firewall_rules : r if r.port_min == 30303 && r.protocol == "udp"]) == 0 && length([for r in module.node_config["writer01"].firewall_rules : r if r.protocol == "udp"]) == 0
    error_message = "UDP (discovery) só em boot e observer-boot; validator e writer apenas TCP."
  }
  assert {
    condition     = tolist(sort([for r in module.node_config["observer-boot01"].firewall_rules : r.cidr if r.port_min == 30303 && r.protocol == "tcp"])) == tolist(["0.0.0.0/0", "10.120.0.0/16"])
    error_message = "observer-boot continua público (e aceita a VPC)."
  }
  assert {
    condition     = tolist([for r in module.node_config["prometheus01"].firewall_rules : r.cidr if r.port_min == 8443]) == tolist(["198.51.100.4/32"])
    error_message = "8443 só para Prometheus das outras organizações."
  }
  assert {
    condition     = tolist([for r in module.node_config["prometheus01"].firewall_rules : r.cidr if r.port_min == 443]) == tolist(["203.0.113.0/24"])
    error_message = "UI 443 só para administradores."
  }
  assert {
    condition     = module.node_config["validator01"].hostname_public == "rbb-validator01.exemplo.org.br"
    error_message = "dns_domain deve gerar hostName público por nó."
  }
}

run "writer_nao_pode_ter_rpc_publico" {
  command = plan

  variables {
    nodes = {
      writer01 = { type = "writer", rpc_public = true }
    }
  }

  expect_failures = [var.nodes]
}

run "writer_privado_cria_nat" {
  command = plan

  variables {
    nodes = {
      boot01   = { type = "boot" }
      writer01 = { type = "writer", public_ip = false }
    }
  }

  assert {
    condition     = length(mgc_network_nat_gateway.this) == 1
    error_message = "Nó sem IP público exige NAT gateway."
  }
  assert {
    condition     = length(mgc_network_public_ips.this) == 1
    error_message = "Somente o boot deve ter IP público."
  }
}

run "vm_de_aplicacao" {
  command = plan

  variables {
    nodes = {
      boot01       = { type = "boot" }
      writer01     = { type = "writer", public_ip = false }
      prometheus01 = { type = "prometheus", data_volume_size = 0 }
      app01        = { type = "app", machine_type = "BV1-2-20", public_ip = false, service_user = "operador" }
    }
  }

  assert {
    condition     = output.nodes["app01"].private_ip == "10.120.1.71"
    error_message = "VM de aplicação deve ficar na faixa .71."
  }
  assert {
    condition     = !contains(keys(mgc_block_storage_volumes.data), "app01")
    error_message = "VM de aplicação não tem volume de dados por padrão."
  }
  assert {
    condition     = [for r in module.node_config["app01"].firewall_rules : r.cidr if r.port_min == 22] == ["10.120.1.11/32"]
    error_message = "SSH da VM de aplicação só a partir do nó de salto (boot01)."
  }
  assert {
    condition     = [for r in module.node_config["app01"].firewall_rules : r.cidr if r.port_min == 9100] == ["10.120.1.61/32"]
    error_message = "node_exporter da VM de aplicação só para o Prometheus da organização."
  }
  assert {
    condition     = length([for r in module.node_config["app01"].firewall_rules : r if r.direction == "ingress" && !contains([22, 9100], r.port_min)]) == 0
    error_message = "VM de aplicação não deve ter outras portas de entrada (sem P2P, RPC ou métricas Besu)."
  }
  assert {
    condition     = strcontains(module.node_config["prometheus01"].user_data, "targets/apps.json") && length(output.prometheus_targets) == 2
    error_message = "Prometheus recebe os alvos de aplicação em apps.json e continua coletando só os nós Besu no job rbb."
  }
}

run "rpc_restrito_e_proxy" {
  command = plan

  variables {
    nodes = {
      boot01       = { type = "boot" }
      writer01     = { type = "writer", public_ip = false, rpc_from_vpc = false, rpc_proxy = { enabled = true, from_cidrs = ["10.120.1.71/32"] } }
      prometheus01 = { type = "prometheus", data_volume_size = 0 }
      app01        = { type = "app", public_ip = false }
    }
  }

  assert {
    condition     = length([for r in module.node_config["writer01"].firewall_rules : r if r.port_min == 8545]) == 0
    error_message = "Com rpc_from_vpc = false e sem rpc_cidrs, nenhuma regra deve liberar a porta RPC."
  }
  assert {
    condition     = [for r in module.node_config["writer01"].firewall_rules : r.cidr if r.port_min == 8546] == ["10.120.1.71/32"]
    error_message = "O proxy deve ser alcançável só pela VM de aplicação."
  }
  assert {
    condition     = alltrue([for k in ["boot01", "writer01"] : [for r in module.node_config[k].firewall_rules : r.cidr if r.port_min == 9545] == ["10.120.1.61/32"]])
    error_message = "Métricas Besu liberadas só para o Prometheus da organização."
  }
  assert {
    condition     = contains([for r in module.node_config["boot01"].firewall_rules : r.cidr if r.port_min == 8545], "10.120.0.0/16")
    error_message = "Nós sem rpc_from_vpc = false mantêm o RPC para a VPC (compatibilidade)."
  }
}

run "vm_de_borda" {
  command = plan

  variables {
    nodes = {
      boot01       = { type = "boot" }
      prometheus01 = { type = "prometheus", data_volume_size = 0 }
      edge01       = { type = "edge", machine_type = "BV1-2-20" }
    }
    edge = { acme_email = "ti@exemplo.org" }
  }

  assert {
    condition     = output.nodes["edge01"].private_ip == "10.120.1.81"
    error_message = "VM de borda deve ficar na faixa .81."
  }
  assert {
    condition     = !contains(keys(mgc_block_storage_volumes.data), "edge01")
    error_message = "VM de borda não tem volume de dados por padrão."
  }
  assert {
    condition     = toset([for r in module.node_config["edge01"].firewall_rules : r.port_min if r.cidr == "0.0.0.0/0" && r.direction == "ingress"]) == toset([80, 443])
    error_message = "VM de borda expõe à internet somente 80 e 443."
  }
  assert {
    condition     = [for r in module.node_config["edge01"].firewall_rules : r.cidr if r.port_min == 9100] == ["10.120.1.61/32"]
    error_message = "node_exporter da VM de borda só para o Prometheus da organização."
  }
  assert {
    condition     = length([for r in module.node_config["edge01"].firewall_rules : r if r.direction == "ingress" && !contains([22, 80, 443, 9100], r.port_min)]) == 0
    error_message = "VM de borda não deve ter P2P, RPC nem métricas Besu."
  }
  assert {
    condition     = length(output.prometheus_targets) == 1 && strcontains(module.node_config["prometheus01"].user_data, "targets/apps.json")
    error_message = "O job rbb do Prometheus continua só com nós Besu; a borda entra pelo job app (apps.json)."
  }
  assert {
    condition     = contains([for r in module.node_config["prometheus01"].firewall_rules : r.cidr if r.port_min == 443], "10.120.1.81/32")
    error_message = "A borda alcança a 443 do prometheus (Grafana) pelo IP interno."
  }
}

run "edge_exige_ip_publico" {
  command = plan

  variables {
    nodes = {
      boot01 = { type = "boot" }
      edge01 = { type = "edge", public_ip = false }
    }
  }

  expect_failures = [var.nodes]
}
