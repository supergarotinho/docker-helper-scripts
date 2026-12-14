#!/bin/sh
# Gera o dump de todos os bancos do container mysql.
#
# O script é montado no container (read-only) e é o que a label
# "docker-volume-backup.archive-pre" executa antes de arquivar o volume.
#
# O dump precisa de credencial e ela não pode aparecer na linha de comando:
# o mysqldump lê o arquivo /root/.my.cnf, que o script cria antes do dump e
# apaga depois (o trap roda mesmo quando o dump falha).
#
# A senha vem do ambiente do container (MYSQL_ROOT_PASSWORD): ela não
# aparece no compose nem no comando do dump.

set -eu

# Apaga o arquivo de credenciais quando o script acaba, com sucesso ou erro.
trap 'rm -f /root/.my.cnf' EXIT

cat > /root/.my.cnf <<EOF
[mysqldump]
user=root
password=${MYSQL_ROOT_PASSWORD}
EOF

mysqldump --all-databases > /tmp/backup/dump.sql
