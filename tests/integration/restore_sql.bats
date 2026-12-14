#!/usr/bin/env bats
# Teste de integração do init.sh: a restauração dos volumes de mysql e
# postgres a partir dos arquivos .sql guardados no volume de backup.
#
# O teste precisa de docker (com o docker compose) e das imagens do stack.
# Ele não faz parte da suíte unitária: rode com "mise run test:integration".

load 'helpers/integration_helper'

setup_file() {
	if ! command -v docker >/dev/null 2>&1; then
		skip "docker não está disponível"
	fi

	if ! docker compose version >/dev/null 2>&1; then
		skip "o docker compose não está disponível"
	fi

	prepare_integration_env
	create_integration_volumes
}

teardown_file() {
	remove_integration_stack
}

@test "o init.sh restaura os volumes de mysql e postgres a partir dos arquivos .sql" {
	# Sobe o stack do fixture.
	run docker compose --file "${COMPOSE_FILE}" up --detach
	[ "$status" -eq 0 ]

	# Espera os cinco bancos ficarem prontos.
	wait_for_mysql mysql_bruto
	wait_for_mysql mysql_dump
	wait_for_mysql mysql_dump_5_7
	wait_for_postgres postgres_bruto
	wait_for_postgres postgres_dump

	# Grava os dados nos bancos de teste.
	run docker compose --file "${COMPOSE_FILE}" exec -T -e MYSQL_PWD="${MYSQL_PASSWORD}" mysql_bruto \
		mysql -uroot -e "CREATE DATABASE teste; CREATE TABLE teste.dados (valor INT); INSERT INTO teste.dados VALUES (${TEST_VALUE});"
	[ "$status" -eq 0 ]

	run docker compose --file "${COMPOSE_FILE}" exec -T -e MYSQL_PWD="${MYSQL_PASSWORD}" mysql_dump \
		mysql -uroot -e "CREATE DATABASE teste; CREATE TABLE teste.dados (valor INT); INSERT INTO teste.dados VALUES (${TEST_VALUE});"
	[ "$status" -eq 0 ]

	# O mysql 5.7 é um container a parte: o dump dele também traz o schema
	# mysql (com o usuário e os grants), que o restore precisa recriar.
	run docker compose --file "${COMPOSE_FILE}" exec -T -e MYSQL_PWD="${MYSQL_PASSWORD}" mysql_dump_5_7 \
		mysql -uroot -e "CREATE DATABASE teste; CREATE TABLE teste.dados (valor INT); INSERT INTO teste.dados VALUES (${TEST_VALUE});"
	[ "$status" -eq 0 ]

	run docker compose --file "${COMPOSE_FILE}" exec -T postgres_bruto \
		psql -U postgres -d postgres -c "CREATE TABLE dados (valor INT); INSERT INTO dados VALUES (${TEST_VALUE});"
	[ "$status" -eq 0 ]

	run docker compose --file "${COMPOSE_FILE}" exec -T postgres_dump \
		psql -U postgres -d postgres -c "CREATE TABLE dados (valor INT); INSERT INTO dados VALUES (${TEST_VALUE});"
	[ "$status" -eq 0 ]

	# Roda o backup.
	run docker compose --file "${COMPOSE_FILE}" exec -T backup backup
	[ "$status" -eq 0 ]

	# O script do dump apaga o arquivo de credenciais no final: ele não
	# fica no container depois do backup.
	run docker compose --file "${COMPOSE_FILE}" exec -T mysql_dump sh -c '[ ! -f /root/.my.cnf ]'
	[ "$status" -eq 0 ]

	run docker compose --file "${COMPOSE_FILE}" exec -T mysql_dump_5_7 sh -c '[ ! -f /root/.my.cnf ]'
	[ "$status" -eq 0 ]

	# O backup local gravou o arquivo do backup.
	#
	# O "ls" lista a pasta e procura o arquivo: se o arquivo não existir,
	# a saída do comando mostra o que tem na pasta.
	run ls -la "${BACKUP_DIR}" "${BACKUP_DIR}"/backup-*.tar.gz
	[ "$status" -eq 0 ]

	# A senha dos bancos não pode aparecer no log do compose.
	run docker compose --file "${COMPOSE_FILE}" logs
	[ "$status" -eq 0 ]
	[[ "$output" != *"${MYSQL_PASSWORD}"* ]]
	[[ "$output" != *"${POSTGRES_PASSWORD}"* ]]

	# Apaga os containers e os volumes: é o estado de uma máquina nova.
	remove_integration_stack

	# O init.sh restaura os volumes.
	write_integration_config

	run env \
		INIT_CONFIG_FILE="${STACK_CONFIG}" \
		REPO_DIR="${INTEGRATION_DIR}" \
		LOCAL_BACKUP_DIR="${BACKUP_DIR}" \
		DROPBOX_APP_KEY= \
		DROPBOX_APP_SECRET= \
		DROPBOX_REFRESH_TOKEN= \
		INIT_ASSUME_YES=1 \
		bash "${INIT_SCRIPT}"

	[ "$status" -eq 0 ]
	[[ "$output" == *"volume ${VOLUME_MYSQL_DUMP} restaurado a partir do dump .sql"* ]]
	[[ "$output" == *"volume ${VOLUME_MYSQL_DUMP_5_7} restaurado a partir do dump .sql"* ]]
	[[ "$output" == *"volume ${VOLUME_POSTGRES_DUMP} restaurado a partir do dump .sql"* ]]
	[[ "$output" == *"volume ${VOLUME_MYSQL_BRUTO} restaurado"* ]]
	[[ "$output" == *"volume ${VOLUME_POSTGRES_BRUTO} restaurado"* ]]

	# Sobe os bancos de novo para conferir os dados.
	run docker compose --file "${COMPOSE_FILE}" up --detach \
		mysql_bruto mysql_dump mysql_dump_5_7 postgres_bruto postgres_dump
	[ "$status" -eq 0 ]

	wait_for_mysql mysql_bruto
	wait_for_mysql mysql_dump
	wait_for_mysql mysql_dump_5_7
	wait_for_postgres postgres_bruto
	wait_for_postgres postgres_dump

	# Os dados dos cinco bancos voltaram.
	run docker compose --file "${COMPOSE_FILE}" exec -T -e MYSQL_PWD="${MYSQL_PASSWORD}" mysql_bruto \
		mysql -uroot -N -e "SELECT valor FROM teste.dados"
	[ "$status" -eq 0 ]
	[[ "$output" == *"${TEST_VALUE}"* ]]

	run docker compose --file "${COMPOSE_FILE}" exec -T -e MYSQL_PWD="${MYSQL_PASSWORD}" mysql_dump \
		mysql -uroot -N -e "SELECT valor FROM teste.dados"
	[ "$status" -eq 0 ]
	[[ "$output" == *"${TEST_VALUE}"* ]]

	run docker compose --file "${COMPOSE_FILE}" exec -T -e MYSQL_PWD="${MYSQL_PASSWORD}" mysql_dump_5_7 \
		mysql -uroot -N -e "SELECT valor FROM teste.dados"
	[ "$status" -eq 0 ]
	[[ "$output" == *"${TEST_VALUE}"* ]]

	# O dump do 5.7 traz o schema mysql: o banco e o usuário do container
	# precisam estar de pé depois do restore.
	run docker compose --file "${COMPOSE_FILE}" exec -T -e MYSQL_PWD="${MYSQL_PASSWORD}" mysql_dump_5_7 \
		mysql -uroot -N -e "SELECT SCHEMA_NAME FROM INFORMATION_SCHEMA.SCHEMATA WHERE SCHEMA_NAME = 'db_name'"
	[ "$status" -eq 0 ]
	[[ "$output" == *"db_name"* ]]

	run docker compose --file "${COMPOSE_FILE}" exec -T -e MYSQL_PWD="${MYSQL_PASSWORD}" mysql_dump_5_7 \
		mysql -uroot -N -e "SELECT User FROM mysql.user WHERE User = 'username'"
	[ "$status" -eq 0 ]
	[[ "$output" == *"username"* ]]

	run docker compose --file "${COMPOSE_FILE}" exec -T postgres_bruto \
		psql -U postgres -d postgres -At -c "SELECT valor FROM dados"
	[ "$status" -eq 0 ]
	[[ "$output" == *"${TEST_VALUE}"* ]]

	run docker compose --file "${COMPOSE_FILE}" exec -T postgres_dump \
		psql -U postgres -d postgres -At -c "SELECT valor FROM dados"
	[ "$status" -eq 0 ]
	[[ "$output" == *"${TEST_VALUE}"* ]]

	# O volume de backup é criado mesmo quando o volume de dados já existe
	# (e nesse caso não há restore).
	docker volume rm --force "${VOLUME_MYSQL_DUMP_BACKUP}" >/dev/null 2>&1 || true

	run env \
		INIT_CONFIG_FILE="${STACK_CONFIG}" \
		REPO_DIR="${INTEGRATION_DIR}" \
		LOCAL_BACKUP_DIR="${BACKUP_DIR}" \
		DROPBOX_APP_KEY= \
		DROPBOX_APP_SECRET= \
		DROPBOX_REFRESH_TOKEN= \
		INIT_ASSUME_YES=1 \
		bash "${INIT_SCRIPT}"

	[ "$status" -eq 0 ]
	[[ "$output" == *"volume ${VOLUME_MYSQL_DUMP_BACKUP} criado"* ]]
	# o volume de dados já existia: não há restore
	[[ "$output" != *"restaurado a partir do dump .sql"* ]]
}
