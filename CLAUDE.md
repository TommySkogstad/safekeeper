# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Prosjektoversikt

**Safekeeper** - Parametrisert Docker-image for automatisk PostgreSQL-backup med lokal lagring (NAS) og offsite-backup til Hetzner StorageBox (SFTP). Brukes av alle Kotlin/Ktor-appene i portefoljen (biologportal, 6810, styreportal).

Alt styres via miljovariabler - ingen prosjektspesifikk kode. Samme image brukes av alle apper.

## Arkitektur

```
Docker Compose (per app)
    |
    +-- backup-container (safekeeper)
            |
            +-- pg_dump --> gzip --> GPG AES256 --> lokal fil (.sql.gz.gpg)
            |                                          |
            |                                          +-- SHA256 checksum (.sha256)
            |
            +-- SFTP --> Hetzner StorageBox (offsite, EU)
            |              +-- Størrelsessjekk etter opplasting (SHA256 via SSH som reserve)
            |              +-- Retry (3 forsok, eksponentiell backoff)
            |
            +-- cron (daglig schedule)
            +-- cleanup (retention lokalt + Hetzner)
```

**Baseimage:** `postgres:19.0-alpine@sha256:cac45fb483caee3668946088a1c0532db89d5285c28dbfeac889b4068296e06f` (gir tilgang til `pg_dump`, `pg_isready`, `psql`). SHA256-digest påkrevd for supply chain-sikkerhet (CI sjekk i `tests/check_requirements.bats`)

