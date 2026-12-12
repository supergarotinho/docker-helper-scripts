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

		if ! declare -p VOLUMES >/dev/null 2>&1; then
			exit 1
		fi

		if ! declare -p NETWORKS >/dev/null 2>&1; then
			exit 2
		fi

		case "$(declare -p VOLUMES)" in
			"declare -a"*) ;;
			*) exit 1 ;;
		esac

		case "$(declare -p NETWORKS)" in
			"declare -a"*) ;;
			*) exit 2 ;;
		esac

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

		declare -p VOLUMES NETWORKS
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
		*) error_exit "não foi possível carregar o arquivo de configuração: ${arquivo}" ;;
	esac

	# O eval acontece no escopo global: um "declare" dentro de uma função
	# criaria uma variável local, que sumiria no fim da função.
	eval "$(printf '%s\n' "${declaracoes}" | sed 's/^declare /declare -g /')"

	echo_arrow "configuração carregada de ${arquivo}"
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
	local volume
	for volume in "${VOLUMES[@]}"; do
		if volume_exists "${volume}"; then
			echo_success "volume ${volume} já existe"
			continue
		fi

		volumes_a_criar+=("${volume}")
	done

	if [[ ${#volumes_a_criar[@]} -eq 0 ]]; then
		echo_header "Todos os volumes já existiam, nada a restaurar"
		return 0
	fi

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

	# Agora os volumes são criados, já com o backup na mão.
	for volume in "${volumes_a_criar[@]}"; do
		if ! create_volume "${volume}"; then
			error_exit "não foi possível criar o volume ${volume}"
		fi
		echo_success "volume ${volume} criado"
	done

	if is_empty "${LATEST_BACKUP_ARCHIVE}"; then
		echo_warning "nenhum backup para restaurar: os volumes criados ficaram vazios"
		return 0
	fi

	echo_arrow "backup: ${LATEST_BACKUP_ARCHIVE}"
	echo_header "Restaurando o último backup nos volumes criados"

	local status
	for volume in "${volumes_a_criar[@]}"; do
		status=0
		restore_volume "${LATEST_BACKUP_ARCHIVE}" "${volume}" || status=$?

		case "${status}" in
			0)
				echo_success "volume ${volume} restaurado"
				;;
			2)
				echo_warning "o backup não contém o volume ${volume}: ele ficou vazio"
				;;
			*)
				error_exit "não foi possível restaurar o volume ${volume}"
				;;
		esac
	done

	return 0
}

# O script só roda quando é executado. Quando é carregado com "source" (por
# exemplo pela suíte de testes) apenas as funções são definidas.
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
	main
fi
