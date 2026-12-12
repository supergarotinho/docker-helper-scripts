#!/usr/bin/env bats
# Testes do script init.sh

load 'helpers/test_helper'

setup() {
	mkdir -p "${LOCAL_BACKUP_DIR}"
	setup_fake_docker
	setup_fake_curl
	export_script_env
}

@test "o script cria as redes externas que faltam" {
	run bash "${INIT_SCRIPT}"

	[ "$status" -eq 0 ]
	grep -q "network create traefik_proxy" "${FAKE_DOCKER_LOG}"
	# a rede do socket-proxy é interna do compose, o script não cria ela
	! grep -q "network create socket_proxy" "${FAKE_DOCKER_LOG}"
}

@test "o script não recria redes que já existem" {
	mkdir -p "${FAKE_DOCKER_STATE}/networks/traefik_proxy"

	run bash "${INIT_SCRIPT}"

	[ "$status" -eq 0 ]
	[[ "$output" == *"rede traefik_proxy já existe"* ]]
	! grep -q "network create traefik_proxy" "${FAKE_DOCKER_LOG}"
}

@test "o script cria os volumes que faltam" {
	run bash "${INIT_SCRIPT}"

	[ "$status" -eq 0 ]
	[[ -d "${FAKE_DOCKER_STATE}/volumes/dockmon_data" ]]
	[[ -d "${FAKE_DOCKER_STATE}/volumes/ntfy_cache" ]]
	[[ -d "${FAKE_DOCKER_STATE}/volumes/ntfy_lib" ]]
}

@test "o script não recria volumes que já existem" {
	mkdir -p "${FAKE_DOCKER_STATE}/volumes/ntfy_lib"
	echo "conteudo atual" >"${FAKE_DOCKER_STATE}/volumes/ntfy_lib/arquivo.txt"

	run bash "${INIT_SCRIPT}"

	[ "$status" -eq 0 ]
	[[ "$output" == *"volume ntfy_lib já existe"* ]]
	! grep -q "volume create ntfy_lib" "${FAKE_DOCKER_LOG}"
	# o conteúdo que já existia no volume não pode ser sobrescrito
	grep -q "conteudo atual" "${FAKE_DOCKER_STATE}/volumes/ntfy_lib/arquivo.txt"
}

@test "o script restaura o backup local mais recente" {
	create_backup_archive "${LOCAL_BACKUP_DIR}/backup-2026-01-01T00-00-00.tar.gz" "antigo" "ntfy_lib"
	create_backup_archive "${LOCAL_BACKUP_DIR}/backup-2026-02-01T00-00-00.tar.gz" "novo" "ntfy_lib"

	run bash "${INIT_SCRIPT}"

	[ "$status" -eq 0 ]
	[[ "$output" == *"volume ntfy_lib restaurado"* ]]
	grep -q "novo" "${FAKE_DOCKER_STATE}/volumes/ntfy_lib/arquivo.txt"
}

@test "o script restaura o backup do dropbox quando ele é mais recente" {
	create_backup_archive "${LOCAL_BACKUP_DIR}/backup-2026-01-01T00-00-00.tar.gz" "antigo" "ntfy_lib"
	create_backup_archive "${FAKE_DROPBOX_FILE}" "do dropbox" "ntfy_lib"
	setup_dropbox_file "backup-2026-03-01T00-00-00.tar.gz"

	run bash "${INIT_SCRIPT}"

	[ "$status" -eq 0 ]
	grep -q "do dropbox" "${FAKE_DOCKER_STATE}/volumes/ntfy_lib/arquivo.txt"
}

@test "o script baixa o backup do dropbox quando não há backup local" {
	create_backup_archive "${FAKE_DROPBOX_FILE}" "do dropbox" "ntfy_lib"
	setup_dropbox_file "backup-2026-03-01T00-00-00.tar.gz"

	run bash "${INIT_SCRIPT}"

	[ "$status" -eq 0 ]
	grep -q "do dropbox" "${FAKE_DOCKER_STATE}/volumes/ntfy_lib/arquivo.txt"
}

@test "o script avisa quando não existe backup nenhum" {
	run bash "${INIT_SCRIPT}"

	[ "$status" -eq 0 ]
	[[ "$output" == *"nenhum backup disponível para restaurar"* ]]
	# mesmo sem backup o volume é criado
	[[ -d "${FAKE_DOCKER_STATE}/volumes/ntfy_lib" ]]
}

