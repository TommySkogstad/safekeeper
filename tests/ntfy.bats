#!/usr/bin/env bats
#
# Tester for proaktiv ntfy-varsling ved backup-feil i backup-entrypoint.sh.
# Verifiserer at wget kalles med korrekt URL naar NTFY_URL er satt,
# og at ingen varsling sendes naar NTFY_URL er tom.

load 'helpers/common'

setup() {
    setup_stubs
    BACKUP_DIR="$(mktemp -d)"
    BACKUP_SUCCESS_FILE="$(mktemp -u)"
    WGET_CALL_LOG="$(mktemp)"
    export BACKUP_DIR BACKUP_SUCCESS_FILE WGET_CALL_LOG

    export PROJECT_NAME=testprosjekt
    export DB_PASSWORD=hemmelig
    export BACKUP_ENCRYPTION_KEY=testnokkel123
    unset HETZNER_HOST HETZNER_USER FILES_DIR
    unset STUB_WGET_FAIL
}

teardown() {
    rm -rf "$BACKUP_DIR"
    rm -f "$BACKUP_SUCCESS_FILE"
    rm -f "$WGET_CALL_LOG"
}

@test "backup-feil med NTFY_URL satt sender wget-kall til ntfy-URL" {
    export NTFY_URL="http://ntfy.test/safekeeper"
    export STUB_PGISREADY_FAIL=always
    export DB_WAIT_TIMEOUT=4

    run bash "$SAFEKEEPER_ROOT/backup-entrypoint.sh" backup
    [ "$status" -ne 0 ]

    [ -s "$WGET_CALL_LOG" ]
    [[ "$(cat "$WGET_CALL_LOG")" == *"http://ntfy.test/safekeeper"* ]]
}

@test "backup-feil uten NTFY_URL sender ingen wget-varsling" {
    unset NTFY_URL
    export STUB_PGISREADY_FAIL=always
    export DB_WAIT_TIMEOUT=4

    run bash "$SAFEKEEPER_ROOT/backup-entrypoint.sh" backup
    [ "$status" -ne 0 ]

    [ ! -s "$WGET_CALL_LOG" ]
}

@test "backup-feil med NTFY_URL tom streng sender ingen wget-varsling" {
    export NTFY_URL=""
    export STUB_PGISREADY_FAIL=always
    export DB_WAIT_TIMEOUT=4

    run bash "$SAFEKEEPER_ROOT/backup-entrypoint.sh" backup
    [ "$status" -ne 0 ]

    [ ! -s "$WGET_CALL_LOG" ]
}

@test "ntfy-varsling inkluderer PROJECT_NAME i Title-header" {
    export NTFY_URL="http://ntfy.test/safekeeper"
    export STUB_PGISREADY_FAIL=always
    export DB_WAIT_TIMEOUT=4

    run bash "$SAFEKEEPER_ROOT/backup-entrypoint.sh" backup
    [ "$status" -ne 0 ]

    [[ "$(cat "$WGET_CALL_LOG")" == *"testprosjekt"* ]]
}

@test "wget-feil i notify_ntfy logger ADVARSEL og stopper ikke backup-exit (STUB_WGET_FAIL=1)" {
    export NTFY_URL="http://ntfy.test/safekeeper"
    export STUB_WGET_FAIL=1
    export STUB_PGISREADY_FAIL=always
    export DB_WAIT_TIMEOUT=4

    run bash "$SAFEKEEPER_ROOT/backup-entrypoint.sh" backup
    [ "$status" -ne 0 ]
    [[ "$output" == *"ADVARSEL"*"ntfy"* ]]
}

@test "pg_dump-feil (set -e) sender ett ntfy-varsel" {
    export NTFY_URL="http://ntfy.test/safekeeper"
    export STUB_PGDUMP_FAIL=1

    run bash "$SAFEKEEPER_ROOT/backup-entrypoint.sh" backup
    [ "$status" -ne 0 ]

    [ "$(wc -l < "$WGET_CALL_LOG")" -eq 1 ]
}

@test "gpg-feil under kryptering (set -e) sender ett ntfy-varsel" {
    export NTFY_URL="http://ntfy.test/safekeeper"
    export STUB_GPG_FAIL=1

    run bash "$SAFEKEEPER_ROOT/backup-entrypoint.sh" backup
    [ "$status" -ne 0 ]

    [ "$(wc -l < "$WGET_CALL_LOG")" -eq 1 ]
}

@test "feil som gaar via error() sender bare ett ntfy-varsel" {
    export NTFY_URL="http://ntfy.test/safekeeper"
    export STUB_PGISREADY_FAIL=always
    export DB_WAIT_TIMEOUT=4

    run bash "$SAFEKEEPER_ROOT/backup-entrypoint.sh" backup
    [ "$status" -ne 0 ]

    [ "$(wc -l < "$WGET_CALL_LOG")" -eq 1 ]
}

@test "vellykket backup sender ingen ntfy-varsling" {
    export NTFY_URL="http://ntfy.test/safekeeper"

    run bash "$SAFEKEEPER_ROOT/backup-entrypoint.sh" backup
    [ "$status" -eq 0 ]

    [ ! -s "$WGET_CALL_LOG" ]
}

@test "mislykket offsite-opplasting sender ett ntfy-varsel per kjoring" {
    export NTFY_URL="http://ntfy.test/safekeeper"
    export HETZNER_HOST=hetzner.example
    export HETZNER_USER=u12345
    export STUB_SFTP_PUT_FAIL=1
    load_backup_lib

    # run_backup laster opp baade backup og checksum-fil — begge feiler
    run run_backup
    [ "$status" -eq 0 ]

    [ "$(wc -l < "$WGET_CALL_LOG")" -eq 1 ]
    [[ "$(cat "$WGET_CALL_LOG")" == *"Offsite-opplasting"* ]]
}
