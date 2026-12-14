#!/usr/bin/env bash
# Gera o dump de todos os bancos de um container mysql.

# Uso:
#
#   dump_mysql.sh [arquivo_de_saida]
#
# O script roda dentro do container do banco: ele usa o mysqldump e o
# cliente mysql da propria imagem. O dump vai para o arquivo de saida (o
# padrao e /tmp/backup/dump.sql, que e o ponto de montagem do volume de
# backup do docker-volume-backup).
#
# A senha vem do ambiente do container (MYSQL_ROOT_PASSWORD). O mysqldump
# nao aceita a senha na linha de comando sem expor ela no ps do container,
# entao o script escreve um arquivo de opcoes (/root/.my.cnf) e o apaga no
# final (o trap roda mesmo quando o dump falha).
#
# Uso com o docker-volume-backup: monte o script no container do banco
# (read-only) e aponte a label para ele.
#
#   services:
#     db:
#       image: mysql:8.4
#       environment:
#         MYSQL_ROOT_PASSWORD: a-senha
#       volumes:
#         - db_data:/var/lib/mysql
#         - db_backup:/tmp/backup
#         - ./dump_mysql.sh:/usr/local/bin/dump_mysql.sh:ro
#       labels:
#         - "docker-volume-backup.archive-pre=/usr/local/bin/dump_mysql.sh"

set -eufo pipefail

SAIDA="${1:-/tmp/backup/dump.sql}"

# Apaga o arquivo de credenciais quando o script acaba, com sucesso ou erro.
trap 'rm -f /root/.my.cnf' EXIT

cat > /root/.my.cnf <<EOF
[mysqldump]
user=root
password=${MYSQL_ROOT_PASSWORD}
EOF

mysqldump --all-databases > "${SAIDA}"
