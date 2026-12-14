#!/bin/bash
# Cria as redes e os volumes externos do stack e restaura o backup dos volumes.

PROGNAME="$(basename "$0")"
readonly PROGNAME
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR

# -e : scripts fails if any command in a pipeline fails (afects subshells). Excluding commands in a if;while; precedding with !; non-final command in a && or || list
# -u : fails if the variable is unset
# -f : Disable filename expansion (globbing)
# -o pipefail: se falhar, retorna o código de erro do ultimo comando com erro
set -eufo pipefail

# **********************
#    Configuração
# **********************

# Pasta do repo que usa o script.
#
# No layout em cache/ (cache/init.sh, o mais comum) ela é a raiz do repo
# consumidor; com o script na raiz do docker-helper-scripts ela é a própria
# pasta do script. Pode ser sobrescrita pela variável de ambiente REPO_DIR.
if [[ -z "${REPO_DIR:-}" ]]; then
	if [[ "$(basename "${SCRIPT_DIR}")" == "cache" ]]; then
		REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
	else
		REPO_DIR="${SCRIPT_DIR}"
	fi
fi
readonly REPO_DIR

# Arquivo de configuração do stack: é ele quem define os arrays VOLUMES e
# NETWORKS.
#
# A localização pode ser informada na variável de ambiente INIT_CONFIG_FILE.
# Quando ela não é informada, o script procura o arquivo "docker-helper.env"
# na raiz do repo (REPO_DIR) e depois na pasta do script.
INIT_CONFIG_FILE="${INIT_CONFIG_FILE:-}"

# Ferramentas e caminhos. Podem ser sobrescritos por variáveis de ambiente
# para que a suíte de testes rode o script de forma isolada.
DOCKER_BIN="${DOCKER_BIN:-docker}"
CURL_BIN="${CURL_BIN:-curl}"
LOCAL_BACKUP_DIR="${LOCAL_BACKUP_DIR:-${REPO_DIR}/backup/local_backups}"
DROPBOX_REMOTE_PATH="${DROPBOX_REMOTE_PATH:-/local_proxy}"
BACKUP_IMAGE="${BACKUP_IMAGE:-offen/docker-volume-backup:v2.50.2}"
BACKUP_FILENAME_PATTERN="${BACKUP_FILENAME_PATTERN:-backup-*.tar.gz}"

# Arquivo do docker compose do stack. Ele é usado para subir o container do
# banco quando o volume é restaurado a partir de um arquivo .sql.
#
# O arquivo de configuração do stack (docker-helper.env) pode definir o
# DOCKER_COMPOSE_FILE; quando ele não define, o valor da variável de
# ambiente é usado e, se nem ele existir, o script procura um
# "docker-compose.yml" na raiz do repo.
DOCKER_COMPOSE_FILE="${DOCKER_COMPOSE_FILE:-}"

# Caminho absoluto do arquivo do docker compose. É preenchido por
# resolve_compose_file.
COMPOSE_FILE=""

# Tempo (em segundos) que o script espera o banco ficar pronto para
# receber o dump.
DB_READY_TIMEOUT="${DB_READY_TIMEOUT:-120}"

# Credenciais do dropbox. Vêm do fnox (a task do mise roda dentro do
# "fnox exec"). Sem elas o script olha apenas os backups locais.
DROPBOX_APP_KEY="${DROPBOX_APP_KEY:-}"
DROPBOX_APP_SECRET="${DROPBOX_APP_SECRET:-}"
DROPBOX_REFRESH_TOKEN="${DROPBOX_REFRESH_TOKEN:-}"

# Endpoints da api do dropbox.
DROPBOX_API_URL="${DROPBOX_API_URL:-https://api.dropboxapi.com}"
DROPBOX_CONTENT_URL="${DROPBOX_CONTENT_URL:-https://content.dropboxapi.com}"

# Endpoints do registro de imagens (docker hub).
#
# O init.sh confere o digest da imagem no registro (para saber se a tag
# foi republicada) e só baixa a imagem de novo quando ele mudou.
DOCKER_REGISTRY_URL="${DOCKER_REGISTRY_URL:-https://registry-1.docker.io}"
DOCKER_AUTH_URL="${DOCKER_AUTH_URL:-https://auth.docker.io}"
DOCKER_AUTH_SERVICE="${DOCKER_AUTH_SERVICE:-registry.docker.io}"
# Os tipos de manifesto que o registro pode devolver. O digest do
# cabeçalho "Docker-Content-Digest" é o do manifesto que o registro
# escolheu.
DOCKER_MANIFEST_ACCEPT="${DOCKER_MANIFEST_ACCEPT:-application/vnd.docker.distribution.manifest.v2+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.oci.image.index.v1+json}"

# Quando INIT_ASSUME_YES=1 as perguntas do script são respondidas com "sim".
# Útil para rodar o script em ambiente sem terminal.
INIT_ASSUME_YES="${INIT_ASSUME_YES:-0}"

# Mensagem do último erro da api do dropbox.
DROPBOX_ERROR=""

# Access token e listas da última consulta no dropbox.
DROPBOX_ACCESS_TOKEN=""
DROPBOX_FILE_LIST=""
DROPBOX_FOLDER_LIST=""

# Caminho (na api do dropbox) do backup encontrado.
DROPBOX_BACKUP_PATH=""

# Corpo e status http da última resposta da api do dropbox.
DROPBOX_RESPONSE_BODY=""
DROPBOX_RESPONSE_CODE=""

# Diretório temporário usado para os backups baixados do dropbox.
WORK_DIR=""

# Campos da última entrada de volume lida por parse_volume_entry.
VOLUME_ENTRY_NAME=""
VOLUME_ENTRY_CONTAINER=""
VOLUME_ENTRY_BACKUP_VOLUME=""
VOLUME_ENTRY_DB_TYPE=""

# Volumes que foram criados nesta execução. É preenchido por
# restore_missing_volumes e consultado por restore_volume_from_backup_volume
# (para saber se o volume de backup pode ser restaurado do backup).
VOLUMES_CRIADOS=()

# Backup mais recente encontrado. É preenchido por latest_backup.
LATEST_BACKUP_ARCHIVE=""

# Diz se o backup do dropbox está disponível (encontrado e baixado). É
# preenchido por latest_backup e consultado pelo main para decidir se é
# preciso pedir a confirmação do usuário.
DROPBOX_AVAILABLE="false"

# **********************
#    Useful functions
# **********************

# Logging
function echo_header()   { echo -e "\\n\\033[1m$*\\033[0m"; }
function echo_success()  { echo -e " \\033[1;32m✔\\033[0m  $*"; }
function echo_error()    { echo -e " \\033[1;31m✖\\033[0m  $*"; }
function echo_arrow()    { echo -e " \\033[1;34m➜\\033[0m  $*"; }
function echo_warning()  { echo -e " \\033[1;33m⚠\\033[0m  $*"; }
function echoerr()       { printf "%s\n" "$*" >&2; }

error_exit() {
	echo -e "${PROGNAME}: ${1:-"Unknown Error"}" >&2
	clean_up
	exit 1
}

graceful_exit() {
	clean_up
	exit
}

signal_exit() { # Handle trapped signals
	case $1 in
		INT)
			error_exit "Program interrupted by user" ;;
		TERM)
			echo -e "\n${PROGNAME}: Program terminated" >&2
			graceful_exit ;;
		*)
			error_exit "${PROGNAME}: Terminating on unknown signal" ;;
	esac
}

clean_up() { # Perform pre-exit housekeeping
	if is_not_empty "${WORK_DIR}" && [[ -d "${WORK_DIR}" ]]; then
		rm -rf "${WORK_DIR}"
	fi
	return
}

