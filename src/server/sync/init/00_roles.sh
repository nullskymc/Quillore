#!/bin/sh
set -eu

psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" \
  --set=auth_pass="$POSTGRES_PASSWORD" <<'EOSQL'
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'quillore_anon') THEN
        CREATE ROLE quillore_anon NOLOGIN;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'quillore_api') THEN
        CREATE ROLE quillore_api NOLOGIN;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'quillore_authenticator') THEN
        CREATE ROLE quillore_authenticator NOINHERIT LOGIN;
    END IF;
END
$$;

ALTER ROLE quillore_authenticator WITH PASSWORD :'auth_pass';
ALTER ROLE quillore_api SET statement_timeout = '15s';
GRANT quillore_anon TO quillore_authenticator;
GRANT quillore_api TO quillore_authenticator;
EOSQL
