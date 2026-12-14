#!/usr/bin/env bash
# Helpers do teste de integração do init.sh.
#
# O teste sobe o stack do fixture (cinco bancos e um container de backup),
# grava dados nos bancos, faz o backup, apaga os containers e os volumes e
# roda o init.sh para conferir que os dados voltam.
#
# As variáveis daqui são consumidas pelo arquivo .bats, que o shellcheck não
# lê, por isso o SC2034 (variável seemingly unused) é desligado no arquivo.
# shellcheck disable=SC2034

# O script que está sendo testado.
INIT_SCRIPT="${BATS_TEST_DIRNAME}/../../init.sh"

# Pasta de trabalho do teste: o compose, os backups e o arquivo de
# configuração do stack moram aqui.
#
# A pasta é a do run do bats (e não a do teste): o BATS_TEST_TMPDIR só
# existe dentro do teste e o helper é carregado antes dele.
INTEGRATION_DIR="${INTEGRATION_DIR:-${BATS_RUN_TMPDIR:-/tmp}/integration}"
export INTEGRATION_DIR
COMPOSE_FILE="${INTEGRATION_DIR}/docker-compose.yml"
BACKUP_DIR="${INTEGRATION_DIR}/backups"
STACK_CONFIG="${INTEGRATION_DIR}/docker-helper.env"

# Identificador do run do bats. Ele entra no prefixo dos volumes, para
# dois testes (de machines diferentes) não usarem os mesmos volumes.
RUN_ID="${BATS_RUN_TMPDIR:-/tmp}"
RUN_ID="${RUN_ID##*/}"

# Prefixo dos volumes externos do teste. Ele existe para o teste não
# colidir com outro stack da máquina.
DHS_IT_PREFIX="${DHS_IT_PREFIX:-dhs_it_${RUN_ID}}"
export DHS_IT_PREFIX

# Nomes dos volumes externos do stack.
VOLUME_MYSQL_BRUTO="${DHS_IT_PREFIX}_mysql_bruto"
VOLUME_MYSQL_DUMP="${DHS_IT_PREFIX}_mysql_dump"
VOLUME_MYSQL_DUMP_BACKUP="${DHS_IT_PREFIX}_mysql_dump_backup"
VOLUME_MYSQL_DUMP_5_7="${DHS_IT_PREFIX}_mysql_dump_5_7"
VOLUME_MYSQL_DUMP_5_7_BACKUP="${DHS_IT_PREFIX}_mysql_dump_5_7_backup"
VOLUME_POSTGRES_BRUTO="${DHS_IT_PREFIX}_postgres_bruto"
VOLUME_POSTGRES_DUMP="${DHS_IT_PREFIX}_postgres_dump"
VOLUME_POSTGRES_DUMP_BACKUP="${DHS_IT_PREFIX}_postgres_dump_backup"

# Senhas dos bancos do teste. Elas não podem aparecer no log do compose.
MYSQL_PASSWORD="mysql-raiz"
POSTGRES_PASSWORD="postgres-senha"

# O valor gravado nos bancos (e conferido depois do restore).
TEST_VALUE="42"

# Prepara a pasta de trabalho: copia o compose do fixture e o script do
# dump, cria a pasta dos backups e exporta o prefixo que o compose usa nos
# volumes.
prepare_integration_env() {
	mkdir -p "${INTEGRATION_DIR}" "${BACKUP_DIR}"
	cp "${BATS_TEST_DIRNAME}/fixtures/docker-compose.yml" "${COMPOSE_FILE}"
	cp "${BATS_TEST_DIRNAME}/../../dump_mysql.sh" "${INTEGRATION_DIR}/dump_mysql.sh"
	chmod +x "${INTEGRATION_DIR}/dump_mysql.sh"
}

# Cria os volumes externos do stack. O init.sh também os cria, mas o
# compose precisa deles para conseguir subir o stack do fixture.
create_integration_volumes() {
	local volume

	for volume in \
		"${VOLUME_MYSQL_BRUTO}" \
		"${VOLUME_MYSQL_DUMP}" \
		"${VOLUME_MYSQL_DUMP_BACKUP}" \
		"${VOLUME_MYSQL_DUMP_5_7}" \
		"${VOLUME_MYSQL_DUMP_5_7_BACKUP}" \
		"${VOLUME_POSTGRES_BRUTO}" \
		"${VOLUME_POSTGRES_DUMP}" \
		"${VOLUME_POSTGRES_DUMP_BACKUP}"; do
		docker volume create "${volume}" >/dev/null
	done
}

# Apaga os containers e os volumes do stack: é o estado de uma máquina
# nova, que é o que o init.sh precisa restaurar.
remove_integration_stack() {
	local volume

	docker compose --file "${COMPOSE_FILE}" down --remove-orphans >/dev/null 2>&1 || true

	for volume in \
		"${VOLUME_MYSQL_BRUTO}" \
		"${VOLUME_MYSQL_DUMP}" \
		"${VOLUME_MYSQL_DUMP_BACKUP}" \
		"${VOLUME_MYSQL_DUMP_5_7}" \
		"${VOLUME_MYSQL_DUMP_5_7_BACKUP}" \
		"${VOLUME_POSTGRES_BRUTO}" \
		"${VOLUME_POSTGRES_DUMP}" \
		"${VOLUME_POSTGRES_DUMP_BACKUP}"; do
		docker volume rm --force "${volume}" >/dev/null 2>&1 || true
	done
}

# Espera o mysql do serviço ficar pronto para aceitar conexão.
wait_for_mysql() {
	local servico="$1"
	local tentativas=0

	while [[ ${tentativas} -lt 90 ]]; do
		if docker compose --file "${COMPOSE_FILE}" exec -T -e MYSQL_PWD="${MYSQL_PASSWORD}" "${servico}" \
			mysql -uroot -e "SELECT 1" >/dev/null 2>&1; then
			return 0
		fi

		tentativas=$(( tentativas + 1 ))
		sleep 2
	done

	return 1
}

# Espera o postgres do serviço ficar pronto para aceitar conexão.
wait_for_postgres() {
	local servico="$1"
	local tentativas=0

	while [[ ${tentativas} -lt 90 ]]; do
		if docker compose --file "${COMPOSE_FILE}" exec -T "${servico}" \
			psql -U postgres -d postgres -c "SELECT 1" >/dev/null 2>&1; then
			return 0
		fi

		tentativas=$(( tentativas + 1 ))
		sleep 2
	done

	return 1
}

# Escreve o arquivo de configuração do stack (o docker-helper.env que o
# init.sh lê).
#
# Os bancos que são copiados pelo backup (o volume de dados e tudo) são
# restaurados do backup; os que só têm o dump (o volume de backup) são
# restaurados a partir do arquivo .sql.
write_integration_config() {
	cat >"${STACK_CONFIG}" <<EOF
VOLUMES_TO_CREATE=(
)

VOLUMES_TO_CREATE_AND_RESTORE=(
	${VOLUME_MYSQL_BRUTO}
	${VOLUME_POSTGRES_BRUTO}
	${VOLUME_MYSQL_DUMP}@mysql_dump@${VOLUME_MYSQL_DUMP_BACKUP}@mysql
	${VOLUME_MYSQL_DUMP_5_7}@mysql_dump_5_7@${VOLUME_MYSQL_DUMP_5_7_BACKUP}@mysql
	${VOLUME_POSTGRES_DUMP}@postgres_dump@${VOLUME_POSTGRES_DUMP_BACKUP}@postgres
)

NETWORKS=(
)

DOCKER_COMPOSE_FILE="docker-compose.yml"
EOF
}
