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
| [`dump_mysql.sh`](#dump_mysqlsh) | Gera o dump `.sql` de um container mysql, para o `docker-volume-backup` guardar. |

### init.sh

Ele roda antes do `docker compose up` e, na ordem:

1. carrega o arquivo de configuração com os arrays de volumes
   (`VOLUMES_TO_CREATE`, `VOLUMES_TO_CREATE_AND_RESTORE`), `NETWORKS` e
   `IMAGES_TO_UPDATE`;
2. cria as redes externas que ainda não existem;
3. procura o backup mais recente dos volumes (no disco e no dropbox);
4. cria os volumes externos que ainda não existem;
5. restaura o backup em cada volume criado (ou o dump `.sql` do volume de
   backup, quando o volume foi configurado para isso);
6. atualiza as imagens do array `IMAGES_TO_UPDATE` (quando a tag no registro
   é diferente da imagem que está na máquina, ela é baixada de novo).

Volume que já existe não é tocado: ele pode ter dados mais novos que o
backup. O backup do dropbox é opcional - quando a api está fora do ar (ou
não há credenciais) o script pergunta se quer continuar mesmo assim, e os
volumes só são criados depois da resposta, então um `ctrl+c` na pergunta não
deixa volume vazio pelo caminho.

#### O arquivo de configuração

O `init.sh` **não** tem os volumes e as redes no código: eles vêm de um
arquivo externo, carregado com `source`. O arquivo precisa definir o array
`NETWORKS` e pelo menos um dos arrays de volumes:

```bash
# Os volumes que só precisam ser criados (quando não existem).
VOLUMES_TO_CREATE=(
	dockmon_data
)

# Os volumes que são criados e restaurados (quando há backup disponível).
VOLUMES_TO_CREATE_AND_RESTORE=(
	ntfy_cache
)

NETWORKS=(
	traefik_proxy
)
```

O array `VOLUMES` (o nome antigo) continua valendo: ele é o
`VOLUMES_TO_CREATE_AND_RESTORE` de hoje. Quem ainda usa ele recebe um aviso
depreciado na saída do script.

O terceiro array, `IMAGES_TO_UPDATE`, é opcional: ele lista as imagens do
docker hub que o stack usa e que precisam ser conferidas a cada `init.sh`:

```bash
IMAGES_TO_UPDATE=(
	supergarotinho/redmine_4_1_1:latest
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
`VOLUMES`, `NETWORKS` e `IMAGES_TO_UPDATE` voltam para o script, então o
arquivo de configuração não consegue mexer em mais nada dele.

Um exemplo pronto está em [`docker-helper.env.example`](docker-helper.env.example).

#### Restaurando um banco a partir de um arquivo .sql

Além do backup do volume (que copia a pasta de dados do banco), o `init.sh`
sabe restaurar o volume do banco a partir de um arquivo `.sql`. Isso serve
quando o backup do volume de dados do banco não existe, mas o do volume de
backup existe (o volume onde o dump do banco é gravado).

No array `VOLUMES_TO_CREATE_AND_RESTORE` a entrada pode ser só o nome do
volume ou ter o formato `volume@container@volume_backup@tipo_de_banco`:

```bash
VOLUMES_TO_CREATE_AND_RESTORE=(
	redmine_mysql@db@redmine_db_backup@mysql
)
```

| Campo | O que é |
| --- | --- |
| `redmine_mysql` | o volume de dados do banco (o que é criado e restaurado) |
| `db` | o serviço do banco no `docker-compose.yml` |
| `redmine_db_backup` | o volume onde o dump `.sql` do banco está guardado |
| `mysql` | o tipo do banco: `mysql` ou `postgres` |

Com esse formato o `init.sh`:

1. cria o volume de dados e o volume de backup (o volume de backup é
   criado mesmo quando o volume de dados já existe e portanto não há
   restore);
2. restaura o backup no volume de backup (é de lá que vem o `.sql`);
3. sobe **só** o container do banco (com a imagem do `docker-compose.yml`) e
   carrega o `.sql` no banco;
4. para o container do banco (quando foi o `init.sh` que subiu ele).

Se o volume de backup não tiver um arquivo `.sql` (ou o backup não tiver o
volume de backup), o `init.sh` volta ao comportamento de sempre: o volume
de dados é restaurado do backup.

O arquivo do `docker compose` vem da configuração do stack:

```bash
DOCKER_COMPOSE_FILE="docker-compose.yml"
```

O caminho relativo é resolvido a partir da raiz do repo. Quando o
`DOCKER_COMPOSE_FILE` não é informado o script procura um
`docker-compose.yml` na raiz do repo.

A senha do banco nunca é passada na linha de comando: o `init.sh` usa a
variável de ambiente do próprio container do banco (`MYSQL_ROOT_PASSWORD` ou
`POSTGRES_PASSWORD`), que não aparece nem no log do `docker compose`.

> O `init.sh` acha o volume dentro do backup pelo **nome do volume**. Com o
> `docker-volume-backup` isso quer dizer que o volume precisa estar montado
> em `/backup/<nome do volume>` no container de backup: é o nome dessa pasta
> no backup que o `init.sh` procura.

#### Atualização das imagens

O array `IMAGES_TO_UPDATE` diz quais imagens do docker hub o stack usa. Para
cada uma delas o `init.sh` compara o digest remoto (o sha256 do manifesto no
registro) com o digest local (o `RepoDigest` da imagem que está na máquina):

- os dois são iguais: a imagem local já é a do registro e nada é baixado;
- os dois são diferentes: a tag foi republicada e a imagem é baixada de novo.

É o que resolve o caso da tag `latest` (ou de qualquer outra tag) que é
republicada com um conteúdo novo: sem a conferência o `docker pull` seria
ignorado e o stack continuaria com a imagem antiga.

O token usado na consulta do registro é público e vale por alguns minutos: o
`init.sh` não precisa de credencial nenhuma para ler o digest.

#### Variáveis de ambiente

| Variável | Padrão | O que faz |
| --- | --- | --- |
| `INIT_CONFIG_FILE` | (procurado) | Arquivo de configuração com os arrays de volumes e `NETWORKS` |
| `REPO_DIR` | (deduzido) | Pasta do repo que usa o script |
| `DOCKER_BIN` | `docker` | Binário do docker |
| `CURL_BIN` | `curl` | Binário do curl |
| `LOCAL_BACKUP_DIR` | `${REPO_DIR}/backup/local_backups` | Pasta com as cópias locais dos backups |
| `DROPBOX_REMOTE_PATH` | `/local_proxy` | Pasta remota do dropbox com os backups |
| `BACKUP_IMAGE` | `offen/docker-volume-backup:v2.50.2` | Imagem usada para extrair o backup no volume |
| `BACKUP_FILENAME_PATTERN` | `backup-*.tar.gz` | Padrão do nome dos arquivos de backup |
| `DOCKER_COMPOSE_FILE` | (procurado) | Arquivo do `docker compose` do stack (usado no restore a partir de um `.sql`) |
| `DB_READY_TIMEOUT` | `120` | Segundos que o script espera o banco ficar pronto para receber o dump |
| `INIT_ASSUME_YES` | `0` | Quando `1`, as perguntas do script são respondidas com "sim" |
| `DROPBOX_APP_KEY` | (vazio) | Credenciais do dropbox (idem para `DROPBOX_APP_SECRET` e `DROPBOX_REFRESH_TOKEN`) |
| `DROPBOX_API_URL` | `https://api.dropboxapi.com` | Endpoint da api do dropbox |
| `DROPBOX_CONTENT_URL` | `https://content.dropboxapi.com` | Endpoint de conteúdo do dropbox |
| `DOCKER_REGISTRY_URL` | `https://registry-1.docker.io` | Endpoint do registro de imagens (docker hub) |
| `DOCKER_AUTH_URL` | `https://auth.docker.io` | Endpoint do token do registro |
| `DOCKER_AUTH_SERVICE` | `registry.docker.io` | Serviço do token do registro |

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

### dump_mysql.sh

Ele gera o dump `.sql` de todos os bancos de um container mysql, para o
`docker-volume-backup` guardar o arquivo no volume de backup (é de lá que o
`init.sh` tira o dump na hora do restore).

O script roda **dentro** do container do banco: ele usa o `mysqldump` e o
cliente `mysql` da própria imagem.

```bash
dump_mysql.sh [arquivo_de_saida]
```

| Argumento | Padrão | O que é |
| --- | --- | --- |
| `arquivo_de_saida` | `/tmp/backup/dump.sql` | Onde o dump é escrito |

A senha vem do ambiente do container (`MYSQL_ROOT_PASSWORD`). O `mysqldump`
não aceita a senha na linha de comando sem expor ela no `ps` do container,
então o script escreve um arquivo de opções (`/root/.my.cnf`) e o apaga no
final - o `trap` roda mesmo quando o dump falha.

#### Como usar

Baixe o script (ele vai na release, veja
[baixando os scripts](#baixando-os-scripts)) e monte ele no container do
banco, apontando a label `docker-volume-backup.archive-pre` para ele:

```yaml
services:
  db:
    image: mysql:8.4
    environment:
      MYSQL_ROOT_PASSWORD: a-senha
    volumes:
      - db_data:/var/lib/mysql
      - db_backup:/tmp/backup
      - ./dump_mysql.sh:/usr/local/bin/dump_mysql.sh:ro
    labels:
      - "docker-volume-backup.archive-pre=/usr/local/bin/dump_mysql.sh"
```

O `db_backup` é o volume que o `docker-volume-backup` arquiva: é dele que o
`init.sh` tira o `.sql` quando restaura o volume do banco.

## Releases

Os scripts são publicados nas [releases](https://github.com/supergarotinho/docker-helper-scripts/releases)
deste repo. Cada release tem uma tag `vX.Y.Z` e traz os scripts como anexos,
prontos para baixar.

### Como publicar uma release

A release é feita pelo workflow
[`.github/workflows/release.yml`](.github/workflows/release.yml). Ele roda o
lint, a suíte de testes e só então publica os arquivos, então uma release só
existe quando o código está com o lint limpo e os testes passando.

O jeito normal é criar a tag e enviá-la:

```bash
git tag -a v1.0.0 -m "v1.0.0"
git push origin v1.0.0
```

O workflow também pode ser disparado na mão pela aba **Actions**, informando a
tag que deve ser publicada. A opção **dry run** faz todo o trabalho (lint,
testes e o empacotamento) sem criar a release.

### O que tem em cada release

| Arquivo | O que é |
| --- | --- |
| `init.sh` | script que cria as redes e os volumes externos e restaura o backup |
| `dockmon_configure_host.py` | script que aponta o host local do dockmon para o socket-proxy |
| `dump_mysql.sh` | script que gera o dump `.sql` dos bancos de um container mysql |
| `docker-helper.env.example` | exemplo do arquivo de configuração do stack |
| `docker-helper-scripts-vX.Y.Z.tar.gz` | todos os scripts juntos |
| `checksums.txt` | sha256 de cada arquivo da release |

### Baixando os scripts

De uma versão específica:

```bash
curl --fail --location --output init.sh \
	"https://github.com/supergarotinho/docker-helper-scripts/releases/download/v1.0.0/init.sh"
```

Da release mais recente, sem fixar a tag:

```bash
curl --fail --location --output init.sh \
	"https://github.com/supergarotinho/docker-helper-scripts/releases/latest/download/init.sh"
```

E o script do dump do mysql:

```bash
curl --fail --location --output dump_mysql.sh 	"https://github.com/supergarotinho/docker-helper-scripts/releases/latest/download/dump_mysql.sh"
chmod +x dump_mysql.sh
```

E o exemplo do arquivo de configuração:

```bash
curl --fail --location --output docker-helper.env \
	"https://github.com/supergarotinho/docker-helper-scripts/releases/latest/download/docker-helper.env.example"
```

> A url `releases/latest/download/<arquivo>` entrega sempre a release mais
> recente, então o conteúdo dela muda quando uma release nova é publicada.
> Quem precisa do mesmo conteúdo sempre (num deploy automatizado, por exemplo)
> deve fixar a tag: `releases/download/<tag>/<arquivo>`.

### Conferindo o download

Cada release publica um `checksums.txt` com o sha256 dos arquivos. Para
conferir:

```bash
curl --fail --location --output checksums.txt \
	"https://github.com/supergarotinho/docker-helper-scripts/releases/latest/download/checksums.txt"
sha256sum --check --ignore-missing checksums.txt
```

## Como usar em outro repo

### 1. Baixar os scripts da release

Os scripts são publicados nas [releases](https://github.com/supergarotinho/docker-helper-scripts/releases)
deste repo. O jeito mais simples é um script `prepare.sh` no repo consumidor,
que baixa os scripts da release para uma pasta `cache/` (que não é versionada):

```bash
#!/usr/bin/env bash
# Baixa os scripts auxiliares do docker-helper-scripts para a pasta cache.

set -eufo pipefail

REPO="supergarotinho/docker-helper-scripts"

# "latest" é a release mais recente. Fixe uma tag (ex: v1.0.0) quando o
# deploy precisa ser sempre o mesmo.
VERSION="${VERSION:-latest}"

# Com a tag a url entrega sempre aquela versão. Para a release mais recente
# use "https://github.com/${REPO}/releases/latest/download".
BASE_URL="https://github.com/${REPO}/releases/download/${VERSION}"

CACHE_DIR="${(cd "${(dirname "${{BASH_SOURCE[0]}")" && pwd)/cache"

mkdir -p "${CACHE_DIR}"

for script in init.sh dockmon_configure_host.py dump_mysql.sh; do
	curl --silent --show-error --fail --location \
		--output "${CACHE_DIR}/${script}" \
		"${BASE_URL}/${script}"
	chmod +x "${CACHE_DIR}/${script}"
done
```

E a pasta `cache/` no `.gitignore`:

```gitignore
cache/
```

O [local-proxy](https://github.com/supergarotinho/local-proxy) tem um
`prepare.sh` mais completo, que também confere o sha256 dos arquivos
baixados com o `checksums.txt` publicado na release. Ele serve de
referência para quem quiser o mesmo.

### 2. Criar o arquivo de configuração

Copie o exemplo para a raiz do repo consumidor:

```bash
cp docker-helper.env.example docker-helper.env
```

O exemplo também está na release, então dá para baixá-lo de lá:

```bash
curl --fail --location --output docker-helper.env \
	"https://github.com/supergarotinho/docker-helper-scripts/releases/latest/download/docker-helper.env.example"
```

Ajuste os arrays de volumes (`VOLUMES_TO_CREATE` e
`VOLUMES_TO_CREATE_AND_RESTORE`) e o `NETWORKS` com o que o stack usa.
Quem não quiser usar esse nome de arquivo pode apontar o `init.sh` para
outro lugar:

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

O mesmo lint e os mesmos testes rodam no CI: o workflow
[`.github/workflows/release.yml`](.github/workflows/release.yml) roda o lint e a
suíte de testes em cada push e pull request, e publica a release quando a tag
`vX.Y.Z` é enviada.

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

### Teste de integração

O restore a partir de um arquivo `.sql` tem um teste de integração em
`tests/integration/`. Ele sobe um stack com cinco bancos (três mysql e
dois postgres) e um container de backup, grava dados nos bancos, faz o
backup, apaga os containers e os volumes e roda o `init.sh` para conferir
que os dados voltam.

O teste precisa de docker (com o `docker compose`) e das imagens do stack,
então ele não faz parte da suíte unitária:

```bash
mise run test:integration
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

