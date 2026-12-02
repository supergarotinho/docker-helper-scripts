# docker-helper-scripts

Scripts auxiliares para stacks docker que usam **volumes e redes externos**.

Os scripts daqui são genéricos: eles não sabem nada do stack que vão atender.
O que é específico do stack (quais volumes e quais redes existem) fica num
arquivo de configuração no repo consumidor, carregado pelo `init.sh`.

## Scripts

| Script | O que faz |
| --- | --- |
| [`init.sh`](#initsh) | Cria as redes e os volumes externos do stack e restaura o backup em cada volume novo. |
| [`dockmon_configure_host.py`](#dockmon_configure_hostpy) | Aponta o host local do DockMon para o socket-proxy somente-leitura. |

### init.sh

Ele roda antes do `docker compose up` e, na ordem:

1. carrega o arquivo de configuração com os arrays `VOLUMES` e `NETWORKS`;
2. cria as redes externas que ainda não existem;
3. procura o backup mais recente dos volumes (no disco e no dropbox);
4. cria os volumes externos que ainda não existem;
5. restaura o backup em cada volume criado.

Volume que já existe não é tocado: ele pode ter dados mais novos que o
backup. O backup do dropbox é opcional - quando a api está fora do ar (ou
não há credenciais) o script pergunta se quer continuar mesmo assim, e os
volumes só são criados depois da resposta, então um `ctrl+c` na pergunta não
deixa volume vazio pelo caminho.

#### O arquivo de configuração

O `init.sh` **não** tem os volumes e as redes no código: eles vêm de um
arquivo externo, carregado com `source`. O arquivo precisa definir os dois
arrays:

```bash
VOLUMES=(
	dockmon_data
	ntfy_cache
)

NETWORKS=(
	traefik_proxy
)
```

Como o arquivo é carregado com `source`, ele é um shell script: os arrays
podem ser montados com um `for`, por exemplo.

O arquivo é procurado nesta ordem:

1. a variável de ambiente `INIT_CONFIG_FILE`;
2. `${REPO_DIR}/docker-helper.env` - a raiz do repo consumidor;
3. `${SCRIPT_DIR}/docker-helper.env` - a pasta do script.

O `REPO_DIR` é a pasta acima do script quando ele fica numa pasta `cache/`
(o layout mais comum, veja [como usar](#como-usar-em-outro-repo)) e a própria
pasta do script quando ele está na raiz deste repo. Ele pode ser sobrescrito
pela variável de ambiente `REPO_DIR`.

O arquivo é carregado dentro de um subshell: só as declarações dos arrays
`VOLUMES` e `NETWORKS` voltam para o script, então o arquivo de configuração
não consegue mexer em mais nada dele.

Um exemplo pronto está em [`docker-helper.env.example`](docker-helper.env.example).

#### Variáveis de ambiente

| Variável | Padrão | O que faz |
| --- | --- | --- |
| `INIT_CONFIG_FILE` | (procurado) | Arquivo de configuração com os arrays `VOLUMES` e `NETWORKS` |
| `REPO_DIR` | (deduzido) | Pasta do repo que usa o script |
| `DOCKER_BIN` | `docker` | Binário do docker |
| `CURL_BIN` | `curl` | Binário do curl |
| `LOCAL_BACKUP_DIR` | `${REPO_DIR}/backup/local_backups` | Pasta com as cópias locais dos backups |
| `DROPBOX_REMOTE_PATH` | `/local_proxy` | Pasta remota do dropbox com os backups |
| `BACKUP_IMAGE` | `offen/docker-volume-backup:v2.50.2` | Imagem usada para extrair o backup no volume |
| `BACKUP_FILENAME_PATTERN` | `backup-*.tar.gz` | Padrão do nome dos arquivos de backup |
| `INIT_ASSUME_YES` | `0` | Quando `1`, as perguntas do script são respondidas com "sim" |
| `DROPBOX_APP_KEY` | (vazio) | Credenciais do dropbox (idem para `DROPBOX_APP_SECRET` e `DROPBOX_REFRESH_TOKEN`) |
| `DROPBOX_API_URL` | `https://api.dropboxapi.com` | Endpoint da api do dropbox |
| `DROPBOX_CONTENT_URL` | `https://content.dropboxapi.com` | Endpoint de conteúdo do dropbox |

### dockmon_configure_host.py

O DockMon guarda o endereço de cada daemon Docker no próprio banco de dados
(`docker_hosts.url`) e o backend **não** lê a variável `DOCKER_HOST`. O host
"Local Docker" continua apontando para um socket que não existe dentro do
container, então todo `containers.list()` falha e o host fica offline.

O script converge a linha para o endereço do socket-proxy. Ele é idempotente
e seguro para rodar em todo `docker compose up`. Hosts apontando para outros
endereços (monitores remotos, por exemplo) nunca são tocados, e o host local
não é recriado se o operador o removeu de propósito.

| Variável | Padrão | O que faz |
| --- | --- | --- |
| `DATABASE_PATH` | `/app/data/dockmon.db` | Banco do DockMon |
| `DOCKMON_PROXY_URL` | `tcp://socket-proxy:2375` | Endereço do socket-proxy |
| `DOCKMON_HOST_NAME` | `Local Docker` | Nome do host local |
| `DOCKMON_DB_TIMEOUT` | `30` | Espera pelo lock do sqlite, em segundos |

O script nunca derruba o stack: qualquer erro é reportado como aviso e o
código de saída é sempre `0`.

## Como usar em outro repo

### 1. Baixar os scripts para a pasta `cache`

O jeito mais simples é um script `prepare.sh` no repo consumidor, que baixa
os scripts deste repo para uma pasta `cache/` (que não é versionada):

```bash
#!/usr/bin/env bash
# Baixa os scripts auxiliares do docker-helper-scripts para a pasta cache.

set -eufo pipefail

HELPER_SCRIPTS_REPO="supergarotinho/docker-helper-scripts"
HELPER_SCRIPTS_REF="main"
HELPER_SCRIPTS_BASE_URL="https://raw.githubusercontent.com/${HELPER_SCRIPTS_REPO}/${HELPER_SCRIPTS_REF}"
CACHE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/cache"

mkdir -p "${CACHE_DIR}"

for script in init.sh dockmon_configure_host.py; do
	curl --silent --show-error --fail --location \
		--output "${CACHE_DIR}/${script}" \
		"${HELPER_SCRIPTS_BASE_URL}/${script}"
	chmod +x "${CACHE_DIR}/${script}"
done
```

E a pasta `cache/` no `.gitignore`:

```gitignore
cache/
```

### 2. Criar o arquivo de configuração

Copie o exemplo para a raiz do repo consumidor:

```bash
cp docker-helper.env.example docker-helper.env
```

Ajuste os arrays `VOLUMES` e `NETWORKS` com o que o stack usa. Quem não quiser
usar esse nome de arquivo pode apontar o `init.sh` para outro lugar:

```bash
INIT_CONFIG_FILE=/etc/meu-repo/stack.env bash cache/init.sh
```

### 3. Rodar

```bash
bash cache/init.sh
```

O `init.sh` cria as redes e os volumes externos e restaura o backup dos
volumes novos. Ele roda antes do `docker compose up`, porque o compose
apenas usa os volumes e as redes externos: ele não os cria.

## Como desenvolver

```bash
mise install     # instala as ferramentas (bats, shellcheck, jq e python)
mise run test    # roda a suíte de testes
mise run lint    # roda o shellcheck
mise run list    # lista os scripts do repo
```

### Convenções

* **A linha 2 do arquivo é a descrição do script.** É ela que o `mise run
  list` mostra. No shell é um comentário (`# ...`) e no python o início do
  docstring.
* **Shebang sempre.** `#!/usr/bin/env bash` (ou `python3`).
* **`set -eufo pipefail` no shell**: o script falha quando um comando falha,
  quando uma variável não está setada e quando um comando de um pipeline
  falha.
* **As ferramentas são configuráveis por variável de ambiente**
  (`DOCKER_BIN`, `CURL_BIN`, ...). É o que permite rodar a suíte sem docker,
  sem internet e sem mexer no ambiente de quem está testando.
* **O script só roda quando é executado.** O rodapé do shell é
  `if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then main; fi`, para que o teste
  possa carregar as funções com `source` sem disparar a execução.
* **Nada de rede nos testes.** As fakes (`docker`, `curl`, ...) são scripts
  escritos em `${BATS_TEST_TMPDIR}/bin` e entram no `PATH` do teste.

### Testes

Os testes ficam em `tests/`, em arquivos `.bats` (shell) ou `.py` (python),
com os helpers compartilhados em `tests/helpers/`.

```bash
bats tests                    # a suíte inteira
bats tests/init.bats          # um arquivo só
```

Um teste novo costuma seguir este esqueleto:

```bash
@test "o script faz a coisa" {
	run bash "${INIT_SCRIPT}"

	[ "$status" -eq 0 ]
	[[ "$output" == *"mensagem do script"* ]]
}
```

### Escrevendo um script novo

1. Crie o script na raiz do repo, com o shebang e a descrição na linha 2.
2. Escreva o teste em `tests/<nome>.bats` (ou `tests/test_<nome>.py`).
3. Se for shell, adicione o script no `mise run lint`.
4. Se o script precisar da configuração do stack, ele lê o arquivo de
   configuração do mesmo jeito que o `init.sh` (e não um valor fixo no
   código).
5. Documente o script na tabela do começo deste README, com as variáveis de
   ambiente que ele entende.
