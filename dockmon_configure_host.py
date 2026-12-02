#!/usr/bin/env python3
"""Aponta o host local do DockMon para o socket-proxy somente-leitura.

Por que isso e necessario
--------------------------
O DockMon guarda o endereco de cada daemon Docker monitorado no proprio banco
(`docker_hosts.url`) e o backend **nao** le a variavel de ambiente
`DOCKER_HOST` - somente o agente opcional (Go) le. O host "Local Docker" foi
criado quando o container ainda montava `/var/run/docker.sock`, entao depois da
migracao para o socket-proxy a linha continua apontando para um socket que nao
existe dentro do container. Resultado: todo `containers.list()` falha, o host e
marcado como offline e o DockMon fica em loop:

    Attempting to reconnect to offline host Local Docker (attempt N)

Este script converge a linha para o endereco do socket-proxy. Ele e idempotente
e seguro para rodar em todo `docker compose up`.

Regras de convergencia
----------------------
1. host apontando para `unix://`   -> socket local que nao existe no container
2. host ja apontando para o proxy  -> nada a fazer
3. nenhum host configurado         -> cria o host "Local Docker"

Hosts apontando para outros enderecos (monitores remotos, por exemplo) nunca
sao tocados, e o host local nao e recriado se o operador o removeu de proposito.

O script nunca derruba o stack: qualquer erro e reportado como aviso e o
container de configuracao termina sempre com codigo 0.

Variaveis de ambiente
---------------------
DOCKMON_PROXY_URL   endereco do socket-proxy (padrao: tcp://socket-proxy:2375)
DOCKMON_HOST_NAME   nome do host local     (padrao: Local Docker)
DATABASE_PATH       banco do DockMon       (padrao: /app/data/dockmon.db)
DOCKMON_DB_TIMEOUT  espera por lock do sqlite em segundos (padrao: 30)
"""

import os
import sqlite3
import sys
import urllib.error
import urllib.request
import uuid
from datetime import datetime, timezone

DB_PATH = os.environ.get("DATABASE_PATH", "/app/data/dockmon.db")
PROXY_URL = os.environ.get("DOCKMON_PROXY_URL", "tcp://socket-proxy:2375")
HOST_NAME = os.environ.get("DOCKMON_HOST_NAME", "Local Docker")
DB_TIMEOUT = int(os.environ.get("DOCKMON_DB_TIMEOUT", "30"))

# Hosts locais apontam por socket unix. Como o container do DockMon nao monta
# mais o socket do host, qualquer URL `unix://` e uma configuracao obsoleta.
STALE_URL_PREFIX = "unix://"


def log(message):
    print(f"[dockmon-config] {message}", flush=True)


def warn(message):
    print(f"[dockmon-config] WARNING: {message}", flush=True)


def error(message):
    print(f"[dockmon-config] ERROR: {message}", file=sys.stderr, flush=True)


def table_columns(conn, table):
    """Colunas existentes de uma tabela (vazio se a tabela nao existir)."""
    try:
        rows = conn.execute(f"PRAGMA table_info({table})").fetchall()
    except sqlite3.Error:
        return []
    return [row[1] for row in rows]


def sql_timestamp():
    """
    Timestamp no formato que o SQLAlchemy (usado pelo DockMon) espera ao ler
    colunas DateTime de SQLite: `YYYY-MM-DD HH:MM:SS.ffffff`.
    """
    return datetime.now(timezone.utc).strftime("%Y-%m-%d %H:%M:%S.%f")


def build_row(columns, values):
    """Monta o trecho `SET`/`INSERT` usando apenas as colunas existentes."""
    usable = {key: value for key, value in values.items() if key in columns}
    return usable


