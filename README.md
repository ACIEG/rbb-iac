# Infraestrutura como código para nós da RBB (OpenTofu)

Este repositório automatiza, com [OpenTofu](https://opentofu.org) (open source, compatível com Terraform), a criação da infraestrutura de uma organização partícipe da Rede Blockchain Brasil, seguindo o [roteiro de adição de nós](https://github.com/RBBNet/rbb/blob/master/roteiro_adicao_nos.md), o [padrão de nomes](https://github.com/RBBNet/rbb/blob/master/padrao_nomes_nos.md) e o [guia do rbb-cli](https://github.com/RBBNet/rbb/blob/master/guia_rbb-cli.md).

O código é **genérico**: a parte que descreve um nó RBB (bootstrap, portas, firewall) não depende de provedor de nuvem. A implementação inicial usa a **Magalu Cloud** (provider `magalucloud/mgc`); outros provedores podem ser adicionados implementando um módulo com o mesmo contrato (ver [Portando para outro provedor](#portando-para-outro-provedor)).

Há dois ambientes, com estados independentes:

| Ambiente | Rede RBB | Diretório | Uso |
|---|---|---|---|
| `testnet` | `lab` (laboratório) | `tofu/envs/testnet` | homologação, testes de adesão |
| `mainnet` | `piloto` (produção, chainId 12120014) | `tofu/envs/mainnet` | operação com dados reais |

## O que é criado

Para cada ambiente, com a topologia padrão de **partícipe associado**:

| Nó | Tipo | IP público | P2P (30303 tcp/udp) | RPC 8545 | Métricas 9545 | Volume |
|---|---|---|---|---|---|---|
| `boot01` | boot | sim | boots e writers de parceiros das outras organizações (TCP e UDP) | VPC | VPC | 400 GB |
| `validator01` | validator | sim | validators das outras organizações | VPC | VPC | 400 GB |
| `writer01` | writer | sim (só SSH) | **somente VPC** (endereço anunciado = IP interno) | VPC + `rpc_cidrs` | VPC | 400 GB |
| `observer-boot01` | observer-boot | sim | internet (0.0.0.0/0) | VPC (ou público com `rpc_public`) | VPC | 400 GB |
| `observer01` (opcional) | observer | sim (só SSH) | **somente VPC**; peers = observer-boots próprios | VPC + `rpc_cidrs` | VPC | 400 GB+ (archive) |
| `prometheus01` | prometheus | sim | — | 8443 `/federate` (NGINX mTLS) para os Prometheus das outras organizações; 443 UI (senha) para admins; 9090 VPC | — | — |

As origens permitidas vêm de `network/participants.json` (IPs reais dos nós ativos das outras organizações, gerados a partir do `nodes.json`), exatamente como o passo 9 do roteiro pede. Com `firewall_from_participants = false` volta-se ao fallback `participant_cidrs` (padrão: qualquer origem). Sempre que outra organização entrar ou trocar de IP, rode `make sync` e `tofu apply` de novo.

UDP na porta P2P (discovery) só é aberto em boot e observer-boot, como pede o passo 9 do roteiro; validator, writer e observer aceitam apenas TCP.

Além disso: VPC, subnet pool, sub-rede com IPs privados fixos e estáveis (derivados do tipo e do sequencial: boot01 = .11, validator01 = .21, writer01 = .31, observer-boot01 = .41, observer01 = .51, prometheus01 = .61; adicionar ou remover um nó nunca muda o IP dos outros), um security group por nó (regras padrão da Magalu desabilitadas), chave SSH, IPs públicos gerenciados, volumes de dados criptografados (com `prevent_destroy` em mainnet) e NAT gateway quando algum nó fica sem IP público.

Cada VM é configurada por **cloud-init** no primeiro boot (`modules/rbb-node-config/files/rbb-node-setup.sh`):

1. formata e monta o volume de dados em `/srv/rbb`;
2. instala Docker (repositório oficial) e o shim `docker-compose`;
3. cria o usuário de serviço `rbb`;
4. baixa o [`start-network`](https://github.com/RBBNet/start-network) na versão fixada (`v1.2.0`) e fixa `IMAGE_BESU=hyperledger/besu:25.5.0` (exigência da RBB: Besu ≤ 25.5.0);
5. executa `rbb-cli node create`, `config set` (portas, `address`, `BESU_DISCOVERY_ENABLED`, permissionamento local do observer-boot) e `render-templates`;
6. instala o `genesis.json` (se fornecido) e inicia o Besu com `docker compose up -d`;
7. instala o utilitário `rbb-node` para operação do nó.

As **chaves privadas dos nós são geradas na própria VM** e nunca passam pelo estado do OpenTofu.

## Pré-requisitos

- [OpenTofu ≥ 1.11](https://opentofu.org/docs/intro/install/), `jq`, `ssh`, `make` (opcional).
- Conta na Magalu Cloud com [API key](https://docs.magalu.cloud/docs/devops-tools/api-keys/overview) e quota para as VMs.
- `gh` ([GitHub CLI](https://cli.github.com)) autenticado com uma conta **membro da org RBBNet**: o script `rbb-sync-participantes.sh` lê o repositório privado `RBBNet/participantes` (`genesis.json`, `nodes.json`, `docker-compose.yml.hbs`, certificados). Sem esses arquivos os nós são preparados mas o Besu não é iniciado.
- Chave SSH dos administradores.
- [dotswap](https://www.npmjs.com/package/dotswap) (`npm install -g dotswap`), ou outro cofre de sua escolha, para guardar os arquivos locais que ficam fora do git (`.env`, `terraform.tfvars`, `backend.tf`, `network/`). O repositório traz um `.dotswap.json` pronto; veja [Arquivos locais e dotswap](#arquivos-locais-e-dotswap).
- Para a CLI `rbb-status`: Go ≥ 1.24. Para o cofre de chaves de governança (opcional): conta AWS e Node.js ≥ 20.

## Como adotar na sua organização

Este repositório é genérico e serve a qualquer partícipe. O fluxo recomendado:

1. **Faça um fork** (`<sua-org>/rbb-iac`) e crie nele uma branch da sua organização (ex.: `minha-org`), definida como padrão. `main` fica espelhando este repositório.
2. **O que é seu fica fora do git**: `tofu/envs/<ambiente>/terraform.tfvars` (nome da organização, chaves SSH, IPs de administração, tamanhos), `backend.tf` (estado remoto), `.env` (credenciais do provedor e do estado) e `tofu/envs/<ambiente>/network/` (arquivos da rede sincronizados do `participantes`). Todos já estão no `.gitignore`; use o [dotswap](#arquivos-locais-e-dotswap) ou outro cofre para não perdê-los.
3. **Personalizações de código** (ex.: ajustes de painel do Grafana, alertas extras) vão na branch da sua organização, no fork. Evite editar módulos para casos locais: use as variáveis (`nodes`, `extra_env`, `jvm_heap`, `container_memory`...).
4. **Acompanhe o upstream**: `git fetch upstream && git rebase upstream/main` na sua branch, periodicamente.
5. **Contribua de volta** o que for genérico (correções, novos provedores, melhorias nos scripts) via pull request para este repositório, sem dados da sua organização: exemplos usam nomes e IPs fictícios.

O painel do Grafana e os alertas já são neutros: "Nossos nós" é a organização que executa, e as demais aparecem nos blocos por organização, a partir do `nodes.json`.

## Passo a passo

```bash
cd tofu/envs/testnet            # ou mainnet
cp terraform.tfvars.example terraform.tfvars
$EDITOR terraform.tfvars              # organization, ssh_public_key, admin_ssh_cidrs, ...
export TF_VAR_mgc_api_key="<api key da Magalu Cloud>"

# arquivos da rede, gerados a partir do repositório privado RBBNet/participantes/<lab|piloto>/
# (genesis.json, nodes.json, docker-compose.yml.hbs, boots.txt, validators.txt, federation.json, clients.pem)
../../../scripts/rbb-sync-participantes.sh testnet BNDES     # nome da organização como em nodes.json

tofu init
tofu plan -out=tofu.tfplan
tofu apply tofu.tfplan
tofu output nodes
```

Ou, a partir da raiz do repositório: `make sync ORG=BNDES ENV=testnet` e `make init plan apply ENV=testnet`.

Aguarde alguns minutos pelo bootstrap (`/var/log/rbb-node-setup.log` em cada VM). Depois:

```bash
cd rbb-iac
./scripts/rbb-link-nodes.sh testnet   # aplica a topologia (passo 3 do roteiro) e reinicia os nós
./scripts/rbb-node-info.sh testnet    # trecho para nodes.json + parâmetros de addEnode()
./scripts/rbb-ssh.sh testnet validator01 sudo rbb-node status
```

O script `rbb-sync-participantes.sh` só considera nós das **outras** organizações com `deploymentStatus = deployed` e `operationalStatus = active`, usando o primeiro IP documentado. Para incluir nós que ainda não estão nesse estado mas já devem ser liberados e cadastrados (migração de VMs de um partícipe, em que os conjuntos antigo e novo coexistem a pedido em issue da RBB), liste-os em `network/include.txt`, um por linha, como `ORGANIZACAO/nome` (ex.: `PRODEMGE/validator02`); remova as linhas quando o partícipe avisar que os nós antigos saíram. Repita o script (e depois `rbb-link-nodes.sh`, e `tofu apply` para o firewall) sempre que o `nodes.json` ou o `include.txt` mudar.

O script `rbb-link-nodes.sh` implementa as regras do roteiro para partícipe associado:

- `validator`: `static-nodes.json` = validators das outras organizações (`network/validators.txt`) + boot(s) próprio(s) com IP interno;
- `writer` e `observer-boot`: `static-nodes.json` = boot(s) próprio(s) com IP interno;
- `boot`: `discovery.bootnodes` do genesis = boots das outras organizações (`network/boots.txt`);
- `prometheus`: instala `network/clients.pem` (certificados dos demais partícipes, mTLS) e `network/federation.json` (Prometheus das demais organizações, sem reiniciar).

No piloto, o `docker-compose.yml.hbs` publicado em `participantes/piloto/` (sem limites de CPU/memória no contêiner) substitui automaticamente o do `start-network`.

### Depois do `apply`: o que a rede precisa receber de você (passos 6 a 13 do roteiro)

Os IPs públicos só existem depois do `tofu apply` (são recursos gerenciados e sobrevivem à recriação das VMs). As outras organizações precisam deles para liberar firewall, incluir seu boot no `discovery` delas e seu validator nos `static-nodes.json` delas. A sequência é:

1. **Documentar os nós** (passo 6): `./scripts/rbb-node-info.sh testnet` coleta chave pública, `id` do validator, IPs e portas e gera `network/our-nodes.json` no formato do `nodes.schema.json` (writer de associado com IP interno, Prometheus na 8443). `./scripts/rbb-publish-nodes.sh testnet` abre um PR em `RBBNet/participantes` com a entrada mesclada (`--dry-run` só mostra o diff). Use `deploymentStatus = provisioned` até o nó estar conectado e mude para `deployed` depois.
2. **Comunicar** (passo 7): anunciar a inclusão em reunião do Comitê Técnico. Só a partir daí as outras organizações ajustam firewall (passo 9.2), `discovery` dos boots e `static-nodes` dos validators (passo 10) e a federação do Prometheus (passo 12).
3. **Permissionar** (passo 8): `rbb-node perm-args` em cada nó imprime `enodeHigh`, `enodeLow`, `NodeType` e o comando pronto. Organização nova: a Governança cria uma proposta com `addOrganization`, `addAccount` (Administrador Global, conta gerada com `generate-key.js` do `scripts-permissionamento`, guardada com alto rigor) e `addNode` para cada nó. Organização já cadastrada: o próprio administrador executa `node-rules-v2.js addLocalNode`. Sem permissionamento os nós não sincronizam.
4. **Ligar a topologia** (passos 3 e 10): `./scripts/rbb-link-nodes.sh testnet`.
5. **Publicar o certificado** do Prometheus (`/srv/rbb/prometheus/certs/certificado.pem`) em `participantes/<rede>/certificados/<org>-prometheus01.pem`. A senha inicial da interface web (443) fica em `/srv/rbb/prometheus/.htpasswd-initial`.
6. **Votar o validator** (passo 13): com o nó sincronizado e monitorado, pedir ao Comitê Técnico a votação `qbft_proposeValidatorVote` pelos validators existentes, usando o `id` impresso por `perm-args`.
7. Se a organização já opera nós, ajuste os sequenciais em `nodes` (ex.: `validator02`). `hostNames` só entram no `nodes.json` se você definir `dns_domain` (e criar os registros DNS `rbb-<nó>.<domínio>` apontando para os IPs públicos).

## Acompanhando a integração com a rede (`rbb-status`)

Depois do `apply` e da publicação no `nodes.json`, a integração depende dos outros partícipes (firewall, discovery, federação) e da governança (permissionamento). A CLI `tools/rbb-status` (Go, sem dependências de serviço) mede isso a partir dos próprios nós, que é de onde as liberações valem:

```bash
make status ENV=testnet      # gera network/rbb-status.json a partir dos outputs e roda o relatório
```

| Comando | O que mostra |
|---|---|
| `firewall --role validator\|boot\|prometheus` | quais organizações já aceitam conexão TCP dos nossos nós, nos destinos do passo 9 do roteiro |
| `peers` | com quem o nó está conectado (`admin_peers`), com organização e nome via `nodes.json` |
| `federation` | saúde dos alvos federados do Prometheus: ok, porta aberta sem nosso certificado, ou firewall fechado |
| `permissioning` | `NodeRulesV2.isNodeActive` para cada nó nosso, num nó sincronizado |
| `report --config` | tudo acima, por SSH em cada nó |

Requer Go 1.24+ e `ssh` na estação. O endereço do `NodeRulesV2Impl` vem de `network/contracts.json`, gerado pelo `rbb-sync-participantes.sh` a partir de `participantes/<rede>/contratos.md`.

## Operação do nó (`rbb-node`)

Em qualquer VM, como root (`sudo rbb-node`):

| Comando | Função |
|---|---|
| `info` / `enode [--internal]` / `pubkey` / `perm-args` | identificação do nó, entrada para `nodes.json`, comandos de permissionamento gen02 e voto QBFT |
| `address show\|set <ip[:porta]>` | endereço P2P anunciado (use após trocar o IP público) |
| `peers show\|set\|add <enode>...` | `volumes/<nó>/static-nodes.json` |
| `bootnodes show\|set\|clear` | `config.discovery.bootnodes` do genesis |
| `genesis set <arquivo>` | instala um genesis |
| `up` / `down` / `restart` / `logs -f` / `status` | ciclo de vida do Besu |
| `cli <args>` | executa `./rbb-cli <args>` em `/srv/rbb/start-network` |
| `prometheus reload` (após `rbb-update-tools.sh`) | o nó prometheus traz também um blackbox exporter que sonda a porta 8443 de cada parceiro (job `federation-port`) e a aceitação do nosso certificado (job `federation-tls`), gerando os alertas `FederationFirewallClosed` e `FederationCertificateRejected` |
| `watchdog` | a cada 5 min (cron): reenvia `admin_addPeer` para os peers de `static-nodes.json` que não estão conectados (o Besu 25.5 nem sempre volta a tentar sozinho); reinicia o Besu de forma controlada quando a memória real do contêiner passa de 93% do limite (no máximo 1x a cada 6 h, evitando a morte abrupta pelo kernel); e reinicia se o nó ficar sem nenhum peer em duas verificações seguidas |
| `jfr-clean` | remove gravações antigas do Java Flight Recorder no `/tmp` do contêiner (o bootstrap instala um cron horário) |
| `validator-monitor install\|status\|logs\|remove` | monitoração automática de validators (ver abaixo), só em nós validator |
| `plugin install\|status\|remove` | plugin de permissionamento on-chain (ver abaixo): Besu 25.12 + jar do plugin, mantendo chave e banco |
| `prometheus clients <pem>` / `prometheus federation <json>` / `prometheus reload` | nós prometheus |

Do lado local, `scripts/rbb-ssh-keys.sh <env> show|set|add|remove` gerencia as chaves SSH autorizadas em todos os nós, e `scripts/rbb-update-tools.sh <env> [--rerun-setup]` envia versões novas do `rbb-node`/bootstrap para as VMs sem recriá-las (o bootstrap é idempotente e migra os dados para o volume caso ele tenha sido anexado depois do primeiro boot).

O layout na VM é o mesmo do roteiro: `/srv/rbb/start-network/` (rbb-cli, `infra.json`, `.env.configs/`, `volumes/<nó>/`), então qualquer comando dos roteiros oficiais pode ser executado ali.

## Grafana

O nó prometheus traz um Grafana em `https://<ip-do-prometheus>/grafana/` (mesmo certificado do NGINX; login próprio, usuário `admin`, senha inicial em `/srv/rbb/prometheus/.grafana-admin-initial`, legível só por root). A fonte de dados e os painéis são provisionados a partir deste repositório (`files/grafana-*`): há dois painéis: **RBB - consenso** (quantos validators o nosso vê, blocos propostos por validator nos últimos 100, nossa fatia e último bloco proposto; alerta `ValidatorNotProposing` quando o nosso validator para de propor) e **RBB - nós e federação**, que mostra distância da ponta, peers, reinícios, altura e memória dos nossos nós, o estado da federação por organização (porta e certificado) e os alertas ativos. Painéis criados pela interface não são versionados; para mudar o padrão, edite o JSON e reenvie com `rbb-update-tools.sh`.

## RPC do writer para aplicações: métodos permitidos e quem chama

O RPC do Besu expõe também ADMIN, DEBUG, TRACE, PERM e TXPOOL, que uma aplicação não deve alcançar. Duas opções no módulo, combináveis por nó:

- `rpc_from_vpc = false` tira a regra que libera a porta RPC para a VPC inteira; só `rpc_cidrs` (e `localhost`, usado pelo exportador, pelo vigia e pelo túnel) alcançam o nó.
- `rpc_proxy = { enabled = true, from_cidrs = ["10.120.1.71/32"] }` sobe `tools/rbb-rpc-proxy` no nó (contêiner, porta 8546): só os métodos da lista passam ao Besu (padrão: leitura `eth_`/`net_`, `web3_clientVersion` e `eth_sendRawTransaction`), os demais recebem `-32601`, inclusive dentro de lotes. `allow` personaliza a lista; `from_cidrs` nomeia quem pode chamar.

As métricas (9545, 9546 e 9100) ficam liberadas só para o IP do Prometheus da organização, em todos os nós.

```hcl
writer01 = { type = "writer", public_ip = false, rpc_from_vpc = false,
             rpc_proxy = { enabled = true, from_cidrs = ["10.120.1.71/32"] } }
```

Em nó já provisionado: `rbb-update-tools.sh`, variáveis `RPC_PROXY_*` no `/etc/rbb/node.env` e `sudo rbb-node rpc-proxy install`; `rbb-node rpc-proxy status` testa um método permitido e um recusado.

## VM de aplicação (tipo `app`)

Para rodar na mesma sub-rede um serviço da organização que fala com o writer (por exemplo, o processo que envia lotes assinados), o módulo tem o tipo `app`: uma VM sem Besu, sem IP público (sai pelo NAT gateway, com IP fixo), com SSH aceito só a partir do nó de salto, um usuário de serviço sem sudo e sem Docker (`service_user`, com `linger` para serviços `systemctl --user`), `/srv/app` como diretório da aplicação, `node_exporter` na porta 9100 liberada só para o Prometheus da organização (job `app`) e correções de segurança automáticas sem reinício automático.

```hcl
nodes = {
  app01 = { type = "app", machine_type = "BV1-2-20", public_ip = false, service_user = "operador" }
## VM de borda (tipo `edge`)

Para publicar com HTTPS e nome próprio serviços internos da organização (Grafana, uma página de consulta pública, um explorador), o módulo tem o tipo `edge`: uma VM pequena com IP público, sem Besu e sem volume, rodando o [Traefik](https://traefik.io) com certificados Let's Encrypt automáticos (desafio HTTP, sem credenciais de DNS na máquina). Só as portas 80 e 443 ficam abertas à internet; `node_exporter` na 9100 vai para o Prometheus da organização (job `app`). As rotas são arquivos em `/srv/rbb/edge/dynamic`, criados no próprio nó:

```hcl
nodes = {
  edge01 = { type = "edge", machine_type = "BV1-2-20" }
}
edge = { acme_email = "ti@organizacao.org.br" }
```

```bash
# no edge01, depois de apontar o DNS para o IP público da VM
sudo rbb-node edge add grafana-lab.rbb.exemplo.org.br http://10.120.1.61:3000   # um nome por serviço
sudo rbb-node edge add rbb.exemplo.org.br/grafana-lab http://10.120.1.61:3000   # ou um nome e um caminho por serviço
sudo rbb-node edge add monitor.rbb.exemplo.org.br/grafana https://10.120.1.61 --insecure-backend              # Grafana para todos
sudo rbb-node edge add monitor.rbb.exemplo.org.br https://10.120.1.61 --insecure-backend --allow 203.0.113.5/32 # resto só para administradores
sudo rbb-node edge list | status | logs -f
sudo rbb-node edge remove rbb.exemplo.org.br/grafana-lab
```

`--allow` restringe uma rota a origens (lista de CIDRs) e a rota com caminho vence a do host inteiro, o que permite publicar só uma parte de um serviço: no exemplo, o Grafana fica aberto e a interface do Prometheus, na raiz, só responde aos administradores.

Rotas por caminho servem quando o DNS da organização só concede um registro (por exemplo, zonas hospedadas no Registro.br, que não delegam subdomínios): um único `A` ou `CNAME` para a borda e todos os serviços ficam em `https://rbb.exemplo.org.br/<servico>`. O serviço precisa aceitar o prefixo (no Grafana, `GF_SERVER_ROOT_URL` com o caminho e `GF_SERVER_SERVE_FROM_SUB_PATH=true`); para os que não aceitam, `--strip-prefix` remove o caminho antes de encaminhar.

O destino é alcançado pela VPC (IP interno), então o serviço publicado não precisa de IP público nem de porta aberta além da regra que já permite tráfego interno. `--insecure-backend` aceita destino com TLS autoassinado. A 443 do nó prometheus (Prometheus e Grafana em `/grafana/`) passa a aceitar as bordas da pilha automaticamente; para uma borda em outra VPC, informe o IP público dela em `prometheus_ui_cidrs`.

## Plugin de permissionamento on-chain

O Besu removeu o permissionamento on-chain nativo na 25.6.0; a RBB o substitui pelo [besu-permissioning-plugin](https://github.com/RBBNet/besu-permissioning-plugin) (Besu 25.12+), que valida transações e conexões consultando os mesmos contratos gen02. A RBB pede a implantação em todos os nós ([RBBNet/rbb#221](https://github.com/RBBNet/rbb/issues/221)). A variável `permissioning_plugin` fixa a imagem do Besu (por digest), a URL do jar do release e o seu SHA-256; `enabled` liga o plugin em todos os nós, e `nodes[*].permissioning_plugin` liga ou desliga por nó, para migrar um de cada vez:

```hcl
nodes = {
  observer01 = { type = "observer", permissioning_plugin = true }
  ...
}
```

Deploy e acesso: SSH pelo nó de salto (`rbb-ssh.sh <env> app01`), chaves gerenciadas por `rbb-ssh-keys.sh`. O RPC do writer fica em `<ip privado do writer>:8545` dentro da VPC. Segredos da aplicação: arquivo `0600` do usuário de serviço ou `LoadCredential` do systemd.
A instalação (`rbb-node plugin install`, feita pelo bootstrap quando habilitada) segue a receita da [bancada de testes da RBB](https://github.com/RBBNet/bancada-plugin-permissionamento): baixa o jar e confere o hash, escreve um `docker-compose.override.yml` ao lado do compose do start-network trocando a imagem e montando o jar em `/opt/besu/plugins`, e reinicia o Besu mantendo chave e banco. As variáveis `BESU_PERMISSIONS_*_CONTRACT_ADDRESS/VERSION` que o plugin lê já vêm do compose da RBB. Em um nó já provisionado: `rbb-update-tools.sh`, variáveis `PLUGIN_*` no `/etc/rbb/node.env` e `sudo rbb-node plugin install`; `rbb-node plugin status` mostra a versão do Besu, o registro do plugin, os Ingress resolvidos e os contadores de permissões/recusas.

O `v1.0.0-rc.1` tinha um defeito grave: ao falhar uma simulação na troca de bloco, guardava um endereço zero como contrato de regras e passava a recusar todas as conexões até importar um bloco novo, o que nunca acontece sem peers; o validator ficava isolado até ser removido do consenso. O `v1.0.0-rc.2` (30/10/2026) consulta o Ingress a cada verificação, sem essa cache, e corrige a entrada de nós novos e a queda de peers durante a sincronização (issues 2 e 8). Mesmo assim, o plugin só é instalado em nó com banco já sincronizado, e uma VM recriada sobe com a imagem padrão até sincronizar. A volta à imagem anterior (`plugin remove`) não é garantida: o banco escrito pela versão nova pode não ser lido pela antiga.

## Monitoração automática de validators

A RBB espera que cada partícipe rode, junto ao seu validator, o agente de referência [RBBNet/monitoracao-validadores](https://github.com/RBBNet/monitoracao-validadores): a cada 5 minutos ele consulta `qbft_getSignerMetrics` dos últimos 2000 blocos e vota (`qbft_proposeValidatorVote`) pela exclusão de quem não propôs nenhum bloco, sem deixar a rede abaixo de 4 validators. Como a proposta de voto fica registrada no nó até ser descartada ou até o Besu reiniciar, e o Besu a reemite a cada época, o agente deve também descartar as propostas já cumpridas (há PR para isso no repositório de referência).

Para ativar, na variável `validator_monitor` do ambiente:

```hcl
validator_monitor = {
  enabled = true
  # repo = "RBBNet/monitoracao-validadores"   # owner/repo no GitHub
  # ref  = "main"                             # branch, tag ou commit
}
```

O bootstrap instala o monitor nos nós validator como contêiner Node (`node:24-alpine`) na rede do host, apontando para o RPC local do validator, que é o único destino válido (apontar para boot, writer ou observer não produz voto). Em um validator já provisionado, envie o `rbb-node` novo com `rbb-update-tools.sh`, acrescente as variáveis `VALIDATOR_MONITOR_*` ao `/etc/rbb/node.env` e rode `sudo rbb-node validator-monitor install`. `rbb-node validator-monitor status` mostra o contêiner e as propostas de voto pendentes no nó.

Esse mecanismo vale enquanto a rede usar a seleção de validators por votação nos cabeçalhos (modo `blockheader` do QBFT). A RBB prepara a [seleção de validators on-chain](https://github.com/RBBNet/selecao-validadores), com um agente diferente; quando a transição ocorrer, este componente será substituído.

## Armazenamento do Besu: Bonsai ou Forest

O roteiro da RBB não fixa formato; o `docker-compose.yml.hbs` não define `data-storage-format`, então vale o padrão do Besu 25.5.0, que é **Bonsai**: menor uso de disco e memória, adequado a boot, validator, writer e observer-boot, que só precisam do estado atual. **Forest** com `sync-mode FULL` guarda o estado histórico completo (archive) e só é indicado para um nó de leitura que alimente explorador de blocos, auditoria ou indicadores, como o observer archive do explorador do TCU. Não use Forest nos nós núcleo nem no observer-boot público: é mais pesado, e o RPC de um archive não deve ser exposto.

O módulo tem o tipo `observer` para isso: um nó interno de leitura, fora do núcleo da RBB (não entra no `nodes.json` nem exige permissionamento), com P2P só na VPC, discovery desligado e `static-nodes` apontando para o(s) `observer-boot` da própria organização (`rbb-link-nodes.sh` faz isso). Ele não afeta a rede e pode ser desligado a qualquer momento. Com `archive = true` sobe com Forest + FULL:

```hcl
nodes = {
  observer01 = { type = "observer", archive = true, machine_type = "BV4-8-20", data_volume_size = 400 }
}
```

Recomendação: subir um `observer01` archive na testnet para medir disco e tempo de sincronização, e só então dimensionar o da mainnet. O formato não pode ser trocado depois sem ressincronizar do zero (novo volume).

## Chaves de governança (Administrador Global) em cofre de chaves

A conta de Administrador Global da organização no permissionamento da RBB representa a instituição em votações on chain e deve ficar sob custódia dela, sem chave privada exportável. O diretório `tofu/envs/testnet-governance` (e, futuramente, `mainnet-governance`) cria isso numa conta AWS da própria organização, separada da infra dos nós:

- chave **secp256k1 no AWS KMS**, uso apenas de assinatura, não exportável, com `prevent_destroy`;
- **papel de assinatura** com apenas `kms:Sign`, assumível só pelos usuários IAM listados em `signer_iam_users` (revogar = remover da lista e aplicar);
- **trilha de auditoria** no CloudTrail gravada em bucket com Object Lock (retenção de 5 anos) e validação de integridade: todo uso da chave fica registrado de forma imutável.

```bash
cd tofu/envs/testnet-governance
cp terraform.tfvars.example terraform.tfvars      # conta, região, usuários IAM
export AWS_ACCESS_KEY_ID=... AWS_SECRET_ACCESS_KEY=...
tofu init && tofu apply
cd ../../../tools/kms-signer && npm install && node cli.mjs address alias/<org>-rbb-lab-admin   # endereço para a governança
```

`tools/kms-signer` traz um `Signer` do ethers v6 que assina com o KMS, para uso nos scripts de permissionamento no lugar de uma chave privada em variável de ambiente.

## Cotas iniciais da Magalu Cloud

Uma conta nova vem com cotas baixas: **3 IPs públicos** e cerca de **1 TB de Block Storage** por região (a API não expõe os números; eles aparecem como `creating_error_quota` e `Insufficient quota ... public_ip`). Peça aumento no console antes da mainnet. Enquanto isso, a topologia cabe na cota com IP público só onde a RBB exige (boot, validator, observer-boot) e os demais nós privados atrás do NAT gateway, acessados por salto SSH pelo primeiro nó público (`output bastion_ip`; os scripts usam `-J` automaticamente):

```hcl
nodes = {
  boot01          = { type = "boot", data_volume_size = 100 }
  validator01     = { type = "validator", data_volume_size = 150 }
  observer-boot01 = { type = "observer-boot", data_volume_size = 100 }
  writer01        = { type = "writer", public_ip = false, data_volume_size = 100 }
  observer01      = { type = "observer", public_ip = false, archive = true, data_volume_size = 300 }
  prometheus01    = { type = "prometheus", public_ip = false, data_volume_size = 0 }  # public_ip = true assim que a cota permitir (federação 8443)
}
```

## Dimensionamento e custos

Os valores padrão seguem a referência do roteiro (Lab: 2 vCPU/4 GB; Piloto: 8 vCPU/8 GB; 400 GB de disco):

| Ambiente | `default_machine_type` | Contêiner Besu (`container_cpus`/`container_memory`) | Volume |
|---|---|---|---|
| testnet | `BV2-4-20` | 2 / 3G | 400 GB `cloud_nvme1k` |
| mainnet | `BV8-16-100` | 6 / 12G | 400 GB `cloud_nvme1k` |

Ajuste por nó com `nodes.<nó>.machine_type` / `data_volume_size`. A JVM do Besu recebe teto de heap (`-Xmx`) igual à metade de `container_memory` (ajustável por nó com `jvm_heap`); sem isso o processo estoura o limite do contêiner durante a sincronização e é morto em loop. Para listar tipos disponíveis na sua região: `mgc virtual-machine machine-types list` (CLI da Magalu) ou o data source `mgc_virtual_machine_types`. Cinco VMs + quatro volumes de 400 GB têm custo mensal relevante: reduza a topologia (ex.: só `observer-boot01` para acesso de leitura) quando fizer sentido.

## Arquivos locais e dotswap

Tudo que é específico da sua organização ou secreto fica **fora do git**: `.env` (API key da Magalu e credenciais AWS; o `Makefile` e os scripts o carregam automaticamente como variáveis de ambiente), `terraform.tfvars` e `backend.tf` de cada ambiente, e os arquivos de `network/`. Os `*.example` versionados mostram o formato.

Para não perder esses arquivos ao trocar de máquina ou clonar de novo, o repositório traz um `.dotswap.json` para o [dotswap](https://www.npmjs.com/package/dotswap), que guarda cópias deles fora do repositório e as restaura sob demanda:

```bash
cd rbb-iac
dotswap new magalu && dotswap switch magalu   # primeira vez: cria o ambiente local
# ... preencha .env e os terraform.tfvars a partir dos exemplos ...
dotswap save                                  # guarda em ~/.dotswap/rbb-infra/magalu/
dotswap restore                               # num clone novo: traz tudo de volta
```

O uso do dotswap é opcional; qualquer gerenciador de segredos serve, desde que os arquivos listados no `.dotswap.json` nunca entrem no git.

## Segurança

Mitigação temporária para vulnerabilidade na JVM do Besu sem imagem corrigida: `observer_boot_p2p_public = false` fecha o P2P dos observer-boots para a VPC (o único ponto onde a JVM fica aberta à internet; boot e validator já aceitam só parceiros, e RPC e métricas não são públicos; parceiros não se conectam ao observer-boot de outra organização). Só regra de firewall, sem reinício; reverter quando a correção for aplicada.


- SSH restrito a `admin_ssh_cidrs`; nunca use `0.0.0.0/0`.
- **Separe titularidade de operação.** A conta na nuvem, o estado do OpenTofu e uma chave SSH institucional (`ssh_authorized_keys`) devem ficar com a organização titular dos nós; o operador técnico usa chave própria e uma API key própria, ambas revogáveis. `scripts/rbb-ssh-keys.sh <env> remove <comentário-da-chave>` revoga um acesso em todos os nós em segundos, sem recriar nada.
- A porta RPC de boot, validator, writer e observer nunca é pública (o módulo rejeita `rpc_public` fora de observer-boot). Aplicações acessam o writer pela VPC ou por `rpc_cidrs`.
- As chaves dos nós ficam no volume de dados (`/srv/rbb/start-network/.env.configs/nodes/<nó>/key`) e sobrevivem à recriação da VM; só são substituídas em reinstalação ou comprometimento, pois exigem novo permissionamento e, no validator, nova votação.
- RPC e métricas só na VPC (mais `rpc_cidrs`). O observer-boot nega qualquer conta (`accounts-allowlist=[]`).
- P2P dos nós núcleo e a porta 8443 do Prometheus ficam restritos aos IPs das outras organizações (`network/participants.json`), por papel, como no passo 9 do roteiro; observer-boot é público por definição.
- `writer01` anuncia o IP interno e só aceita P2P da VPC; para removê-lo totalmente da internet use `public_ip = false`.
- O NAT gateway fica ligado por padrão: na Magalu o IP público só é anexado depois de a VM existir, e o bootstrap (cloud-init) precisa de internet desde o primeiro boot.
- Os arquivos em `envs/<env>/network/` vêm de um repositório restrito aos partícipes e são ignorados pelo git.
- Estado do OpenTofu contém IPs e IDs, não chaves de nós. Guarde-o em backend remoto: `envs/state-backend` cria um bucket versionado na conta AWS da organização e cada ambiente tem um `backend.aws.tf.example` (renomear para `backend.tf` e `tofu init -migrate-state`).
- A API key nunca vai para arquivos versionados (`TF_VAR_mgc_api_key`).

## Estrutura

```
rbb-iac/
├── Makefile, scripts/            # sync com participantes, link de nós, info/publicação no nodes.json, ssh
└── tofu/
    ├── modules/
    │   ├── rbb-node-config/      # AGNÓSTICO: cloud-init + regras de firewall de um nó RBB
    │   │   ├── files/            # rbb-node-setup.sh, rbb-node, prometheus-*
    │   │   └── templates/        # cloud-init.yaml.tftpl, prometheus.yml.tftpl
    │   └── mgc-rbb-stack/        # MAGALU CLOUD: rede, SG, VMs, volumes, IPs (+ tests/)
    ├── modules/aws-governance-key/  # AWS KMS: chave de Administrador Global não exportável + papel de assinatura + CloudTrail imutável
    └── envs/
        ├── testnet/              # rede lab (nós na Magalu)
        ├── testnet-governance/   # chave de governança da rede lab (AWS KMS)
        └── mainnet/              # rede piloto
```

## Custo a partir do plano

`make cost ENV=testnet`: estimativa mensal com preços ao vivo da Magalu via [mgc-infra-costs](https://github.com/prenansantana/mgc-infra-costs).

## Testes sem credenciais

```bash
make validate   # tofu validate nos dois ambientes
make test       # tofu test com provider mockado (topologia, firewall, NAT, proteção de volumes)
```

## Portando para outro provedor

O contrato é simples: implemente um módulo `tofu/modules/<provedor>-rbb-stack` que

1. receba `organization`, `rbb_network`, `nodes` (mesmo objeto de `mgc-rbb-stack/variables.tf`), CIDRs, chave SSH e `genesis_json`;
2. para cada nó, chame `modules/rbb-node-config` com `private_ip`, `public_ip`, `vpc_cidr` etc., e use `user_data` (cloud-init) e `firewall_rules` (lista `{direction, protocol, port_min, port_max, cidr}`) nos recursos equivalentes (VM, security group, IP público, volume);
3. exponha `output "nodes"` com `type`, `public_ip`, `private_ip`, `p2p_address`.

Os scripts em `scripts/` e o `rbb-node` funcionam sem alteração, pois dependem apenas desse output e do layout na VM.

## Comportamentos da Magalu Cloud observados na prática

- Descrições de recursos aceitam só letras, números, espaços e hífens (o módulo já sanitiza).
- Cotas de conta nova: 5 instâncias, 3 IPs públicos, ~1 TB de Block Storage. Peça aumento antes da mainnet.
- Um IP público recém-anexado leva alguns minutos para responder; o bootstrap tolera isso (apt tenta de novo, volume esperado por até 20 min).
- Apagar uma VM apaga a porta primária dela; por isso os anexos de IP e security group dependem da VM (destruídos antes). Se uma VM for apagada fora do OpenTofu, remova do estado a interface e os anexos (`tofu state rm`).
- Um IP público cuja associação ficou inconsistente (nó sem entrada nem saída) se resolve com `tofu apply -replace` do recurso `mgc_network_public_ips`; depois ajuste o nó com `rbb-node address set <novo-ip>`.

## Limitações conhecidas

- O bootstrap assume imagem **Ubuntu** (apt). Para outra distribuição, adapte `install_docker` em `rbb-node-setup.sh`.
- O `rbb-cli` usa a imagem `bndes/rbb:latest` do Docker Hub (a mesma do roteiro). Se preferir construí-la, use `build.sh` do `start-network` na VM.
- Alterações no cloud-init após a criação não recriam a VM (`ignore_changes = [user_data]`); use `rbb-node` ou recrie o nó explicitamente (`tofu apply -replace`).
- `rbb-sync-participantes.sh` depende do `gh` autenticado com uma conta membro da org RBBNet (o repositório `participantes` é privado).
- **Sincronização inicial consome memória nativa sem limite aparente.** Durante a importação da cadeia do zero (`Import reached block`), o processo do Besu 25.5 cresce ~0,5 GB/min fora do heap até ser morto pelo limite do contêiner, mesmo com jemalloc ativo e `-XX:MaxDirectMemorySize` baixo; em regime (nó na ponta) usa 2 a 3,5 GB. Observado em VMs de 4 e 8 GB. O nó retoma de onde parou a cada reinício e a sincronização completa mesmo assim (22 milhões de blocos em algumas horas), mas gera alertas `BesuRestarted`. Alternativa sem reinícios: copiar `volumes/<nó>/database` de um nó próprio já sincronizado (Besu parado), mantendo `key` e `static-nodes.json` do nó de destino.
- Valores de `extra_env` são aplicados direto no `infra.json` (o `rbb-cli config set` não aceita espaços) e o template de compose é ajustado para `{{{.}}}` nos valores de `environment` (o `{{.}}` original escapa `=` como `&#x3D;`).
- **Travamento silencioso após reinício.** Vimos três vezes (validator, observer-boot e writer) o Besu 25.5 subir após um reinício, não encontrar peer naquele instante, registrar "Node is in sync" e ficar horas com 0 peers sem voltar a tentar os `static-nodes`, com o boot acessível. O `rbb-node watchdog` (cron) reinicia o contêiner quando isso se confirma; o alerta `BesuNoPeers` mostra a ocorrência.
- O launcher do Besu liga o Java Flight Recorder por padrão (`-XX:StartFlightRecording`): cada JVM grava até 250 MB em `/tmp` **dentro do contêiner** e só limpa ao encerrar normalmente. Um nó morto repetidamente por falta de memória acumula essas gravações na camada gravável do contêiner até encher o disco raiz (observado: 58 reinícios, 15 GB). Mitigações no módulo: teto de heap (`-Xmx`) e o cron `rbb-node jfr-clean`. Para liberar espaço já ocupado, `rbb-node restart` (recria o contêiner; os dados ficam no volume).
- A Magalu Cloud pode limitar o número de regras por security group; com muitas organizações, o firewall por papel gera dezenas de regras por nó. Se o `apply` falhar por quota, use `firewall_from_participants = false` e `participant_cidrs` com faixas agregadas.
