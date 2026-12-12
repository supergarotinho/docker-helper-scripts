#!/usr/bin/env bash
# Helpers compartilhados pela suíte de testes do init.sh.
#
# As variáveis daqui são consumidas pelos arquivos .bats, que o shellcheck não
# lê, por isso o SC2034 (variável seemingly unused) é desligado no arquivo.
# shellcheck disable=SC2034

# Caminho do script que está sendo testado.
INIT_SCRIPT="${BATS_TEST_DIRNAME}/../init.sh"

# Estado do docker falso (volumes e redes que "existem").
FAKE_DOCKER_STATE="${BATS_TEST_TMPDIR}/docker"
FAKE_DOCKER_LOG="${BATS_TEST_TMPDIR}/docker.log"

# Estado do dropbox falso.
FAKE_DROPBOX_LIST="${BATS_TEST_TMPDIR}/dropbox_list.json"
FAKE_DROPBOX_FILE="${BATS_TEST_TMPDIR}/dropbox_backup.tar.gz"

# Log das chamadas feitas ao dropbox (serve para conferir que a api não foi
# chamada quando não havia o que restaurar).
FAKE_CURL_LOG="${BATS_TEST_TMPDIR}/curl.log"

# Log único com todas as chamadas (docker e curl), na ordem em que
# aconteceram. Serve para conferir a ordem das operações.
FAKE_CALLS_LOG="${BATS_TEST_TMPDIR}/calls.log"

# As fakes (docker e curl) precisam destes dados no ambiente.
export FAKE_DOCKER_STATE FAKE_DOCKER_LOG FAKE_DROPBOX_LIST FAKE_DROPBOX_FILE FAKE_CURL_LOG FAKE_CALLS_LOG

# Diretório local dos backups (equivalente ao backup/local_backups).
LOCAL_BACKUP_DIR="${BATS_TEST_TMPDIR}/local_backups"

# Arquivo de configuração do stack usado pelos testes: é ele quem define os
# arrays VOLUMES e NETWORKS lidos pelo init.sh.
INIT_CONFIG_FILE="${BATS_TEST_TMPDIR}/docker-helper.env"

# Volumes e redes padrão da suíte. São os mesmos do stack do local-proxy, para
# que os testes sejam uma cópia do uso real.
DEFAULT_VOLUMES=(dockmon_data ntfy_cache ntfy_lib)
DEFAULT_NETWORKS=(traefik_proxy)

# Imagens padrão da suíte (o array IMAGES_TO_UPDATE do arquivo de
# configuração).
DEFAULT_IMAGES=(supergarotinho/redmine_4_1_1:latest)