**Dependabot-policy for major-versjoner:** Ignoren for `version-update:semver-major` på docker er fjernet (fra #120). Dependabot foreslår automatisk PR-er ved PG20 osv. (PG19 ble tatt i bruk i #221 etter vurdering på samme måte som 17 → 18 i #133 og #170). Disse auto-merges IKKE stille — drift-vakten i `tests/check_requirements.bats` gater majors ved å feile CI inntil `tests/stubs/pg_dump` bevisst oppdateres.

**Ekstra pakker:** bash, gzip, gnupg, openssh-client, tzdata

**Tidssone:** `Europe/Oslo`

### Filer

| Fil | Beskrivelse |
|-----|-------------|
| `backup-entrypoint.sh` | Hovedskript - backup, kryptering, opplasting, opprydding, cron |
| `restore.sh` | Gjenoppretting fra lokal backup-fil |
| `ssh_known_hosts` | Verifiserte Hetzner StorageBox-flåtenøkler — bakes inn som `/etc/ssh/ssh_known_hosts` (#190) |
| `Dockerfile` | Docker-image basert pa postgres:19-alpine |

### Backup-flyt

1. Venter pa at PostgreSQL er klar (`pg_isready`)
2. `pg_dump` med `--no-owner --no-privileges --format=plain --clean --if-exists` (tillater restore til ikke-tom database)
3. Komprimering med `gzip`
4. Kryptering med `gpg --symmetric --cipher-algo AES256`
5. Minimumsstørrelse-validering for database- og fil-backup (sikrer at filene ikke er mistenkelig små)
6. Verifisering (dekrypterings-test av kryptert fil)
7. SHA256-checksum genereres
8. Opplasting til Hetzner StorageBox, verifisert med størrelsessjekk via SFTP `ls -la` (SHA256 via SSH som reserve)
9. Opprydding av gamle backups (lokalt + Hetzner)
10. Eventuell fil-backup (hvis `FILES_DIR` er satt) — samme operasjoner som ovenfor
11. Skriv `/tmp/last-backup-success` med timestamp (kun hvis BÅDE database-backup OG fil-backup er vellykkede)
12. Ved backup-feil, inkludert offsite-opplasting som gir opp: send proaktiv ntfy-varsling (hvis `NTFY_URL` er satt)

**Lås mot parallell kjøring:** Før en backup starter tar `backup-entrypoint.sh` en eksklusiv `flock`-lås på `BACKUP_LOCK_FILE` (default `/tmp/safekeeper-${PROJECT_NAME}.lock`). Holder en annen kjøring allerede låsen, logges en `ADVARSEL` og kjøringen hopper over — to samtidige dumper mot samme database unngås. Låse-fd-en frigis eksplisitt før `exec crond` slik at cron-demonen ikke arver låsen og blokkerer alle fremtidige planlagte kjøringer. Dekket av `tests/locking.bats`.

**Opprydding av delvis filer ved feil:** Hvis kryptering eller verifisering feiler under backup (grunnet `set -euo pipefail` som avbryter pipelinen), fjernes delvis skrevne backup-filer automatisk via `trap EXIT` slik at korrupte eller ukomplette filer ikke blir liggende.

### Fil-backup (valgfritt)

Hvis `FILES_DIR` er satt, tas det ogsa backup av en filkatalog:
- `tar czf` --> GPG AES256 --> `.tar.gz.gpg`
- Samme opplastings- og oppryddingslogikk som database-backup

### Restore-flyt

Restore-skriptet dekrypterer og gjenoppretter backup:

1. Verifiserer at backup-fil eksisterer
2. Verifiserer SHA256-checksum hvis `.sha256`-fil finnes
3. Dekrypterer (hvis `.gpg`) og pakker ut (hvis gzippet)
4. **Filtrerer bort `SET transaction_timeout`-linjer** (PG17+) før restore til psql
   - Årsak: transaction_timeout GUC finnes ikke i PostgreSQL <17; i `--single-transaction` modus gjør en ukjent GUC hele transaksjonen mislykket
   - Trygt å fjerne: verdien er alltid 0 (deaktivert), som er PostgreSQL sin standardverdi når GUC-en finnes (#174)
5. Gjenoppretter database i `--single-transaction` modus

Denne filtrering håndteres automatisk for alle format-varianter (`.sql.gz.gpg`, `.sql.gz`, `.sql`).

**Dump/restore-kompatibilitet**: Safekeeper-imagets `pg_dump`/`psql`-klientversjon (v19) følger baseimaget i Dockerfile. Krav:
- Klient-versjon må være ≥ server-versjon (offisielt støttet)
- Dump er alltid plain-format (`--format=plain`)
- Restore inn i PostgreSQL 16 og eldre fungerer (restore.sh filtrerer `SET transaction_timeout` automatisk)
- Restore inn i server eldre enn dump-kilden støttes kun delvis — kun `transaction_timeout` filtreres, andre versjonsspesifikke GUC-er kan feile

Kompatibilitet verifiseres via `tests/manual/verify-dump-restore-matrix.sh` (manuell test mot postgres:16-alpine, postgres:17-alpine og postgres:18-alpine; ikke del av BATS-suite).

## Kommandoer

```bash
# Manuell backup (inne i container)
docker compose -f docker-compose.tunnel.yml exec backup /usr/local/bin/backup-entrypoint.sh backup

# List tilgjengelige database-backups
docker compose -f docker-compose.tunnel.yml exec backup restore.sh --list

# Gjenopprett database-backup fra fil
docker compose -f docker-compose.tunnel.yml exec backup restore.sh /backups/prosjekt_20260302_030000.sql.gz.gpg

# List tilgjengelige fil-backups
docker compose -f docker-compose.tunnel.yml exec backup restore.sh --list-files

# Gjenopprett fil-backup til valgfri målmappe
docker compose -f docker-compose.tunnel.yml exec backup restore.sh /backups/prosjekt_files_20260302_030000.tar.gz.gpg /var/data

# Se backup-logger
docker compose -f docker-compose.tunnel.yml logs backup

# Generer krypteringsnokkel
openssl rand -base64 32
```

## Miljovariabler

| Variabel | Beskrivelse | Default | Pakrevd |
|----------|-------------|---------|---------|
| `PROJECT_NAME` | Brukes i filnavn og logging | - | Ja |
| `DB_HOST` | Database-host | `postgres` | Nei |
| `DB_PORT` | Database-port | `5432` | Nei |
| `DB_NAME` | Databasenavn | `${PROJECT_NAME}` | Nei |
| `DB_USER` | Database-bruker | `${PROJECT_NAME}` | Nei |
| `DB_PASSWORD` | Database-passord | - | Ja |
| `BACKUP_DIR` | Lokal backup-katalog | `/backups` | Nei |
| `BACKUP_SCHEDULE` | Cron-uttrykk for automatisk backup (valideres ved oppstart — må ha 5 felt) | `0 5 * * *` | Nei |
| `BACKUP_RETENTION_DAYS` | Dager a beholde backups | `30` | Nei |
| `BACKUP_ENCRYPTION_KEY` | GPG-krypteringsnokkel (AES256) | - | Ja |
| `DB_WAIT_TIMEOUT` | Maks ventetid (sekunder) på PostgreSQL ved oppstart | `60` | Nei |
| `BACKUP_RETRY_MAX` | Maks antall Hetzner-opplastingsforsøk | `3` | Nei |
| `BACKUP_RETRY_DELAY` | Startverdien (sekunder) for eksponentiell backoff ved retry | `5` | Nei |
| `MIN_BACKUP_SIZE_BYTES` | Minimumsstørrelse (bytes) for backup-fil — fanger stille tomme dumps | `1024` | Nei |
| `BACKUP_LOCK_FILE` | Sti til `flock`-låsefil som hindrer parallelle backup-kjøringer | `/tmp/safekeeper-${PROJECT_NAME}.lock` | Nei |
| `SAFEKEEPER_ENV_FILE` | Sti til fil hvor miljøvariabler eksporteres for cron-jobben | `/etc/safekeeper.env` | Nei |
| `FILES_DIR` | Katalog for fil-backup (tom = deaktivert) | (tom) | Nei |
| `HETZNER_HOST` | Hetzner StorageBox hostname (tom = deaktivert) | (tom) | Nei |
| `HETZNER_USER` | Hetzner StorageBox brukernavn | (tom) | Nei |
| `HETZNER_PORT` | Hetzner SSH-port | `23` | Nei |
| `HETZNER_BACKUP_PATH` | Sti pa StorageBox | `backups/${PROJECT_NAME}` | Nei |
| `HETZNER_HOST_KEY` | Valgfri overstyring av host-key (known_hosts-format, f.eks. `[uXXXXXX.your-storagebox.de]:23 ssh-ed25519 AAAA...`). Tom: verifisering mot innbakte flåtenøkler i `/etc/ssh/ssh_known_hosts`. Alltid `StrictHostKeyChecking=yes` — ingen TOFU | (tom) | Nei |
| `HETZNER_SFTP_CONNECT_TIMEOUT` | ConnectTimeout (sekunder) for SFTP/SSH-tilkobling til StorageBox | `30` | Nei |
| `HETZNER_SSH_ALIVE_INTERVAL` | ServerAliveInterval (sekunder) for SFTP/SSH | `15` | Nei |
| `HETZNER_SSH_ALIVE_COUNT` | ServerAliveCountMax for SFTP/SSH | `3` | Nei |
| `NTFY_URL` | ntfy.sh-URL for proaktiv varsling ved backup-feil (tom = deaktivert) | (tom) | Nei |

## Sikkerhet

### Obligatorisk kryptering

Kryptering er **pakrevd** - backup feiler med feilmelding hvis `BACKUP_ENCRYPTION_KEY` mangler. Det finnes ingen mulighet til a ta ukrypterte backups.

### Passordhandtering

- **Database-passord**: Overleveres via `.pgpass`-fil (`chmod 600`), ikke synlig i prosessliste (ungar `PGPASSWORD` miljovariabel)
- **GPG-passphrase**: Overleveres via file descriptor (`--passphrase-fd 3`), ikke synlig i `ps`
- **SSH-nokkel**: Kopieres til `mktemp`-fil med `chmod 600` (montert nokkel kan ha feil eierskap)

### Opprydding

Sensitive filer ryddes opp via `trap EXIT`, og eksplisitt før `exec crond` (trapen kjører ikke etter `exec`):
- SSH-nokkel (mktemp-fil)
- `.pgpass`-fil (mktemp-fil)
- Pinnet known_hosts-fil (mktemp-fil, kun naar `HETZNER_HOST_KEY` er satt — public nokkelmateriale, ikke hemmelig, men ryddes for konsistent hygiene)

### SSH

- Brukes kun som fallback for SHA256-verifisering når SFTP `ls` feiler (f.eks. en StorageBox `<storagebox-bruker>` med restricted shell)
- **Host-key-verifisering**: alltid `StrictHostKeyChecking=yes` (#190). Default verifiseres mot flåtenøklene bakt inn som `/etc/ssh/ssh_known_hosts` (fra `ssh_known_hosts` i repo-roten) — Hetzner publiserer felles fingerprints for `*.your-storagebox.de`, og de er verifisert identiske med live `ssh-keyscan` av prod-boksen (2026-08-04; en tidligere antagelse om at hver konto har unik nøkkel var feil). `HETZNER_HOST_KEY`-env-varen overstyrer med én pinnet linje (mktemp-fil + `GlobalKnownHostsFile=/dev/null`) for avvikende boks/port. Ingen TOFU i noen modus — ukjent/endret nøkkel gir hard feil + ntfy via vanlig backup-feilvarsling.
- `BatchMode=yes` (ingen interaktive prompts)
- Port 23 (Hetzner StorageBox standard)
- **Dato-ekstraksjon**: `cleanup_hetzner` bruker POSIX sed (ikke `grep -oP`), siden BusyBox grep i postgres:19-alpine ikke støtter Perl-regex
- **Merk**: SSH brukes IKKE for directory-creation — StorageBox restricted shell avviser shell-kommandoer med "Command not found"

### Filpermisjon

- Alle backup-filer: `chmod 600`
- Alle checksum-filer: `chmod 600`
- `.pgpass`: `chmod 600`
- SSH-nokkel kopi: `chmod 600`
- Pinnet known_hosts-fil (naar `HETZNER_HOST_KEY` er satt): `chmod 600`

### Checksum-verifisering

- SHA256-checksum genereres for alle backup-filer
- Etter opplasting til Hetzner sammenlignes filstørrelsen (SFTP `ls -la`); SHA256 sammenlignes over SSH bare når SFTP `ls` feiler, og hvis begge feiler, regnes vellykket `put` som godkjent (med ADVARSEL)
- Restore verifiserer checksum automatisk hvis `.sha256`-fil finnes

### Krypteringsnokkel

```bash
# Generer nokkel
openssl rand -base64 32
```

**VIKTIG**: Lagre krypteringsnokkelen sikkert utenfor systemet! Uten nokkelen kan backups ikke dekrypteres. Anbefalte steder:
- Passordbehandler (Bitwarden, 1Password)
- Fysisk notat i safe
- Ikke kun i `.env` - den er pa samme server som backupene

## Proaktiv varsling (ntfy)

Når `NTFY_URL` er konfigurert, sender safekeeper en ntfy-varsling umiddelbart ved backup-feil:

- **Trigger**: Backup-feil (database, fil-backup, eller offsite-opplasting). Feil som går via `error()` varsler der; andre avbrudd (`set -e`, f.eks. `pg_dump`, `gpg` eller `tar`) varsles fra EXIT-trapen
- **Offsite-feil**: Varsles etter siste mislykkede forsøk, maks ett varsel per kjøring. Lokal backup er intakt, og `/tmp/last-backup-success` skrives fortsatt — healthcheck fanger altså ikke offsite-feil
- **Kanal**: ntfy.sh-URL (f.eks. `http://ntfy.tommytv.no/safekeeper` eller `https://ntfy.sh/mytopic`)
- **Innhold**: Feilmelding med projekt-navn, Priority=urgent, Tag=rotating_light (rødt lys emoji)
- **Hvis NTFY_URL er tom**: Ingen varsling sendes
- **Hvis ntfy-varsling feiler**: Loggtes som `ADVARSEL` (f.eks. nettverksfeil, ugyldig URL) — feil med ntfy-varslingen STOPPER IKKE backup-operasjonen

Dette moegner operatoerer til a reagere raskt ved backup-problemer, i stedet for a stole pa manuelle sjekker eller healthcheck-timeouts.

## CI/CD

GitHub Actions (`build.yml`) kjorer automatisk ved push og pull request:

| Jobb | Verktoey | Beskrivelse |
|------|----------|-------------|
| ShellCheck | `ludeeus/action-shellcheck` | Linter alle bash-skript |
| Hadolint | `hadolint/hadolint-action` | Linter Dockerfile |
| BATS | `bats-core/bats-action` | Kjorer integrasjonstester |
| Docker Build | `docker/build-push-action` | Verifiserer at image bygges (push: false) |

Docker Build kjorer forst etter at ShellCheck, Hadolint og BATS er godkjent (`needs: [shellcheck, hadolint, bats]`).

**Dependabot**: Konfigurert i `.github/dependabot.yml` for automatisk oppdatering av Docker-baseimage og GitHub Actions (begge ukentlig, mandag 08:00) med auto-merge pga. auto-merge-policyen. Docker-baseimage-oppdateringer gater major-versjoner via `tests/check_requirements.bats` — se «Dependabot-policy for major-versjoner» over.

GitHub Actions (`issue-notify.yml`) sender push-varsling ved nye issues:

| Jobb | Verktoey | Beskrivelse |
|------|----------|-------------|
| Issue-varsling | ntfy (selvhostet) | Sender push-varsel nar GitHub-issues apnes |

- Kategoriserer issues som BUG, FEATURE eller ISSUE basert pa nokkelord i tittel/body
- BUG-nokkelord: feil, bug, crash, error, virker ikke, broken, fix
- FEATURE-nokkelord: endre, legg til, ny, feature, forbedring, onske
- Varsler sendes til `ntfy.tommytv.no/github` med klikkbar lenke til issuet

```bash
# Sjekk CI-status
gh run list --repo TommySkogstad/safekeeper --limit 5
```

## Konvensjoner

- **Obligatorisk kryptering**: Alle backups ma krypteres med GPG AES256. Aldri fjern dette kravet.
- **Ingen prosjektspesifikk kode**: Alt styres via miljovariabler. Ikke legg til logikk som er spesifikk for en enkelt app.
- **Norsk logging**: Alle loggmeldinger er pa norsk.
- **set -euo pipefail**: Alle skript bruker streng feilhandtering.
- **Eksplisitte advarsler ved kritiske operasjoner**: Operasjoner som `mkdir`, `rm`, `find -delete` og checksum-verifikasjoner må aldri silently feile med `|| true`. I stedet: logg `ADVARSEL` med kontekst og returner feilkode. Eksempler: mkdir som mislykkes skal sjekke `test -d` og advare hvis både create og verify feiler; rm som mislykkes skal advare om rettigheter; find som mislykkes skal advare om disk-problemer.
- **Healthcheck**: Containeren skriver `/tmp/last-backup-success` med timestamp når BÅDE database-backup og fil-backup (hvis konfigurert) er vellykkede. Healthcheck-vinduet (antall sekunder siden siste vellykkede backup) styres av consumer-appens docker-compose og er ikke en safekeeper-variabel — typisk 93600 (26 timer).
- **Retry-logikk**: Hetzner-opplasting prover `BACKUP_RETRY_MAX` ganger (default 3) med eksponentiell backoff (startverdi `BACKUP_RETRY_DELAY` sekunder, default 5s).
- **Retention**: Gamle backups slettes automatisk bade lokalt og pa Hetzner etter `BACKUP_RETENTION_DAYS`.
- **Initial backup**: Ved oppstart kjores en backup umiddelbart for cron settes opp.
- **Linting**: ShellCheck for bash, Hadolint for Dockerfile. Begge ma passere i CI.
- **Integrasjonstester**: BATS-tester for `backup-entrypoint.sh` og `restore.sh` (stub-basert). Manuelle Docker-tester i `tests/manual/` for sanity-check mot ekte PostgreSQL-versjoner. Se `tests/README.md` for detaljer og kjøring lokalt.

## Integrasjon med andre apper

Safekeeper brukes som `backup`-service i `docker-compose.tunnel.yml` (produksjon) i hver app. Typisk oppsett:

```yaml
backup:
  build:
    context: ../safekeeper
    dockerfile: Dockerfile
  restart: unless-stopped
  healthcheck:
    test: ["CMD-SHELL", "test -f /tmp/last-backup-success && [ $(($(date +%s) - $(cat /tmp/last-backup-success))) -lt 93600 ]"]
    interval: 60s
    timeout: 10s
    retries: 3
    start_period: 30s
  environment:
    PROJECT_NAME: mittprosjekt
    DB_HOST: postgres
    DB_PASSWORD: ${DB_PASSWORD:?Sett DB_PASSWORD i .env}
    BACKUP_ENCRYPTION_KEY: ${BACKUP_ENCRYPTION_KEY:?Sett BACKUP_ENCRYPTION_KEY i .env}
    BACKUP_SCHEDULE: ${BACKUP_SCHEDULE:-0 3 * * *}
    HETZNER_HOST: ${HETZNER_HOST:-}
    HETZNER_USER: ${HETZNER_USER:-}
    HETZNER_PORT: ${HETZNER_PORT:-23}
    HETZNER_BACKUP_PATH: ${HETZNER_BACKUP_PATH:-backups/mittprosjekt}
  volumes:
    - /mnt/nas-apps/mittprosjekt/backups:/backups
    - /home/bruker/.ssh/id_ed25519:/root/.ssh/id_ed25519:ro
  depends_on:
    postgres:
      condition: service_healthy
  networks:
    - internal
```

### Apper som bruker safekeeper

| App | NAS-sti | Hetzner StorageBox | Schedule |
|-----|---------|-------------------|----------|
| biologportal | `/mnt/nas-apps/biologportal/backups` | `<storagebox-bruker>` (Helsinki) | `50 1 * * *` |
| 6810 | `/mnt/nas-apps/6810/backups` | Aktiv | `0 2 * * *` |
| styreportal | `/mnt/nas-apps/styreportal/backups` | Venter pa opprettelse | `30 1 * * *` |

### Kryssrepo-avhengigheter

Safekeeper er et delt bibliotek/image som brukes av alle Kotlin-appene. Naar ny funksjonalitet legges til, opprett GitHub issue paa safekeeper FORST, deretter issues paa alle apper som skal bruke endringen med `Blokkert av: TommySkogstad/safekeeper#nummer` i issue-bodyen. Issue-triage haandterer avhengighetsrekkefoelgen automatisk.

### Forutsetninger

- Safekeeper-repoet klones til `~/git/safekeeper` pa serveren
- Appen refererer til `../safekeeper` i Docker Compose `build.context`
- SSH-nokkel (`id_ed25519`) monteres som read-only volum
- NAS-katalog monteres som bind mount for `/backups`
- PostgreSQL-containeren ma ha healthcheck (safekeeper venter med `pg_isready`)