is_empty() {
    local var=$1

    [[ -z $var ]]
}

is_not_empty() {
    local var=$1

    [[ -n $var ]]
}

function file_exists() {
    local arquivo
    arquivo="$1"
    [[ -f "${arquivo}" ]]
}

function dir_exists() {
    local pasta
    pasta="$1"
    [[ -d "${pasta}" ]]
}

# Pergunta ao usuário se quer continuar. Devolve 0 quando a resposta for "s"
# (ou "y") e 1 nos demais casos.
#
# Quando não há ninguém para responder (a entrada padrão acabou) a resposta é
# "não", para o script não ficar esperando. Com INIT_ASSUME_YES=1 a pergunta
# nem é feita.
function confirm() {
	local pergunta resposta

	pergunta="$1"

	if [[ "${INIT_ASSUME_YES}" == "1" ]]; then
		echo_arrow "${pergunta} (assumindo sim)"
		return 0
	fi

	printf '%s [s/N] ' "${pergunta}"

	if ! read -r resposta; then
		echo ""
		return 1
	fi

	case "${resposta}" in
		s|S|sim|y|Y|yes) return 0 ;;
		*) return 1 ;;
	esac
}

# **********************
#    Config helpers
# **********************

# Carrega o arquivo de configuração do stack e devolve as declarações dos
# arrays VOLUMES, NETWORKS e IMAGES_TO_UPDATE.
#
# O arquivo é carregado com "source" dentro de um subshell: só as declarações
# dos três arrays voltam para o script, então o arquivo não consegue mexer em
# mais nada do script.
#
# O IMAGES_TO_UPDATE é opcional: quando o arquivo não define ele, a
# declaração volta vazia (o stack não tem imagem para atualizar).
#
# Devolve 0 e imprime as declarações quando está tudo certo, 1 quando o
# VOLUMES não é um array, 2 quando o NETWORKS não é um array, 3 quando o
# arquivo não pôde ser carregado e 4 quando o IMAGES_TO_UPDATE não é um
# array.
function config_declarations() {
	local arquivo="$1"
	local compose_padrao="${DOCKER_COMPOSE_FILE:-}"

	# A sintaxe do arquivo é conferida antes de carregar: um erro de
	# sintaxe aborta o shell no próprio "source" (o erro de parse mata o
	# shell, o errexit não segura) e o script morreria ali.
	if ! "${BASH}" -n "${arquivo}" >/dev/null 2>&1; then
		return 3
	fi

	(
		# O "source" roda com o errexit desligado: um comando que falhe
		# dentro do arquivo de configuração não pode abortar o script.
		set +e

		# shellcheck disable=SC1090
		source "${arquivo}" >/dev/null 2>&1

		# Os arrays de volumes. O VOLUMES é o nome antigo (ele vale
		# como o VOLUMES_TO_CREATE_AND_RESTORE de hoje) e os dois arrays
		# novos são a forma recomendada. Os três são opcionais, mas pelo
		# menos um deles precisa existir.
		if declare -p VOLUMES >/dev/null 2>&1; then
			case "$(declare -p VOLUMES)" in
				"declare -a"*) ;;
				*) exit 1 ;;
			esac
		fi

		if declare -p VOLUMES_TO_CREATE >/dev/null 2>&1; then
			case "$(declare -p VOLUMES_TO_CREATE)" in
				"declare -a"*) ;;
				*) exit 6 ;;
			esac
		fi

		if declare -p VOLUMES_TO_CREATE_AND_RESTORE >/dev/null 2>&1; then
			case "$(declare -p VOLUMES_TO_CREATE_AND_RESTORE)" in
				"declare -a"*) ;;
				*) exit 7 ;;
			esac
		fi

		if ! declare -p VOLUMES >/dev/null 2>&1 \
			&& ! declare -p VOLUMES_TO_CREATE >/dev/null 2>&1 \
			&& ! declare -p VOLUMES_TO_CREATE_AND_RESTORE >/dev/null 2>&1; then
			exit 5
		fi

		if ! declare -p NETWORKS >/dev/null 2>&1; then
			exit 2
		fi

		case "$(declare -p NETWORKS)" in
			"declare -a"*) ;;
			*) exit 2 ;;
		esac

		# As declarações que voltam para o script. Os arrays que o
		# arquivo não define voltam vazios.
		if declare -p VOLUMES >/dev/null 2>&1; then
			declare -p VOLUMES
		else
			printf '%s\n' "declare -a VOLUMES=()"
		fi

		if declare -p VOLUMES_TO_CREATE >/dev/null 2>&1; then
			declare -p VOLUMES_TO_CREATE
		else
			printf '%s\n' "declare -a VOLUMES_TO_CREATE=()"
		fi

		if declare -p VOLUMES_TO_CREATE_AND_RESTORE >/dev/null 2>&1; then
			declare -p VOLUMES_TO_CREATE_AND_RESTORE
		else
			printf '%s\n' "declare -a VOLUMES_TO_CREATE_AND_RESTORE=()"
		fi

		# O DOCKER_COMPOSE_FILE é opcional: quando o arquivo não define
		# ele, o valor da variável de ambiente é usado.
		if declare -p DOCKER_COMPOSE_FILE >/dev/null 2>&1; then
			declare -p DOCKER_COMPOSE_FILE
		else
			printf 'declare -- DOCKER_COMPOSE_FILE=%q\n' "${compose_padrao}"
		fi

		# O IMAGES_TO_UPDATE é opcional: um stack que não tem imagem
		# para atualizar simplesmente não define o array.
		if declare -p IMAGES_TO_UPDATE >/dev/null 2>&1; then
			case "$(declare -p IMAGES_TO_UPDATE)" in
				"declare -a"*) ;;
				*) exit 4 ;;
			esac
			declare -p IMAGES_TO_UPDATE
		else
			printf '%s\n' "declare -a IMAGES_TO_UPDATE=()"
		fi

		declare -p NETWORKS
	)
}

# Procura o arquivo de configuração do stack. A ordem de busca é:
#
#   1. a variável de ambiente INIT_CONFIG_FILE;
#   2. "${REPO_DIR}/docker-helper.env";
#   3. "${SCRIPT_DIR}/docker-helper.env".
#
# Devolve 0 e imprime o caminho do arquivo, ou 1 quando nenhum arquivo foi
# encontrado.
function find_config_file() {
	local candidato

	for candidato in "${REPO_DIR}/docker-helper.env" "${SCRIPT_DIR}/docker-helper.env"; do
		if file_exists "${candidato}"; then
			printf '%s' "${candidato}"
			return 0
		fi
	done

	return 1
}