# Escreve um arquivo de configuração com os arrays VOLUMES e NETWORKS.
#
#   write_stack_config <arquivo> [volume...]
#
# Sem volume, usa os volumes padrão da suíte. As redes são sempre as padrão.
write_stack_config() {
	local arquivo="$1"
	shift

	local -a volumes=("$@")
	if [[ ${#volumes[@]} -eq 0 ]]; then
		volumes=("${DEFAULT_VOLUMES[@]}")
	fi

	{
		echo "VOLUMES=("
		local volume
		for volume in "${volumes[@]}"; do
			echo "	${volume}"
		done
		echo ")"
		echo
		echo "NETWORKS=("
		local network
		for network in "${DEFAULT_NETWORKS[@]}"; do
			echo "	${network}"
		done
		echo ")"
	} >"${arquivo}"
}

# Escreve um arquivo de configuração com os arrays VOLUMES, NETWORKS e
# IMAGES_TO_UPDATE.
#
#   write_stack_config_with_images <arquivo> [volume...]
#
# As imagens vêm do array STACK_IMAGES (quando ele não está setado, as
# imagens padrão da suíte são usadas).
write_stack_config_with_images() {
	local arquivo="$1"
	shift

	local -a volumes=("$@")
	if [[ ${#volumes[@]} -eq 0 ]]; then
		volumes=("${DEFAULT_VOLUMES[@]}")
	fi

	local -a imagens=("${STACK_IMAGES[@]+"${STACK_IMAGES[@]}"}")
	if [[ ${#imagens[@]} -eq 0 ]]; then
		imagens=("${DEFAULT_IMAGES[@]}")
	fi

	{
		echo "VOLUMES=("
		local volume
		for volume in "${volumes[@]}"; do
			echo "	${volume}"
		done
		echo ")"
		echo
		echo "NETWORKS=("
		local network
		for network in "${DEFAULT_NETWORKS[@]}"; do
			echo "	${network}"
		done
		echo ")"
		echo
		echo "IMAGES_TO_UPDATE=("
		local imagem
		for imagem in "${imagens[@]}"; do
			echo "	${imagem}"
		done
		echo ")"
	} >"${arquivo}"
}

# Prepara o diretório do docker falso e o arquivo de log.
setup_fake_docker() {
	mkdir -p "${FAKE_DOCKER_STATE}/volumes" "${FAKE_DOCKER_STATE}/networks" "${BATS_TEST_TMPDIR}/bin"
	: >"${FAKE_DOCKER_LOG}"
	: >"${FAKE_CALLS_LOG}"
	cat >"${BATS_TEST_TMPDIR}/bin/docker" <<'EOF'
#!/usr/bin/env bash
set -u

STATE="${FAKE_DOCKER_STATE}"
LOG="${FAKE_DOCKER_LOG}"

volumes_dir="${STATE}/volumes"
networks_dir="${STATE}/networks"

log() {
	printf '%s\n' "$*" >>"${LOG}"
	printf 'docker %s\n' "$*" >>"${FAKE_CALLS_LOG}"
}

case "${1:-}" in
	version)
		if [[ "${FAKE_DOCKER_UNAVAILABLE:-}" == "1" ]]; then
			echo "docker: comando não encontrado" >&2
			exit 1
		fi
		exit 0
		;;
	volume)
		case "${2:-}" in
			inspect)
				[[ -d "${volumes_dir}/${3}" ]]
				exit $?
				;;
			create)
				if [[ "${FAKE_DOCKER_FAIL_VOLUME_CREATE:-}" == "${3}" ]]; then
					echo "docker: erro ao criar o volume ${3}" >&2
					exit 1
				fi
				mkdir -p "${volumes_dir}/${3}"
				log "volume create ${3}"
				exit 0
				;;
			rm)
				rm -rf "${volumes_dir:?}/${3}"
				log "volume rm ${3}"
				exit 0
				;;
		esac
		;;
	network)
		case "${2:-}" in
			inspect)
				[[ -d "${networks_dir}/${3}" ]]
				exit $?
				;;
			create)
				mkdir -p "${networks_dir}/${3}"
				log "network create ${3}"
				exit 0
				;;
		esac
		;;
	run)
		# Simula o "docker run" do restore. O script do container roda local
		# com os caminhos reescritos para o ambiente de teste.
		volume=""
		archive=""
		script=""
		envs=()

		while [[ $# -gt 0 ]]; do
			case "$1" in
				--rm)
					shift
					;;
				--entrypoint)
					shift 2
					;;
				--volume)
					spec="$2"
					case "${spec}" in
						*:/restore) volume="${spec%%:/restore}" ;;
						*:/archive:ro) archive="${spec%%:/archive:ro}" ;;
					esac
					shift 2
					;;
				--env)
					envs+=("$2")
					shift 2
					;;
				-c)
					script="$2"
					shift 2
					;;
				*)
					shift
					;;
			esac
		done

		if [[ -z "${volume}" || -z "${archive}" ]]; then
			echo "docker: run sem volume ou archive" >&2
			exit 1
		fi

		tmp="$(mktemp -d)"
		mkdir -p "${tmp}/restored"

		sed -e "s|/tmp/restore|${tmp}/restored|g" \
			-e "s|/archive|${archive}|g" \
			-e "s|/restore/|${volumes_dir}/${volume}/|g" \
			<<<"${script}" >"${tmp}/restore.sh"

		env ${envs[@]+"${envs[@]}"} sh "${tmp}/restore.sh"
		status=$?

		rm -rf "${tmp}"
		exit "${status}"
		;;
	image)
		case "${2:-}" in
			inspect)
				# Os RepoDigests da imagem local. O inspect falha
				# quando a imagem não está na máquina.
				if [[ "${FAKE_DOCKER_IMAGE_EXISTS:-1}" != "1" ]]; then
					echo "Error: No such image: ${*: -1}" >&2
					exit 1
				fi
				printf '%s\n' "${FAKE_DOCKER_REPO_DIGESTS:-}"
				exit 0
				;;
		esac
		;;
	pull)
		shift
		while [[ $# -gt 0 ]]; do
			case "$1" in
				--quiet|-q) shift ;;
				*) break ;;
			esac
		done

		if [[ "${FAKE_DOCKER_FAIL_PULL:-}" == "1" ]]; then
			echo "docker: erro ao baixar a imagem ${1:-}" >&2
			exit 1
		fi

		log "pull ${1:-}"
		exit 0
		;;