@test "o script avisa quando o backup não contém o volume" {
	create_backup_archive "${LOCAL_BACKUP_DIR}/backup-2026-02-01T00-00-00.tar.gz" "conteudo" "ntfy_lib"

	run bash "${INIT_SCRIPT}"

	[ "$status" -eq 0 ]
	[[ "$output" == *"o backup não contém o volume dockmon_data"* ]]
	grep -q "conteudo" "${FAKE_DOCKER_STATE}/volumes/ntfy_lib/arquivo.txt"
}

@test "o script avisa quando a api do dropbox falha" {
	export FAKE_DROPBOX_LIST_FAIL=1
	create_backup_archive "${LOCAL_BACKUP_DIR}/backup-2026-02-01T00-00-00.tar.gz" "local" "ntfy_lib"

	run bash "${INIT_SCRIPT}"

	[ "$status" -eq 0 ]
	[[ "$output" == *"não foi possível listar os backups do dropbox"* ]]
	# o backup local continua sendo usado
	grep -q "local" "${FAKE_DOCKER_STATE}/volumes/ntfy_lib/arquivo.txt"
}

@test "o script não procura backup quando nenhum volume novo foi criado" {
	local volume
	for volume in dockmon_data ntfy_cache ntfy_lib; do
		mkdir -p "${FAKE_DOCKER_STATE}/volumes/${volume}"
	done
	create_backup_archive "${LOCAL_BACKUP_DIR}/backup-2026-02-01T00-00-00.tar.gz" "conteudo" "ntfy_lib"

	run bash "${INIT_SCRIPT}"

	[ "$status" -eq 0 ]
	[[ "$output" == *"nada a restaurar"* ]]
	[[ "$output" != *"Restaurando o último backup"* ]]
	# a api do dropbox não é consultada quando não há o que restaurar
	[ ! -s "${FAKE_CURL_LOG}" ]
}

@test "o script pergunta quando o backup do dropbox não está disponível" {
	export INIT_ASSUME_YES=0
	export FAKE_DROPBOX_LIST_FAIL=1
	create_backup_archive "${LOCAL_BACKUP_DIR}/backup-2026-02-01T00-00-00.tar.gz" "conteudo" "ntfy_lib"

	run_script_with_answer "n"

	[ "$status" -ne 0 ]
	[[ "$output" == *"o backup do dropbox não está disponível. Quer continuar mesmo assim?"* ]]
	[[ "$output" == *"cancelado"* ]]
	# a pergunta vem antes da criação: cancelar não cria volume nenhum
	! grep -q "volume create" "${FAKE_DOCKER_LOG}"
	[ ! -d "${FAKE_DOCKER_STATE}/volumes/ntfy_lib" ]
}

@test "o script continua quando o usuário responde sim" {
	export INIT_ASSUME_YES=0
	export FAKE_DROPBOX_LIST_FAIL=1
	create_backup_archive "${LOCAL_BACKUP_DIR}/backup-2026-02-01T00-00-00.tar.gz" "conteudo" "ntfy_lib"

	run_script_with_answer "s"

	[ "$status" -eq 0 ]
	[[ "$output" == *"Quer continuar mesmo assim?"* ]]
	grep -q "conteudo" "${FAKE_DOCKER_STATE}/volumes/ntfy_lib/arquivo.txt"
}

@test "o script não pergunta quando o backup do dropbox está disponível" {
	create_backup_archive "${FAKE_DROPBOX_FILE}" "do dropbox" "ntfy_lib"
	setup_dropbox_file "backup-2026-03-01T00-00-00.tar.gz"

	run bash "${INIT_SCRIPT}"

	[ "$status" -eq 0 ]
	[[ "$output" != *"Quer continuar mesmo assim"* ]]
	grep -q "do dropbox" "${FAKE_DOCKER_STATE}/volumes/ntfy_lib/arquivo.txt"
}

@test "o script não pergunta quando o backup local é mais novo que o do dropbox" {
	export INIT_ASSUME_YES=0
	create_backup_archive "${LOCAL_BACKUP_DIR}/backup-2026-05-01T00-00-00.tar.gz" "local novo" "ntfy_lib"
	create_backup_archive "${FAKE_DROPBOX_FILE}" "do dropbox" "ntfy_lib"
	setup_dropbox_file "backup-2026-03-01T00-00-00.tar.gz"

	run bash "${INIT_SCRIPT}"

	[ "$status" -eq 0 ]
	[[ "$output" != *"Quer continuar mesmo assim"* ]]
	grep -q "local novo" "${FAKE_DOCKER_STATE}/volumes/ntfy_lib/arquivo.txt"
}