# Carrega os arrays VOLUMES e NETWORKS do arquivo de configuração.
function load_stack_config() {
	local arquivo
	local declaracoes
	local status=0

	if is_not_empty "${INIT_CONFIG_FILE}"; then
		arquivo="${INIT_CONFIG_FILE}"

		if ! file_exists "${arquivo}"; then
			error_exit "arquivo de configuração não encontrado: ${arquivo} (INIT_CONFIG_FILE)"
		fi
	else
		arquivo="$(find_config_file)" || arquivo=""

		if is_empty "${arquivo}"; then
			error_exit "arquivo de configuração não encontrado (procurado em ${REPO_DIR}/docker-helper.env e ${SCRIPT_DIR}/docker-helper.env): informe o caminho em INIT_CONFIG_FILE"
		fi
	fi

	declaracoes="$(config_declarations "${arquivo}")" || status=$?

	case "${status}" in
		0) ;;
		1) error_exit "o arquivo de configuração ${arquivo} precisa definir o array VOLUMES" ;;
		2) error_exit "o arquivo de configuração ${arquivo} precisa definir o array NETWORKS" ;;
		4) error_exit "o arquivo de configuração ${arquivo} precisa definir o array IMAGES_TO_UPDATE" ;;
		5) error_exit "o arquivo de configuração ${arquivo} precisa definir o array VOLUMES_TO_CREATE ou o array VOLUMES_TO_CREATE_AND_RESTORE" ;;
		6) error_exit "o arquivo de configuração ${arquivo} precisa definir o array VOLUMES_TO_CREATE" ;;
		7) error_exit "o arquivo de configuração ${arquivo} precisa definir o array VOLUMES_TO_CREATE_AND_RESTORE" ;;
		*) error_exit "não foi possível carregar o arquivo de configuração: ${arquivo}" ;;
	esac

	# O eval acontece no escopo global: um "declare" dentro de uma função
	# criaria uma variável local, que sumiria no fim da função.
	eval "$(printf '%s\n' "${declaracoes}" | sed 's/^declare /declare -g /')"

	echo_arrow "configuração carregada de ${arquivo}"

	# O VOLUMES é o nome antigo do VOLUMES_TO_CREATE_AND_RESTORE.
	if [[ ${#VOLUMES[@]} -gt 0 ]]; then
		echo_warning "o array VOLUMES do arquivo de configuração está depreciado: use o VOLUMES_TO_CREATE_AND_RESTORE"
	fi

	resolve_compose_file || true
}

# Procura o arquivo do docker compose do stack. A ordem de busca é:
#
#   1. o DOCKER_COMPOSE_FILE (do arquivo de configuração ou da variável de
#      ambiente). Um caminho relativo é resolvido a partir da raiz do repo;
#   2. o "docker-compose.yml" (ou "docker-compose.yaml") na raiz do repo.
#
# Devolve 0 e imprime o caminho do arquivo, ou 1 quando nenhum arquivo foi
# encontrado.
function find_compose_file() {
	local candidato

	if is_not_empty "${DOCKER_COMPOSE_FILE:-}"; then
		candidato="${DOCKER_COMPOSE_FILE}"

		case "${candidato}" in
			/*) ;;
			*) candidato="${REPO_DIR}/${candidato}" ;;
		esac

		if file_exists "${candidato}"; then
			printf '%s' "${candidato}"
			return 0
		fi

		return 1
	fi

	for candidato in "${REPO_DIR}/docker-compose.yml" "${REPO_DIR}/docker-compose.yaml"; do
		if file_exists "${candidato}"; then
			printf '%s' "${candidato}"
			return 0
		fi
	done

	return 1
}

# Acha o arquivo do docker compose do stack e guarda o caminho em
# COMPOSE_FILE.
#
# O arquivo é opcional: quando ele não existe o script avisa e segue. A
# restauração a partir de um arquivo .sql precisa dele (é dele que sai o
# container do banco), então esse caso é erro na hora de restaurar.
function resolve_compose_file() {
	COMPOSE_FILE=""

	if ! COMPOSE_FILE="$(find_compose_file)"; then
		COMPOSE_FILE=""
		echo_warning "nenhum arquivo do docker compose encontrado (procurado ${DOCKER_COMPOSE_FILE:-docker-compose.yml} na raiz do repo)"
		return 1
	fi

	echo_arrow "docker compose: ${COMPOSE_FILE}"

	return 0
}

# **********************
#     Docker helpers
# **********************

function docker_available() {
	"${DOCKER_BIN}" version >/dev/null 2>&1
}

function volume_exists() {
	local volume
	volume="$1"
	"${DOCKER_BIN}" volume inspect "${volume}" >/dev/null 2>&1
}

function network_exists() {
	local network
	network="$1"
	"${DOCKER_BIN}" network inspect "${network}" >/dev/null 2>&1
}

function create_volume() {
	local volume
	volume="$1"
	"${DOCKER_BIN}" volume create "${volume}" >/dev/null
}

function create_network() {
	local network
	network="$1"
	"${DOCKER_BIN}" network create "${network}" >/dev/null
}

# **********************
#      Backup helpers
# **********************

# Faz uma chamada na api do dropbox. O corpo da resposta fica em
# DROPBOX_RESPONSE_BODY e o status http em DROPBOX_RESPONSE_CODE.
#
# O curl não é chamado com "--fail" de propósito: assim o corpo do erro
# (que vem em json) pode ser lido e traduzido, em vez do "curl: (22) The
# requested URL returned error: 409" que não diz nada.
#
# Devolve 0 quando a api respondeu com 2xx.
function dropbox_api_call() {
	local url="$1"
	shift

	local arquivo status

	arquivo="$(mktemp)"
	status=0

	DROPBOX_RESPONSE_CODE="$("${CURL_BIN}" --silent --show-error \
		--output "${arquivo}" \
		--write-out '%{http_code}' \
		"$@" \
		"${url}")" || status=$?

	DROPBOX_RESPONSE_BODY="$(<"${arquivo}")"
	rm -f "${arquivo}"

	if [[ "${status}" -ne 0 ]]; then
		return 1
	fi

	if [[ ! "${DROPBOX_RESPONSE_CODE}" =~ ^2 ]]; then
		return 1
	fi

	return 0
}

# Traduz o erro da api do dropbox em uma mensagem que dá para entender o que
# aconteceu. Os erros mais comuns:
#
#   path/not_found             - a pasta não existe no dropbox
#   path/not_folder            - o caminho não é uma pasta
#   path/insufficient_permissions - a app não tem permissão nesse caminho
#   invalid_grant             - o refresh token é inválido ou foi revogado
function dropbox_error_text() {
	local corpo="$1"
	local resumo

	resumo="$(printf '%s' "${corpo}" | jq -r '.error_summary // empty' 2>/dev/null)" || resumo=""

	case "${resumo}" in
		path/not_found*)
			printf 'a pasta não existe no dropbox (path/not_found)'
			;;
		path/not_folder*)
			printf 'o caminho não é uma pasta no dropbox (path/not_folder)'
			;;
		path/malformed_path*)
			printf 'caminho inválido no dropbox (path/malformed_path)'
			;;
		path/insufficient_permissions*)
			printf 'a app não tem permissão nesse caminho (path/insufficient_permissions)'
			;;
		invalid_grant*)
			printf 'o refresh token do dropbox é inválido ou foi revogado (invalid_grant)'
			;;
		*)
			if is_not_empty "${resumo}"; then
				printf 'erro na api do dropbox: %s' "${resumo}"
			else
				printf 'erro na api do dropbox (http %s)' "${DROPBOX_RESPONSE_CODE}"
			fi
			;;
	esac
}

# Nome do backup mais recente de um diretório local. Os arquivos do
# docker-volume-backup usam o formato backup-AAAA-MM-DDTHH-MM-SS.tar.gz, que
# ordenado lexicograficamente também é ordenado por data.
function latest_local_backup() {
	local pasta nome

	pasta="$1"

	if ! dir_exists "${pasta}"; then
		return 0
	fi

	nome="$(find "${pasta}" -maxdepth 1 -type f -name "${BACKUP_FILENAME_PATTERN}" -exec basename {} \; \
		2>/dev/null \
		| LC_ALL=C sort \
		| tail -n 1)" || nome=""

	printf '%s' "${nome}"
}

# Access token novo para a api do dropbox. O token fica em
# DROPBOX_ACCESS_TOKEN. Devolve 1 quando as credenciais não estão
# disponíveis ou quando a api recusa o token.
#
# O token não é devolvido no stdout de propósito: a função é chamada direto
# (e não dentro de um $(...)), senão o DROPBOX_ERROR setado aqui não
# chegaria no quem chamou.
function dropbox_access_token() {
	DROPBOX_ACCESS_TOKEN=""
	DROPBOX_ERROR=""

	if is_empty "${DROPBOX_APP_KEY}" || is_empty "${DROPBOX_APP_SECRET}" || is_empty "${DROPBOX_REFRESH_TOKEN}"; then
		return 1
	fi

	if ! dropbox_api_call "${DROPBOX_API_URL}/oauth2/token" \
		--data-urlencode "grant_type=refresh_token" \
		--data-urlencode "refresh_token=${DROPBOX_REFRESH_TOKEN}" \
		--data-urlencode "client_id=${DROPBOX_APP_KEY}" \
		--data-urlencode "client_secret=${DROPBOX_APP_SECRET}"; then
		DROPBOX_ERROR="$(dropbox_error_text "${DROPBOX_RESPONSE_BODY}")"
		return 1
	fi

	DROPBOX_ACCESS_TOKEN="$(printf '%s' "${DROPBOX_RESPONSE_BODY}" | jq -r '.access_token // empty')"

	if is_empty "${DROPBOX_ACCESS_TOKEN}"; then
		DROPBOX_ERROR="a api do dropbox não devolveu um access token"
		return 1
	fi

	return 0
}

# Caminho da pasta remota no dropbox. A api do dropbox sempre espera um
# caminho absoluto (começando com "/").
function dropbox_remote_path() {
	case "${DROPBOX_REMOTE_PATH}" in
		/*) printf '%s' "${DROPBOX_REMOTE_PATH}" ;;
		*) printf '/%s' "${DROPBOX_REMOTE_PATH}" ;;
	esac
}

# Nomes dos arquivos de uma pasta do dropbox. Os arquivos ficam em
# DROPBOX_FILE_LIST e as pastas em DROPBOX_FOLDER_LIST, um nome por linha.
# Devolve 1 quando a api falha.
#
# Como dropbox_access_token, a função é chamada direto para o DROPBOX_ERROR
# chegar no quem chamou.
function dropbox_list_folder() {
	local token pasta cursor has_more nome tag
	local -a nomes=()
	local -a pastas=()

	token="$1"
	pasta="$2"

	DROPBOX_FILE_LIST=""
	DROPBOX_FOLDER_LIST=""

	if ! dropbox_api_call "${DROPBOX_API_URL}/2/files/list_folder" \
		--request POST \
		--header "Authorization: Bearer ${token}" \
		--header "Content-Type: application/json" \
		--data "{\"path\": \"${pasta}\"}"; then
		DROPBOX_ERROR="$(dropbox_error_text "${DROPBOX_RESPONSE_BODY}")"
		return 1
	fi

	while true; do
		while IFS=$'\t' read -r tag nome; do
			if [[ "${tag}" == "file" ]]; then
				nomes+=("${nome}")
			else
				pastas+=("${nome}")
			fi
		done < <(printf '%s' "${DROPBOX_RESPONSE_BODY}" \
			| jq -r '.entries[]? | [.".tag", .name] | @tsv')

		has_more="$(printf '%s' "${DROPBOX_RESPONSE_BODY}" | jq -r '.has_more // false' || true)"
		if [[ "${has_more}" != "true" ]]; then
			break
		fi

		cursor="$(printf '%s' "${DROPBOX_RESPONSE_BODY}" | jq -r '.cursor // empty' || true)"
		if is_empty "${cursor}"; then
			break
		fi

		if ! dropbox_api_call "${DROPBOX_API_URL}/2/files/list_folder/continue" \
			--request POST \
			--header "Authorization: Bearer ${token}" \
			--header "Content-Type: application/json" \
			--data "{\"cursor\": \"${cursor}\"}"; then
			DROPBOX_ERROR="$(dropbox_error_text "${DROPBOX_RESPONSE_BODY}")"
			return 1
		fi
	done

	if [[ ${#nomes[@]} -gt 0 ]]; then
		DROPBOX_FILE_LIST="$(printf '%s\n' "${nomes[@]}")"
	fi

	if [[ ${#pastas[@]} -gt 0 ]]; then
		DROPBOX_FOLDER_LIST="$(printf '%s\n' "${pastas[@]}")"
	fi

	return 0
}

# Nome do backup mais recente de uma lista de nomes de arquivos. Só os
# arquivos que combinam com o BACKUP_FILENAME_PATTERN entram na disputa.
function latest_backup_name() {
	local lista="$1"
	local nome
	local -a nomes=()

	while IFS= read -r nome; do
		[[ -n "${nome}" ]] || continue

		# O BACKUP_FILENAME_PATTERN é um glob de propósito: aqui ele casa
		# com o nome do arquivo.
		# shellcheck disable=SC2254
		case "${nome}" in
			${BACKUP_FILENAME_PATTERN}) nomes+=("${nome}") ;;
		esac
	done <<<"${lista}"

	if [[ ${#nomes[@]} -eq 0 ]]; then
		return 0
	fi

	printf '%s\n' "${nomes[@]}" | LC_ALL=C sort | tail -n 1
}

# Baixa um arquivo do dropbox para o disco. Devolve 1 quando o download falha.
function dropbox_download() {
	local token arquivo_destino url_destino status

	token="$1"
	arquivo_destino="$2"
	url_destino="$3"
	status=0

	DROPBOX_RESPONSE_CODE="$("${CURL_BIN}" --silent --show-error \
		--request POST \
		--header "Authorization: Bearer ${token}" \
		--header "Dropbox-API-Arg: {\"path\": \"${url_destino}\"}" \
		--output "${arquivo_destino}" \
		--write-out '%{http_code}' \
		"${DROPBOX_CONTENT_URL}/2/files/download")" || status=$?

	if [[ "${status}" -ne 0 || ! "${DROPBOX_RESPONSE_CODE}" =~ ^2 ]]; then
		# No erro o corpo da resposta (o json do dropbox) vai para o arquivo
		# de saída, então é de lá que sai a mensagem.
		DROPBOX_ERROR="$(dropbox_error_text "$(<"${arquivo_destino}")")"
		rm -f "${arquivo_destino}"
		return 1
	fi

	return 0
}

# Procura o backup mais recente entre os backups locais e o dropbox e guarda o
# caminho do arquivo em LATEST_BACKUP_ARCHIVE. Quando o backup mais recente
# está no dropbox ele é baixado para o diretório temporário.
#
# DROPBOX_AVAILABLE fica "true" quando o backup do dropbox foi encontrado e
# baixado. Ela é consultada pelo main para decidir se é preciso pedir a
# confirmação do usuário.
#
# Devolve 1 quando não existe backup nenhum.
function latest_backup() {
	local backup_local backup_dropbox token pasta_remota

	LATEST_BACKUP_ARCHIVE=""
	DROPBOX_AVAILABLE="false"

	backup_local="$(latest_local_backup "${LOCAL_BACKUP_DIR}")"

	token=""
	if dropbox_access_token; then
		token="${DROPBOX_ACCESS_TOKEN}"
	else
		if is_not_empty "${DROPBOX_ERROR}"; then
			echo_warning "falha ao pedir o token do dropbox: ${DROPBOX_ERROR}"
		else
			echo_warning "sem credenciais do dropbox: só os backups locais serão considerados"
		fi
	fi

	pasta_remota="$(dropbox_remote_path)"
	backup_dropbox=""
	if is_not_empty "${token}"; then
		if ! dropbox_list_folder "${token}" "${pasta_remota}"; then
			echo_warning "não foi possível listar os backups do dropbox (${pasta_remota}): ${DROPBOX_ERROR}"

			# Uma app com acesso só à pasta dela enxerga o dropbox a partir
			# da raiz dela (a string vazia na api). O backup pode estar
			# direto na raiz, sem a pasta configurada.
			if dropbox_list_folder "${token}" ""; then
				backup_dropbox="$(latest_backup_name "${DROPBOX_FILE_LIST}")"

				if is_not_empty "${backup_dropbox}"; then
					echo_warning "o backup está na raiz da app do dropbox (sem a pasta ${pasta_remota}): ajuste a DROPBOX_REMOTE_PATH"
					DROPBOX_BACKUP_PATH="/${backup_dropbox}"
					DROPBOX_AVAILABLE="true"
				else
					echo_warning "não há backup na raiz da app do dropbox (o que existe lá: ${DROPBOX_FOLDER_LIST})"
					backup_dropbox=""
				fi
			fi
		else
			backup_dropbox="$(latest_backup_name "${DROPBOX_FILE_LIST}")"

			if is_empty "${backup_dropbox}"; then
				echo_warning "nenhum backup encontrado no dropbox (${pasta_remota})"
			else
				# A pasta do dropbox foi consultada e tem backup: o mais recente
				# está lá ou é o local.
				DROPBOX_BACKUP_PATH="${pasta_remota}/${backup_dropbox}"
				DROPBOX_AVAILABLE="true"
			fi
		fi
	fi

	if is_empty "${backup_local}" && is_empty "${backup_dropbox}"; then
		return 1
	fi

	# Só existe backup local.
	if is_empty "${backup_dropbox}"; then
		LATEST_BACKUP_ARCHIVE="${LOCAL_BACKUP_DIR}/${backup_local}"
		return 0
	fi

	# Só existe backup no dropbox.
	if is_empty "${backup_local}"; then
		if ! download_dropbox_backup "${token}" "${backup_dropbox}"; then
			return 1
		fi
		return 0
	fi

	# Existe backup dos dois lados: vence o mais recente.
	if [[ "$(printf '%s\n%s\n' "${backup_local}" "${backup_dropbox}" | LC_ALL=C sort | tail -n 1)" == "${backup_dropbox}" ]]; then
		if ! download_dropbox_backup "${token}" "${backup_dropbox}"; then
			# O backup do dropbox é o mais novo, mas não deu para baixar:
			# o backup local é usado como plano B.
			echo_warning "usando o backup local: o backup do dropbox não pôde ser baixado"
			LATEST_BACKUP_ARCHIVE="${LOCAL_BACKUP_DIR}/${backup_local}"
			return 0
		fi
	else
		LATEST_BACKUP_ARCHIVE="${LOCAL_BACKUP_DIR}/${backup_local}"
	fi

	return 0
}

# Baixa o backup do dropbox para o diretório temporário e guarda o caminho em
# LATEST_BACKUP_ARCHIVE. Devolve 1 quando o download falha.
function download_dropbox_backup() {
	local token nome destino

	token="$1"
	nome="$2"
	destino="${WORK_DIR}/${nome}"

	if ! dropbox_download "${token}" "${destino}" "${DROPBOX_BACKUP_PATH}"; then
		echo_error "falha ao baixar o backup ${nome} do dropbox: ${DROPBOX_ERROR}"
		# O backup do dropbox existe, mas não pôde ser usado.
		DROPBOX_AVAILABLE="false"
		return 1
	fi

	LATEST_BACKUP_ARCHIVE="${destino}"
	DROPBOX_AVAILABLE="true"

	return 0
}

# Restaura o conteúdo de um volume a partir de um arquivo de backup. O
# backup é um tarball com o conteúdo de todos os volumes do container de
# backup (montados em /backup), então a pasta do volume é procurada dentro
# do tarball.
#
# A extração acontece dentro de um container para que o dono e as permissões
# dos arquivos sejam preservados.
#
# Devolve 0 quando o volume foi restaurado e 2 quando o backup não tem o
# volume (o volume fica vazio).
function restore_volume() {
	local arquivo_backup volume pasta_backup nome_backup

	arquivo_backup="$1"
	volume="$2"

	pasta_backup="$(dirname "${arquivo_backup}")"
	nome_backup="$(basename "${arquivo_backup}")"

	# O script do container é passado entre aspas simples de propósito: as
	# variáveis dele (\${ARCHIVE_NAME} e \${VOLUME_NAME}) são expandidas
	# dentro do container, e não aqui.
	# shellcheck disable=SC2016
	"${DOCKER_BIN}" run --rm \
		--entrypoint sh \
		--volume "${volume}:/restore" \
		--volume "${pasta_backup}:/archive:ro" \
		--env "ARCHIVE_NAME=${nome_backup}" \
		--env "VOLUME_NAME=${volume}" \
		"${BACKUP_IMAGE}" \
		-c 'set -e
			mkdir -p /tmp/restore
			tar -xzf "/archive/${ARCHIVE_NAME}" -C /tmp/restore
			if [ -d "/tmp/restore/backup/${VOLUME_NAME}" ]; then
				origem="/tmp/restore/backup/${VOLUME_NAME}"
			else
				origem="$(find /tmp/restore -maxdepth 4 -type d -name "${VOLUME_NAME}" | head -n 1)"
			fi
			if [ -z "${origem}" ]; then
				echo "o backup nao contem o volume ${VOLUME_NAME}" >&2
				exit 2
			fi
			cp -a "${origem}/." /restore/
		'
}

# Separa a entrada de um array de volumes.
#
# A entrada tem o formato "volume" ou
# "volume@container@volume_backup@tipo_de_banco", por exemplo
# "redmine_mysql@db@redmine_db_backup@mysql".
#
# Devolve 0 e preenche VOLUME_ENTRY_NAME, VOLUME_ENTRY_CONTAINER,
# VOLUME_ENTRY_BACKUP_VOLUME e VOLUME_ENTRY_DB_TYPE, ou 1 quando a entrada
# não é válida.
function parse_volume_entry() {
	local entrada="$1"
	local nome container backup tipo resto
	local IFS='@'

	VOLUME_ENTRY_NAME=""
	VOLUME_ENTRY_CONTAINER=""
	VOLUME_ENTRY_BACKUP_VOLUME=""
	VOLUME_ENTRY_DB_TYPE=""

	read -r nome container backup tipo resto <<<"${entrada}" || true

	if is_empty "${nome}"; then
		return 1
	fi

	VOLUME_ENTRY_NAME="${nome}"

	# A entrada sem "@" é só o nome do volume.
	if is_empty "${container}" && is_empty "${backup}" && is_empty "${tipo}"; then
		return 0
	fi

	if is_empty "${container}" || is_empty "${backup}" || is_empty "${tipo}"; then
		return 1
	fi

	# Um "@" a mais no nome da entrada é um erro de escrita.
	if is_not_empty "${resto}"; then
		return 1
	fi

	case "${tipo}" in
		mysql|postgres) ;;
		*) return 1 ;;
	esac

	VOLUME_ENTRY_CONTAINER="${container}"
	VOLUME_ENTRY_BACKUP_VOLUME="${backup}"
	VOLUME_ENTRY_DB_TYPE="${tipo}"

	return 0
}

# Diz se o valor está no array. Devolve 0 quando está, 1 quando não.
function array_contains() {
	local valor="$1"
	shift

	local item
	for item in "$@"; do
		if [[ "${item}" == "${valor}" ]]; then
			return 0
		fi
	done

	return 1
}

# Roda o docker compose do stack. Os argumentos são repassados como estão
# ("up -d", "ps -q", ...).
function compose() {
	local -a argumentos=()

	if is_not_empty "${COMPOSE_FILE:-}"; then
		argumentos+=("--file" "${COMPOSE_FILE}")
	fi

	"${DOCKER_BIN}" compose "${argumentos[@]+"${argumentos[@]}"}" "$@"
}

# Diz se o container do serviço já estava rodando. Devolve 0 quando estava,
# 1 quando não.
function compose_service_running() {
	local servico="$1"
	local id
	local estado

	# O "sed" (e não o "head") é usado de propósito: o "head" fecha o pipe
	# antes do fim da saída e, no modo pipefail, isso derruba o script.
	id="$(compose ps -aq "${servico}" 2>/dev/null | sed -n '1p')"

	if is_empty "${id}"; then
		return 1
	fi

	estado="$("${DOCKER_BIN}" inspect --format '{{.State.Running}}' "${id}" 2>/dev/null || true)"

	if [[ "${estado}" == "true" ]]; then
		return 0
	fi

	return 1
}

# Procura um arquivo .sql dentro de um volume. Devolve 0 e imprime o caminho
# do arquivo (relativo à raiz do volume), ou 1 quando não há nenhum.
function find_sql_file() {
	local volume="$1"
	local arquivos

	arquivos="$("${DOCKER_BIN}" run --rm \
		--entrypoint sh \
		--volume "${volume}:/backup:ro" \
		"${BACKUP_IMAGE}" \
		-c 'find /backup -type f -name "*.sql" 2>/dev/null | head -n 1')" || return 1

	arquivos="$(printf '%s' "${arquivos}" | tr -d '\r' | head -n 1)"

	if is_empty "${arquivos}"; then
		return 1
	fi

	# O caminho vem com o prefixo "/backup", que é o ponto de montagem do
	# volume dentro do container.
	printf '%s' "${arquivos#/backup/}"
}

# Comando do cliente do banco que roda dentro do container do banco.
#
# O comando é montado para ser expandido dentro do container: a senha vem
# do ambiente do próprio container (MYSQL_ROOT_PASSWORD, POSTGRES_PASSWORD)
# e por isso nunca aparece na linha de comando do host nem no log do
# docker compose.
function db_client_command() {
	local tipo="$1"

	case "${tipo}" in
		mysql)
			# O comando é expandido dentro do container: a senha vem do
			# ambiente dele e não aparece no comando do host.
			# shellcheck disable=SC2016
			printf 'mysql -uroot -p"${MYSQL_ROOT_PASSWORD:-}"'
			;;
		postgres)
			# shellcheck disable=SC2016
			printf 'export PGPASSWORD="${POSTGRES_PASSWORD:-}"; psql -U "${POSTGRES_USER:-postgres}" -d "${POSTGRES_DB:-${POSTGRES_USER:-postgres}}"'
			;;
		*)
			return 1
			;;
	esac
}

# Comando que confere se o banco já está aceitando conexão.
function db_ready_command() {
	local tipo="$1"

	case "${tipo}" in
		mysql)
			# shellcheck disable=SC2016
			printf 'mysql -uroot -p"${MYSQL_ROOT_PASSWORD:-}" -e "SELECT 1"'
			;;
		postgres)
			# shellcheck disable=SC2016
			printf 'export PGPASSWORD="${POSTGRES_PASSWORD:-}"; psql -U "${POSTGRES_USER:-postgres}" -d "${POSTGRES_DB:-${POSTGRES_USER:-postgres}}" -c "SELECT 1"'
			;;
		*)
			return 1
			;;
	esac
}

# Espera o banco ficar pronto para receber o dump. Devolve 0 quando o banco
# respondeu, 1 quando o tempo acabou.
function wait_for_db() {
	local container="$1"
	local tipo="$2"
	local comando
	local tentativas=0
	local limite=$(( DB_READY_TIMEOUT / 2 ))

	comando="$(db_ready_command "${tipo}")" || return 1

	while [[ ${tentativas} -lt ${limite} ]]; do
		if "${DOCKER_BIN}" exec "${container}" sh -c "${comando}" >/dev/null 2>&1; then
			return 0
		fi

		tentativas=$(( tentativas + 1 ))
		sleep 2
	done

	return 1
}

# Restaura o volume de dados do banco a partir de um arquivo .sql que está
# no volume de backup.
#
# O volume de dados está vazio (ele acabou de ser criado), então o container
# do banco sobe em cima dele e o dump é carregado nele.
#
# Devolve 0 quando o dump foi restaurado, 1 quando o volume de backup não
# tem um arquivo .sql e 2 quando a restauração falhou.
function restore_volume_from_sql() {
	local volume_dados="$1"
	local servico="$2"
	local volume_backup="$3"
	local tipo="$4"
	local arquivo_sql
	local comando
	local comando_leitura
	local id_container

	if is_empty "${COMPOSE_FILE:-}"; then
		echo_error "sem o arquivo do docker compose não é possível subir o container do banco"
		return 2
	fi

	arquivo_sql="$(find_sql_file "${volume_backup}")" || return 1

	if is_empty "${arquivo_sql}"; then
		return 1
	fi

	# O container do banco sobe em cima do volume de dados (que está
	# vazio) e o dump é carregado nele.
	if ! compose up -d --no-deps "${servico}"; then
		echo_error "não foi possível subir o container ${servico} do docker compose"
		return 2
	fi

	id_container="$(compose ps -q "${servico}" | sed -n '1p')"

	if is_empty "${id_container}"; then
		echo_error "o container ${servico} não foi encontrado no docker compose"
		return 2
	fi

	if ! wait_for_db "${id_container}" "${tipo}"; then
		echo_error "o banco do container ${servico} não ficou pronto para receber o dump"
		return 2
	fi

	comando="$(db_client_command "${tipo}")" || return 2

	printf -v comando_leitura 'cat "%s"' "/backup/${arquivo_sql}"

	echo_arrow "restaurando o dump ${arquivo_sql} no container ${servico} (volume ${volume_dados})"

	if ! "${DOCKER_BIN}" run --rm \
		--entrypoint sh \
		--volume "${volume_backup}:/backup:ro" \
		"${BACKUP_IMAGE}" \
		-c "${comando_leitura}" \
		| "${DOCKER_BIN}" exec -i "${id_container}" sh -c "${comando}"; then
		echo_error "não foi possível restaurar o dump ${arquivo_sql} no container ${servico}"
		return 2
	fi

	return 0
}

# Para o container do banco que o script subiu para o restore.
function stop_compose_service() {
	local servico="$1"

	if ! compose stop "${servico}"; then
		echo_warning "não foi possível parar o container ${servico}"
		return 1
	fi

	echo_success "container ${servico} parado"

	return 0
}

# Restaura o volume de backup do banco e, quando ele tem um arquivo .sql, o
# volume de dados é restaurado a partir desse dump.
#
# Devolve 0 quando o volume de dados foi restaurado.
function restore_volume_from_backup_volume() {
	local entrada="$1"
	local volume container volume_backup tipo
	local status=0
	local ja_rodava=0

	if ! parse_volume_entry "${entrada}"; then
		error_exit "entrada inválida no array VOLUMES_TO_CREATE_AND_RESTORE: ${entrada}"
	fi

	volume="${VOLUME_ENTRY_NAME}"
	container="${VOLUME_ENTRY_CONTAINER}"
	volume_backup="${VOLUME_ENTRY_BACKUP_VOLUME}"
	tipo="${VOLUME_ENTRY_DB_TYPE}"

	# O volume de backup foi criado junto com os outros volumes (quando
	# não existia). Ele só é restaurado do backup se acabou de ser criado:
	# um volume que já existe pode ter um dump mais novo que o backup.
	if array_contains "${volume_backup}" "${VOLUMES_CRIADOS[@]+"${VOLUMES_CRIADOS[@]}"}"; then
		status=0
		restore_volume "${LATEST_BACKUP_ARCHIVE}" "${volume_backup}" || status=$?

		case "${status}" in
			0) echo_success "volume de backup ${volume_backup} restaurado" ;;
			2) echo_warning "o backup não contém o volume de backup ${volume_backup}" ;;
			*) error_exit "não foi possível restaurar o volume de backup ${volume_backup}" ;;
		esac
	fi

	# O container do banco só é parado se o script foi quem subiu ele.
	if compose_service_running "${container}"; then
		ja_rodava=1
	fi

	status=0
	restore_volume_from_sql "${volume}" "${container}" "${volume_backup}" "${tipo}" || status=$?

	case "${status}" in
		0)
			echo_success "volume ${volume} restaurado a partir do dump .sql"
			;;
		1)
			# Não há arquivo .sql no volume de backup: o volume de
			# dados é restaurado do backup, como antes.
			echo_warning "o volume de backup ${volume_backup} não tem um arquivo .sql: o volume ${volume} será restaurado do backup"

			status=0
			restore_volume "${LATEST_BACKUP_ARCHIVE}" "${volume}" || status=$?

			case "${status}" in
				0) echo_success "volume ${volume} restaurado" ;;
				2) echo_warning "o backup não contém o volume ${volume}: ele ficou vazio" ;;
				*) error_exit "não foi possível restaurar o volume ${volume}" ;;
			esac
			;;
		*)
			error_exit "não foi possível restaurar o volume ${volume} a partir do dump .sql"
			;;
	esac

	if [[ ${ja_rodava} -eq 0 ]]; then
		stop_compose_service "${container}" || true
	fi

	return 0
}

# Restaura um volume do array VOLUMES_TO_CREATE_AND_RESTORE.
#
# A entrada tem o formato "volume" ou
# "volume@container@volume_backup@tipo_de_banco".
#
# Sem o "@" o volume é restaurado do backup, como sempre foi. Com o "@" o
# volume é restaurado a partir do arquivo .sql do volume de backup (quando
# houver um); sem esse arquivo o backup do volume é restaurado.
function restore_volume_entry() {
	local entrada="$1"
	local volume
	local status=0

	if ! parse_volume_entry "${entrada}"; then
		error_exit "entrada inválida no array VOLUMES_TO_CREATE_AND_RESTORE: ${entrada}"
	fi

	volume="${VOLUME_ENTRY_NAME}"

	# Sem o "@" o volume é restaurado do backup.
	if is_empty "${VOLUME_ENTRY_CONTAINER}"; then
		restore_volume "${LATEST_BACKUP_ARCHIVE}" "${volume}" || status=$?

		case "${status}" in
			0) echo_success "volume ${volume} restaurado" ;;
			2) echo_warning "o backup não contém o volume ${volume}: ele ficou vazio" ;;
			*) error_exit "não foi possível restaurar o volume ${volume}" ;;
		esac

		return 0
	fi

	restore_volume_from_backup_volume "${entrada}"
}


# **********************
#   Image helpers
# **********************

# Separa o nome da imagem no repositório e na tag.
#
# Devolve "repo tag" (o repo vem primeiro). O nome pode ser:
#   repo/imagem:tag   (o caso do docker hub)
#   imagem:tag        (imagem oficial do docker hub)
#   imagem            (sem tag: a tag é a "latest")
#
# O repositório das imagens oficiais do docker hub é a pasta "library".
function split_image_name() {
	local imagem="$1"
	local repo tag ultima_parte

	ultima_parte="${imagem##*/}"

	# A tag é o que vem depois do último ":" da última parte do nome (um
	# ":" antes da última "/" é a porta do registro, não a tag).
	if [[ "${ultima_parte}" == *:* ]]; then
		repo="${imagem%:*}"
		tag="${ultima_parte##*:}"
	else
		repo="${imagem}"
		tag="latest"
	fi

	if [[ "${repo}" != */* ]]; then
		repo="library/${repo}"
	fi

	printf '%s %s\n' "${repo}" "${tag}"
}

# Pega o token de acesso do registro para o repositório.
#
# O token não é um secret: ele é público e vale por alguns minutos. O
# escopo é só de leitura ("repository:<repo>:pull").
#
# Devolve 1 quando o registro não devolve o token.
function registry_token() {
	local repo="$1"
	local url corpo token

	url="${DOCKER_AUTH_URL}/token?service=${DOCKER_AUTH_SERVICE}&scope=repository:${repo}:pull"

	if ! corpo="$("${CURL_BIN}" --silent --show-error --fail --location "${url}")"; then
		return 1
	fi

	token="$(printf '%s' "${corpo}" | jq -r '.token // empty')"

	if is_empty "${token}"; then
		return 1
	fi

	printf '%s' "${token}"
	return 0
}

# Digest do manifesto da imagem no registro (o sha256 do conteúdo).
#
# O digest vem no cabeçalho "Docker-Content-Digest" da resposta do
# registro.
#
# Devolve 1 quando o registro não responde (ou quando a imagem não
# existe lá).
function remote_image_digest() {
	local imagem="$1"
	local repo tag token url digest

	read -r repo tag <<<"$(split_image_name "${imagem}")"

	if ! token="$(registry_token "${repo}")"; then
		return 1
	fi

	url="${DOCKER_REGISTRY_URL}/v2/${repo}/manifests/${tag}"

	headers_file="$(mktemp)"

	if ! "${CURL_BIN}" --silent --show-error --fail --location \
			--dump-header "${headers_file}" \
			--output /dev/null \
			--header "Authorization: Bearer ${token}" \
			--header "Accept: ${DOCKER_MANIFEST_ACCEPT}" \
			"${url}" >/dev/null 2>&1; then
		rm -f "${headers_file}"
		return 1
	fi

	digest="$(tr -d '\r' <"${headers_file}" \
		| awk 'tolower($1) == "docker-content-digest:" { print $2; exit }')"

	rm -f "${headers_file}"

	if is_empty "${digest}"; then
		return 1
	fi

	printf '%s' "${digest}"
	return 0
}

# Digest da imagem local (o RepoDigest: o sha256 do manifesto que o
# registro entregou quando a imagem foi baixada).
#
# Devolve 1 quando a imagem não está na máquina. Quando ela está, mas
# não tem RepoDigest (foi construída localmente), devolve a string
# vazia.
function local_image_digest() {
	local imagem="$1"
	local repo digests

	read -r repo _ <<<"$(split_image_name "${imagem}")"

	if ! digests="$("${DOCKER_BIN}" image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "${imagem}" 2>/dev/null)"; then
		return 1
	fi

	# O RepoDigest vem no formato "repo@sha256:...". A entrada do mesmo
	# repositório é a que interessa (a imagem pode estar em mais de um
	# registro). O "library/" das imagens oficiais do docker hub não
	# aparece no RepoDigest.
	printf '%s\n' "${digests}" | awk -v repo="${repo}" -F'@' '
		{
			nome = $1
			alvo = repo
			sub("^library/", "", nome)
			sub("^library/", "", alvo)
			if (nome == alvo) {
				print $2
				exit
			}
		}
	'
}

# Atualiza a imagem do docker hub quando a tag foi republicada.
#
# O digest remoto (o sha256 do manifesto no registro) é comparado com o
# digest local (o RepoDigest da imagem que está na máquina). Quando os
# dois são iguais a imagem local já é a do registro e nada é baixado.
# Quando são diferentes a imagem é baixada de novo (o "docker pull" de
# uma tag que já existe traz o conteúdo novo).
#
# Devolve 0 quando a imagem está em dia (ou foi atualizada) e 1 quando
# o download falhou.
function update_image() {
	local imagem="$1"
	local remoto local_digest

	echo_header "Imagem ${imagem}:"

	if ! remoto="$(remote_image_digest "${imagem}")"; then
		echo_warning "não foi possível ler o digest de ${imagem} no registro: a imagem não foi verificada"
		return 0
	fi

	local_digest="$(local_image_digest "${imagem}" 2>/dev/null || true)"

	if is_not_empty "${local_digest}" && [[ "${local_digest}" == "${remoto}" ]]; then
		echo_success "já está atualizada (${remoto})"
		return 0
	fi

	echo_arrow "atualizando (digest no registro: ${remoto})"

	if ! "${DOCKER_BIN}" pull --quiet "${imagem}" >/dev/null; then
		echo_error "não foi possível baixar a imagem ${imagem}"
		return 1
	fi

	echo_success "imagem atualizada"
	return 0
}

# Atualiza as imagens do stack (o array IMAGES_TO_UPDATE).
#
# O array é opcional: um stack sem imagem para atualizar não define ele.
function update_images() {
	local imagem

	if ! declare -p IMAGES_TO_UPDATE >/dev/null 2>&1; then
		return 0
	fi

	if [[ ${#IMAGES_TO_UPDATE[@]} -eq 0 ]]; then
		return 0
	fi

	for imagem in "${IMAGES_TO_UPDATE[@]}"; do
		if ! update_image "${imagem}"; then
			echo_warning "a imagem ${imagem} ficou desatualizada"
		fi
	done
}

# **********************
#   Main function
# **********************

function main() {
	# Trap signals
	trap "signal_exit TERM" TERM HUP
	trap "signal_exit INT"  INT
	trap clean_up EXIT

	WORK_DIR="$(mktemp -d)"

	if ! docker_available; then
		error_exit "docker não está disponível"
	fi

	load_stack_config

	create_external_networks

	restore_missing_volumes

	update_images

	return 0
}

# Cria as redes externas do stack que ainda não existem.
function create_external_networks() {
	echo_header "Redes externas:"
	local network
	for network in "${NETWORKS[@]}"; do
		if network_exists "${network}"; then
			echo_success "rede ${network} já existe"
			continue
		fi

		if ! create_network "${network}"; then
			error_exit "não foi possível criar a rede ${network}"
		fi
		echo_success "rede ${network} criada"
	done
}

# Cria os volumes que faltam e restaura neles o backup mais recente.
#
# Só os volumes que não existiam são restaurados: os que já existem
# podem ter dados mais novos que o backup.
#
# Os volumes são criados só depois da confirmação (veja mais abaixo): até
# lá nada é criado, então um ctrl+c na pergunta não deixa volume vazio
# pelo caminho.
function restore_missing_volumes() {
	local -a volumes_a_criar=()
	local -a entradas_a_restaurar=()
	local -a entradas_do_config=()
	local entrada volume

	# Os volumes que só precisam ser criados.
	for entrada in "${VOLUMES_TO_CREATE[@]+"${VOLUMES_TO_CREATE[@]}"}"; do
		if ! parse_volume_entry "${entrada}"; then
			error_exit "entrada inválida no array VOLUMES_TO_CREATE: ${entrada}"
		fi

		volume="${VOLUME_ENTRY_NAME}"

		# O mesmo volume não é processado duas vezes.
		if array_contains "${volume}" "${volumes_a_criar[@]+"${volumes_a_criar[@]}"}"; then
			continue
		fi

		if volume_exists "${volume}"; then
			echo_success "volume ${volume} já existe"
			continue
		fi

		volumes_a_criar+=("${volume}")
	done

	# Os volumes que são criados e restaurados. O VOLUMES (o nome antigo) é
	# o VOLUMES_TO_CREATE_AND_RESTORE de hoje.
	entradas_do_config=("${VOLUMES_TO_CREATE_AND_RESTORE[@]+"${VOLUMES_TO_CREATE_AND_RESTORE[@]}"}")
	entradas_do_config+=("${VOLUMES[@]+"${VOLUMES[@]}"}")

	for entrada in "${entradas_do_config[@]}"; do
		if ! parse_volume_entry "${entrada}"; then
			error_exit "entrada inválida no array VOLUMES_TO_CREATE_AND_RESTORE: ${entrada}"
		fi

		volume="${VOLUME_ENTRY_NAME}"

		# Uma entrada com "@" tem dois volumes: o de dados e o de backup.
		# O de backup entra na lista dos volumes a criar: ele é criado
		# quando não existe, mesmo quando o volume de dados já existe (e
		# portanto não há restore).
		if is_not_empty "${VOLUME_ENTRY_BACKUP_VOLUME}" \
			&& ! array_contains "${VOLUME_ENTRY_BACKUP_VOLUME}" "${volumes_a_criar[@]+"${volumes_a_criar[@]}"}"; then
			volumes_a_criar+=("${VOLUME_ENTRY_BACKUP_VOLUME}")
		fi

		if array_contains "${volume}" "${volumes_a_criar[@]+"${volumes_a_criar[@]}"}"; then
			continue
		fi

		if volume_exists "${volume}"; then
			echo_success "volume ${volume} já existe"
			continue
		fi

		volumes_a_criar+=("${volume}")
		entradas_a_restaurar+=("${entrada}")
	done

	if [[ ${#volumes_a_criar[@]} -eq 0 ]]; then
		echo_header "Todos os volumes já existiam, nada a restaurar"
		return 0
	fi

	# O backup só é procurado quando há volume para restaurar.
	if [[ ${#entradas_a_restaurar[@]} -gt 0 ]]; then
		echo_header "Procurando o backup dos volumes novos"

		if ! latest_backup; then
			echo_warning "nenhum backup disponível para restaurar"
		fi

		# O backup do dropbox pode ser o mais recente, então a falta dele deixa o
		# restore incompleto (com dados antigos ou sem dados nenhum). Nesse caso
		# o usuário decide se continua mesmo assim.
		if [[ "${DROPBOX_AVAILABLE}" != "true" ]]; then
			if ! confirm "o backup do dropbox não está disponível. Quer continuar mesmo assim?"; then
				error_exit "cancelado: o backup do dropbox não está disponível"
			fi
		fi
	fi

	# Agora os volumes são criados, já com o backup na mão.
	for volume in "${volumes_a_criar[@]}"; do
		if ! create_volume "${volume}"; then
			error_exit "não foi possível criar o volume ${volume}"
		fi
		echo_success "volume ${volume} criado"

		VOLUMES_CRIADOS+=("${volume}")
	done

	if [[ ${#entradas_a_restaurar[@]} -eq 0 ]]; then
		return 0
	fi

	if is_empty "${LATEST_BACKUP_ARCHIVE}"; then
		echo_warning "nenhum backup para restaurar: os volumes criados ficaram vazios"
		return 0
	fi

	echo_arrow "backup: ${LATEST_BACKUP_ARCHIVE}"
	echo_header "Restaurando o último backup nos volumes criados"

	for entrada in "${entradas_a_restaurar[@]}"; do
		restore_volume_entry "${entrada}"
	done

	return 0
}

# O script só roda quando é executado. Quando é carregado com "source" (por
# exemplo pela suíte de testes) apenas as funções são definidas.
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
	main
fi