esac

echo "docker: comando desconhecido: $*" >&2
exit 1
EOF
	chmod +x "${BATS_TEST_TMPDIR}/bin/docker"
}

# Prepara o dropbox falso. A lista de arquivos e o arquivo baixado são
# ajustados pelos testes.
setup_fake_curl() {
	mkdir -p "${BATS_TEST_TMPDIR}/bin"
	: >"${FAKE_CURL_LOG}"

	printf '{"entries": [], "has_more": false}\n' >"${FAKE_DROPBOX_LIST}"

	cat >"${BATS_TEST_TMPDIR}/bin/curl" <<'EOF'
#!/usr/bin/env bash
set -u

url=""
output=""
write_out=""
dump_header=""
data=""
status="200"
corpo=""
digest_header=""
fail=""
headers=()

while [[ $# -gt 0 ]]; do
	case "$1" in
		--output)
			output="$2"
			shift 2
			;;
		--write-out)
			write_out="$2"
			shift 2
			;;
		--dump-header)
			dump_header="$2"
			shift 2
			;;
		--data|--data-urlencode)
			data="$2"
			shift 2
			;;
		--header)
			headers+=("$2")
			shift 2
			;;
		--request)
			shift 2
			;;
		--silent|--show-error)
			shift
			;;
		--fail)
			fail="1"
			shift
			;;
		*)
			url="$1"
			shift
			;;
	esac
done

printf '%s\n' "${url}" >>"${FAKE_CURL_LOG}"
printf 'curl %s\n' "${url}" >>"${FAKE_CALLS_LOG}"