@test "o script assume sim quando o INIT_ASSUME_YES está ligado" {
	export INIT_ASSUME_YES=1
	export FAKE_DROPBOX_LIST_FAIL=1
	create_backup_archive "${LOCAL_BACKUP_DIR}/backup-2026-02-01T00-00-00.tar.gz" "conteudo" "ntfy_lib"

	run bash "${INIT_SCRIPT}"

	[ "$status" -eq 0 ]
	[[ "$output" == *"assumindo sim"* ]]
	grep -q "conteudo" "${FAKE_DOCKER_STATE}/volumes/ntfy_lib/arquivo.txt"
}

@test "o script cria os volumes depois de pegar o backup" {
	create_backup_archive "${LOCAL_BACKUP_DIR}/backup-2026-02-01T00-00-00.tar.gz" "conteudo" "ntfy_lib"

	run bash "${INIT_SCRIPT}"

	[ "$status" -eq 0 ]

	local linha_busca linha_criacao
	linha_busca="$(grep -n "curl .*list_folder" "${FAKE_CALLS_LOG}" | head -n 1 | cut -d: -f1)"
	linha_criacao="$(grep -n "docker volume create ntfy_lib" "${FAKE_CALLS_LOG}" | head -n 1 | cut -d: -f1)"

	[ -n "${linha_busca}" ]
	[ -n "${linha_criacao}" ]
	[ "${linha_criacao}" -gt "${linha_busca}" ]
}

@test "o script avisa que a pasta do dropbox não existe" {
	export FAKE_DROPBOX_LIST_STATUS=409
	create_backup_archive "${LOCAL_BACKUP_DIR}/backup-2026-02-01T00-00-00.tar.gz" "conteudo" "ntfy_lib"

	run bash "${INIT_SCRIPT}"

	[ "$status" -eq 0 ]
	[[ "$output" == *"a pasta não existe no dropbox (path/not_found)"* ]]
	# o erro do dropbox aparece inteiro, sem o "curl: (22)" genérico
	[[ "$output" != *"curl: (22)"* ]]
	# o backup local continua sendo usado
	grep -q "conteudo" "${FAKE_DOCKER_STATE}/volumes/ntfy_lib/arquivo.txt"
}

@test "o script acha o backup na raiz da app quando a pasta não existe" {
	export FAKE_DROPBOX_LIST_STATUS=409
	create_backup_archive "${FAKE_DROPBOX_FILE}" "do dropbox" "ntfy_lib"
	setup_dropbox_file "backup-2026-03-01T00-00-00.tar.gz"

	run bash "${INIT_SCRIPT}"

	[ "$status" -eq 0 ]
	[[ "$output" == *"o backup está na raiz da app do dropbox"* ]]
	grep -q "do dropbox" "${FAKE_DOCKER_STATE}/volumes/ntfy_lib/arquivo.txt"
	# o download usa o caminho da raiz da app, e não o da pasta configurada
	grep -q "curl download /backup-2026-03-01T00-00-00.tar.gz" "${FAKE_CALLS_LOG}"
}

@test "o script avisa o que existe na raiz da app quando não há backup" {
	export FAKE_DROPBOX_LIST_STATUS=409
	setup_dropbox_root "outra_pasta" "notas.txt"

	run bash "${INIT_SCRIPT}"

	[ "$status" -eq 0 ]
	[[ "$output" == *"não há backup na raiz da app do dropbox"* ]]
	[[ "$output" == *"outra_pasta"* ]]
}

@test "o script avisa quando o refresh token do dropbox é inválido" {
	export FAKE_DROPBOX_TOKEN_FAIL=1

	run bash "${INIT_SCRIPT}"

	[ "$status" -eq 0 ]
	[[ "$output" == *"o refresh token do dropbox é inválido ou foi revogado (invalid_grant)"* ]]
	[[ "$output" != *"curl: (22)"* ]]
}

@test "o script avisa quando o backup do dropbox não pode ser baixado" {
	create_backup_archive "${FAKE_DROPBOX_FILE}" "do dropbox" "ntfy_lib"
	setup_dropbox_file "backup-2026-03-01T00-00-00.tar.gz"
	export FAKE_DROPBOX_DOWNLOAD_FAIL=1

	run bash "${INIT_SCRIPT}"

	[ "$status" -eq 0 ]
	[[ "$output" == *"falha ao baixar o backup"* ]]
	[[ "$output" == *"path/not_found"* ]]
}