def configure_host(conn):
    """Aplica a convergencia do host local. Retorna uma mensagem de resumo."""
    columns = table_columns(conn, "docker_hosts")
    if not columns:
        warn("tabela 'docker_hosts' nao encontrada - o DockMon ainda nao criou o schema")
        return "nenhuma alteracao (schema ausente)", False

    rows = conn.execute("SELECT id, name, url FROM docker_hosts").fetchall()
    hosts = [{"id": row[0], "name": row[1], "url": row[2]} for row in rows]

    already_configured = next((h for h in hosts if h["url"] == PROXY_URL), None)
    stale = next((h for h in hosts if (h["url"] or "").startswith(STALE_URL_PREFIX)), None)

    if already_configured:
        log(f"host '{already_configured['name']}' ja aponta para {PROXY_URL} - nada a fazer")
        return f"host '{already_configured['name']}' ja configurado", True

    if stale:
        values = build_row(columns, {
            "url": PROXY_URL,
            "connection_type": "remote",
            "security_status": "insecure",
            "updated_at": sql_timestamp(),
        })
        assignments = ", ".join(f"{key} = ?" for key in values)
        conn.execute(
            f"UPDATE docker_hosts SET {assignments} WHERE id = ?",
            (*values.values(), stale["id"]),
        )
        conn.commit()
        log(f"host '{stale['name']}' atualizado: {stale['url']} -> {PROXY_URL}")
        return f"host '{stale['name']}' atualizado para {PROXY_URL}", True

    if hosts:
        # Ha apenas hosts remotos: o local nao e recriado para nao contrariar
        # uma remocao feita de proposito pelo operador.
        log("nenhum host local encontrado - o host local nao sera criado")
        return "nenhum host local encontrado", False

    values = build_row(columns, {
        "id": str(uuid.uuid4()),
        "name": HOST_NAME,
        "url": PROXY_URL,
        "tls_cert": None,
        "tls_key": None,
        "tls_ca": None,
        "security_status": "insecure",
        "is_active": 1,
        "connection_type": "remote",
        "is_podman": 0,
        "created_at": sql_timestamp(),
        "updated_at": sql_timestamp(),
    })
    names = ", ".join(values)
    placeholders = ", ".join("?" for _ in values)
    conn.execute(
        f"INSERT INTO docker_hosts ({names}) VALUES ({placeholders})",
        tuple(values.values()),
    )
    conn.commit()
    log(f"host '{HOST_NAME}' criado com o endereco {PROXY_URL}")
    return f"host '{HOST_NAME}' criado", True


def mark_first_run_complete(conn):
    """
    Marca a configuracao inicial como concluida para o DockMon nao tentar
    auto-detectar um socket local (que nao existe dentro do container).
    """
    columns = table_columns(conn, "global_settings")
    if "first_run_complete" not in columns:
        return
    conn.execute("UPDATE global_settings SET first_run_complete = 1")
    conn.commit()
    log("primeira execucao marcada como concluida")


def check_proxy():
    """Testa o socket-proxy com GET /_ping (permitido pelo proxy somente-leitura)."""
    url = PROXY_URL.replace("tcp://", "http://", 1)
    ping_url = f"{url.rstrip('/')}/_ping"
    try:
        with urllib.request.urlopen(ping_url, timeout=10) as response:
            body = response.read().decode("utf-8", "replace").strip()
            log(f"socket-proxy respondeu em {ping_url}: {body}")
            return True
    except urllib.error.HTTPError as exc:
        warn(f"socket-proxy respondeu {exc.code} em {ping_url}: {exc.reason}")
    except Exception as exc:
        warn(f"nao foi possivel falar com o socket-proxy em {ping_url}: {exc}")
    return False


def main():
    log(f"configurando o host local do DockMon para {PROXY_URL}")

    if not os.path.exists(DB_PATH):
        error(f"banco do DockMon nao encontrado em {DB_PATH}")
        return 0

    try:
        conn = sqlite3.connect(DB_PATH, timeout=DB_TIMEOUT)
    except sqlite3.Error as exc:
        error(f"nao foi possivel abrir o banco {DB_PATH}: {exc}")
        return 0

    try:
        conn.execute("PRAGMA busy_timeout = %d" % (DB_TIMEOUT * 1000))
        summary, configured = configure_host(conn)
        if configured:
            mark_first_run_complete(conn)
    except sqlite3.Error as exc:
        error(f"erro ao configurar o host local: {exc}")
        return 0
    finally:
        conn.close()

    log(f"resumo: {summary}")

    if not check_proxy():
        warn("o host vai ficar offline ate o socket-proxy estar acessivel")

    return 0


if __name__ == "__main__":
    sys.exit(main())