case "${url}" in
	*/oauth2/token)
		if [[ "${FAKE_DROPBOX_TOKEN_FAIL:-}" == "1" ]]; then
			status="400"
			corpo='{"error_summary": "invalid_grant/...", "error": {".tag": "invalid_grant"}}'
		else
			corpo='{"access_token": "fake-token"}'
		fi
		;;
	*/files/list_folder)
		caminho="$(printf '%s' "${data}" | jq -r '.path // ""')"
		printf 'curl list_folder %s\n' "${caminho}" >>"${FAKE_CALLS_LOG}"

		if [[ "${caminho}" != "" && "${FAKE_DROPBOX_LIST_STATUS:-}" == "409" ]]; then
			# a pasta configurada não existe, mas a raiz da app existe
			status="409"
			corpo='{"error_summary": "path/not_found/...", "error": {".tag": "path", "path": {".tag": "not_found"}}}'
		elif [[ "${FAKE_DROPBOX_LIST_FAIL:-}" == "1" ]]; then
			status="500"
			corpo='{"error_summary": "internal_error/...", "error": {".tag": "internal_error"}}'
		else
			corpo="$(cat "${FAKE_DROPBOX_LIST}")"
		fi
		;;
	*/files/download)
		caminho="$(printf '%s' "${headers[*]}" | sed -n 's/.*Dropbox-API-Arg: {"path": "\([^"]*\)"}.*/\1/p')"
		printf 'curl download %s\n' "${caminho}" >>"${FAKE_CALLS_LOG}"

		if [[ "${FAKE_DROPBOX_DOWNLOAD_FAIL:-}" == "1" ]]; then
			status="409"
			corpo='{"error_summary": "path/not_found/...", "error": {".tag": "path", "path": {".tag": "not_found"}}}'
		else
			# o arquivo é binário: copia direto, sem passar por variável
			cp "${FAKE_DROPBOX_FILE}" "${output}"
		fi
		;;
	*auth.docker.io/token*)
		# o token do registro (ele não é um secret: é público e vale
		# por alguns minutos)
		corpo='{"token": "fake-registry-token"}'
		;;
	*/manifests/*)
		# o digest do manifesto no registro
		if [[ "${FAKE_REMOTE_DIGEST_FAIL:-}" == "1" ]]; then
			status="404"
			corpo='{"errors": [{"code": "MANIFEST_UNKNOWN"}]}'
		else
			corpo='{"schemaVersion": 2}'
			digest_header="${FAKE_REMOTE_DIGEST:-sha256:1111111111111111111111111111111111111111111111111111111111111111}"
		fi
		;;
	*)
		echo "curl: url desconhecida: ${url}" >&2
		exit 1
		;;
esac

# O digest do manifesto vem no cabeçalho da resposta.
if [[ -n "${dump_header}" ]]; then
	{
		printf 'HTTP/1.1 %s OK\r\n' "${status}"
		if [[ -n "${digest_header}" ]]; then
			printf 'Docker-Content-Digest: %s\r\n' "${digest_header}"
		fi
		printf 'Content-Type: application/vnd.docker.distribution.manifest.v2+json\r\n'
		printf '\r\n'
	} >"${dump_header}"
fi

if [[ -n "${corpo}" ]]; then
	if [[ -n "${output}" ]]; then
		printf '%s' "${corpo}" >"${output}"
	else
		printf '%s' "${corpo}"
	fi
fi

if [[ "${write_out}" == "%{http_code}" ]]; then
	printf '%s' "${status}"
fi

# Com o "--fail" o curl falha quando a resposta não é 2xx.
if [[ "${fail}" == "1" && "${status}" != 2* ]]; then
	exit 22
fi

exit 0
EOF
	chmod +x "${BATS_TEST_TMPDIR}/bin/curl"
}

# Cria um tarball de backup no formato gerado pelo docker-volume-backup: os
# volumes ficam dentro da pasta "backup" e os nomes das entradas começam com
# "/".
create_backup_archive() {
	local destino="$1"
	local conteudo="$2"
	local volume="$3"

	python3 - "${destino}" "${conteudo}" "${volume}" <<'EOF'
import io
import sys
import tarfile

destino, conteudo, volume = sys.argv[1], sys.argv[2], sys.argv[3]

with tarfile.open(destino, "w:gz") as tar:
    for nome, tipo in (
        ("/backup", tarfile.DIRTYPE),
        ("/backup/" + volume, tarfile.DIRTYPE),
        ("/backup/" + volume + "/arquivo.txt", tarfile.REGTYPE),
    ):
        info = tarfile.TarInfo(nome)
        info.type = tipo
        info.mode = 0o755 if tipo == tarfile.DIRTYPE else 0o644
        info.uid = 1000
        info.gid = 1000
        dados = b""
        if tipo == tarfile.REGTYPE:
            dados = (conteudo + "\n").encode()
            info.size = len(dados)
        tar.addfile(info, io.BytesIO(dados))
EOF
}

# Deixa o dropbox falso.listando um arquivo.
setup_dropbox_file() {
	local nome="$1"

	printf '{"entries": [{".tag": "file", "name": "%s"}], "has_more": false}\n' "${nome}" >"${FAKE_DROPBOX_LIST}"
}

# Deixa o dropbox falso.listando uma pasta e um arquivo que não é backup.
setup_dropbox_root() {
	local pasta="$1"
	local arquivo="$2"

	printf '{"entries": [{".tag": "folder", "name": "%s"}, {".tag": "file", "name": "%s"}], "has_more": false}\n' \
		"${pasta}" "${arquivo}" >"${FAKE_DROPBOX_LIST}"
}

# Aponta o script para o diretório de backups e para as credenciais falsas.
# Por padrão as perguntas do script são respondidas com "sim", para os testes
# que não são sobre a confirmação rodarem sem terminal.
export_script_env() {
	export PATH="${BATS_TEST_TMPDIR}/bin:${PATH}"
	export LOCAL_BACKUP_DIR="${LOCAL_BACKUP_DIR}"
	export DROPBOX_APP_KEY="app-key"
	export DROPBOX_APP_SECRET="app-secret"
	export DROPBOX_REFRESH_TOKEN="refresh-token"
	export DROPBOX_REMOTE_PATH="/local_proxy"
	export INIT_ASSUME_YES=1

	# O init.sh lê os arrays VOLUMES e NETWORKS do arquivo de configuração.
	write_stack_config "${INIT_CONFIG_FILE}"
	export INIT_CONFIG_FILE
}

# Roda o script respondendo a pergunta com a resposta passada.
run_script_with_answer() {
	local resposta="$1"
	shift

	run bash -c "printf '${resposta}\n' | bash '${INIT_SCRIPT}'"
}