@test "o script falha quando não consegue criar o volume" {
	export FAKE_DOCKER_FAIL_VOLUME_CREATE="ntfy_lib"

	run bash "${INIT_SCRIPT}"

	[ "$status" -ne 0 ]
	[[ "$output" == *"não foi possível criar o volume ntfy_lib"* ]]
}

@test "o script falha quando o docker não está disponível" {
	export FAKE_DOCKER_UNAVAILABLE=1

	run bash "${INIT_SCRIPT}"

	[ "$status" -ne 0 ]
	[[ "$output" == *"docker não está disponível"* ]]
}

@test "o script usa os volumes do arquivo de configuração" {
	write_stack_config "${INIT_CONFIG_FILE}" "volume_do_config"

	run bash "${INIT_SCRIPT}"

	[ "$status" -eq 0 ]
	[[ -d "${FAKE_DOCKER_STATE}/volumes/volume_do_config" ]]
	# os volumes do arquivo padrão não são criados
	[[ ! -d "${FAKE_DOCKER_STATE}/volumes/dockmon_data" ]]
}

@test "o script usa as redes do arquivo de configuração" {
	cat >"${INIT_CONFIG_FILE}" <<'EOF'
VOLUMES=(
	volume_do_config
)

NETWORKS=(
	rede_do_config
)
EOF

	run bash "${INIT_SCRIPT}"

	[ "$status" -eq 0 ]
	grep -q "network create rede_do_config" "${FAKE_DOCKER_LOG}"
	! grep -q "network create traefik_proxy" "${FAKE_DOCKER_LOG}"
}

@test "o script procura o docker-helper.env na raiz do repo quando o INIT_CONFIG_FILE não está setado" {
	unset INIT_CONFIG_FILE
	export REPO_DIR="${BATS_TEST_TMPDIR}/repo"
	mkdir -p "${REPO_DIR}"
	write_stack_config "${REPO_DIR}/docker-helper.env" "volume_do_repo"

	run bash "${INIT_SCRIPT}"

	[ "$status" -eq 0 ]
	[[ -d "${FAKE_DOCKER_STATE}/volumes/volume_do_repo" ]]
}

@test "o script falha quando o arquivo de configuração não existe" {
	export INIT_CONFIG_FILE="${BATS_TEST_TMPDIR}/nao-existe.env"

	run bash "${INIT_SCRIPT}"

	[ "$status" -ne 0 ]
	[[ "$output" == *"arquivo de configuração não encontrado"* ]]
}

@test "o script falha quando não existe nenhum arquivo de configuração" {
	unset INIT_CONFIG_FILE
	export REPO_DIR="${BATS_TEST_TMPDIR}/repo-vazio"
	mkdir -p "${REPO_DIR}"

	run bash "${INIT_SCRIPT}"

	[ "$status" -ne 0 ]
	[[ "$output" == *"arquivo de configuração não encontrado"* ]]
}

@test "o script falha quando o arquivo de configuração não define o VOLUMES" {
	printf 'OUTRO_ARRAY=(a)
' >"${INIT_CONFIG_FILE}"

	run bash "${INIT_SCRIPT}"

	[ "$status" -ne 0 ]
	[[ "$output" == *"precisa definir o array VOLUMES"* ]]
}

@test "o script falha quando o arquivo de configuração não define o NETWORKS" {
	printf 'VOLUMES=(
	volume
)
' >"${INIT_CONFIG_FILE}"

	run bash "${INIT_SCRIPT}"

	[ "$status" -ne 0 ]
	[[ "$output" == *"precisa definir o array NETWORKS"* ]]
}

@test "o script falha quando o VOLUMES do arquivo de configuração não é um array" {
	printf 'VOLUMES=volume
NETWORKS=(rede)
' >"${INIT_CONFIG_FILE}"

	run bash "${INIT_SCRIPT}"

	[ "$status" -ne 0 ]
	[[ "$output" == *"precisa definir o array VOLUMES"* ]]
}

@test "o script falha quando o arquivo de configuração não pode ser carregado" {
	printf 'VOLUMES=(
' >"${INIT_CONFIG_FILE}"

	run bash "${INIT_SCRIPT}"

	[ "$status" -ne 0 ]
	[[ "$output" == *"não foi possível carregar o arquivo de configuração"* ]]
}

@test "o script não baixa a imagem quando o digest local é o mesmo do remoto" {
	export STACK_IMAGES=(supergarotinho/redmine_4_1_1:latest)
	write_stack_config_with_images "${INIT_CONFIG_FILE}"
	export FAKE_DOCKER_REPO_DIGESTS="supergarotinho/redmine_4_1_1@sha256:igual"
	export FAKE_REMOTE_DIGEST="sha256:igual"

	run bash "${INIT_SCRIPT}"

	[ "$status" -eq 0 ]
	[[ "$output" == *"já está atualizada"* ]]
	! grep -q "pull supergarotinho/redmine_4_1_1:latest" "${FAKE_DOCKER_LOG}"
}

@test "o script baixa a imagem quando o digest do registro é diferente do local" {
	export STACK_IMAGES=(supergarotinho/redmine_4_1_1:latest)
	write_stack_config_with_images "${INIT_CONFIG_FILE}"
	export FAKE_DOCKER_REPO_DIGESTS="supergarotinho/redmine_4_1_1@sha256:antigo"
	export FAKE_REMOTE_DIGEST="sha256:novo"

	run bash "${INIT_SCRIPT}"

	[ "$status" -eq 0 ]
	grep -q "pull supergarotinho/redmine_4_1_1:latest" "${FAKE_DOCKER_LOG}"
}

@test "o script baixa a imagem quando ela não está na máquina" {
	export STACK_IMAGES=(supergarotinho/redmine_4_1_1:latest)
	write_stack_config_with_images "${INIT_CONFIG_FILE}"
	export FAKE_DOCKER_IMAGE_EXISTS=0
	export FAKE_REMOTE_DIGEST="sha256:novo"

	run bash "${INIT_SCRIPT}"

	[ "$status" -eq 0 ]
	grep -q "pull supergarotinho/redmine_4_1_1:latest" "${FAKE_DOCKER_LOG}"
}

@test "o script avisa quando não foi possível ler o digest no registro" {
	export STACK_IMAGES=(supergarotinho/redmine_4_1_1:latest)
	write_stack_config_with_images "${INIT_CONFIG_FILE}"
	export FAKE_REMOTE_DIGEST_FAIL=1

	run bash "${INIT_SCRIPT}"

	[ "$status" -eq 0 ]
	[[ "$output" == *"não foi possível ler o digest"* ]]
	! grep -q "pull " "${FAKE_DOCKER_LOG}"
}

@test "o script avisa quando a imagem não pôde ser baixada" {
	export STACK_IMAGES=(supergarotinho/redmine_4_1_1:latest)
	write_stack_config_with_images "${INIT_CONFIG_FILE}"
	export FAKE_REMOTE_DIGEST="sha256:novo"
	export FAKE_DOCKER_FAIL_PULL=1

	run bash "${INIT_SCRIPT}"

	[ "$status" -eq 0 ]
	[[ "$output" == *"ficou desatualizada"* ]]
}

@test "o script usa as imagens do arquivo de configuração" {
	export STACK_IMAGES=(supergarotinho/redmine_4_1_1:latest outra/imagem:1.0)
	write_stack_config_with_images "${INIT_CONFIG_FILE}"
	export FAKE_REMOTE_DIGEST="sha256:novo"

	run bash "${INIT_SCRIPT}"

	[ "$status" -eq 0 ]
	grep -q "pull supergarotinho/redmine_4_1_1:latest" "${FAKE_DOCKER_LOG}"
	grep -q "pull outra/imagem:1.0" "${FAKE_DOCKER_LOG}"
}

@test "o script funciona com um stack que não define o IMAGES_TO_UPDATE" {
	# O write_stack_config da suíte não define o array.
	run bash "${INIT_SCRIPT}"

	[ "$status" -eq 0 ]
	! grep -q "pull " "${FAKE_DOCKER_LOG}"
}

@test "o script falha quando o IMAGES_TO_UPDATE não é um array" {
	printf 'VOLUMES=(
	volume
)

NETWORKS=(
	rede
)

IMAGES_TO_UPDATE=imagem
' >"${INIT_CONFIG_FILE}"

	run bash "${INIT_SCRIPT}"

	[ "$status" -ne 0 ]
	[[ "$output" == *"precisa definir o array IMAGES_TO_UPDATE"* ]]
}
