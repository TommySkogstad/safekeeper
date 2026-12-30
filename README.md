<p align="center">
  <img src="logo.svg" alt="Safekeeper" width="80" height="80">
</p>

<h1 align="center">Safekeeper</h1>

Parametrisert Docker-image for PostgreSQL-backup med:
- Lokal backup (NAS via bind mount)
- Offsite backup til Hetzner StorageBox (SFTP)
- Obligatorisk GPG-kryptering (AES256)
- SHA256-checksum lagres ved siden av hver backup; etter opplasting sjekkes størrelsen (SHA256 via SSH som reserve)
- Automatisk opprydding (retention)
- Retry-logikk for offsite-opplasting (3 forsok, eksponentiell backoff)
- Restore-funksjonalitet med checksum-validering

Alt styres via miljovariabler - ingen prosjektspesifikk kode.

## Slik fungerer det

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/visuelt/backupkjeden-mork.gif">
  <img src="docs/visuelt/backupkjeden.gif" alt="Animasjon: cron starter jobben, pg_dump tar ut databasen, dumpen komprimeres og krypteres med GPG, fila sjekkes for størrelse og prøvedekrypteres, lagres med SHA256-sum på NAS og lastes opp til offsite-lagring med SFTP; deretter går filkatalogen samme vei, og ved feil sendes et ntfy-varsel" width="720">
</picture>

Hver kjøring følger samme kjede. Cron i containeren starter jobben (standard kl. 05:00, og én gang ved oppstart), `pg_dump` tar ut databasen, og dumpen komprimeres og krypteres med GPG før den skrives til disk. Fila må være over minstestørrelsen og la seg dekryptere, ellers slettes den og jobben feiler. Godkjent backup blir liggende på NAS sammen med en SHA256-sum og lastes opp til offsite-lagring med inntil tre forsøk. Er `FILES_DIR` satt, går filkatalogen samme vei etterpå. Backuper eldre enn `BACKUP_RETENTION_DAYS` ryddes bort begge steder, og feiler backupen eller opplastingen, sendes et ntfy-varsel. ([MP4](docs/visuelt/backupkjeden.mp4), kilde i [`docs/visuelt/kilder/`](docs/visuelt/kilder/).)

## Sikkerhet

- **Kryptering**: Obligatorisk GPG AES256 — backup feiler hvis nokkel mangler
- **Passord**: Overleveres via `.pgpass`-fil (ikke synlig i prosessliste)
- **GPG-passphrase**: Via file descriptor (ikke synlig i `ps`)
- **SSH**: alltid `StrictHostKeyChecking=yes` — default mot verifiserte Hetzner-flåtenøkler bakt inn som `/etc/ssh/ssh_known_hosts`, evt. overstyrt med `HETZNER_HOST_KEY` (én pinnet linje). Ingen TOFU i noen modus (#190)
- **Filpermisjon**: `chmod 600` pa alle backup-filer og checksum-filer
- **Cleanup**: Sensitive filer (SSH-nokkel, pgpass) ryddes opp via trap ved avslutning, og før cron-demonen startes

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
| `BACKUP_SCHEDULE` | Cron-uttrykk (valideres ved oppstart — må ha 5 felt) | `0 5 * * *` | Nei |
| `BACKUP_RETENTION_DAYS` | Dager a beholde backups | `30` | Nei |
| `BACKUP_ENCRYPTION_KEY` | GPG-krypteringsnokkel (AES256) | - | Ja |
| `DB_WAIT_TIMEOUT` | Maks ventetid (sekunder) på PostgreSQL ved oppstart | `60` | Nei |
| `BACKUP_RETRY_MAX` | Maks antall Hetzner-opplastingsforsøk | `3` | Nei |
| `BACKUP_RETRY_DELAY` | Startverdien (sekunder) for eksponentiell backoff ved retry | `5` | Nei |
| `MIN_BACKUP_SIZE_BYTES` | Minimumsstørrelse (bytes) for backup-fil — fanger stille tomme dumps | `1024` | Nei |
| `BACKUP_LOCK_FILE` | Sti til `flock`-låsefil som hindrer parallelle backup-kjøringer | `/tmp/safekeeper-${PROJECT_NAME}.lock` | Nei |
| `SAFEKEEPER_ENV_FILE` | Sti til fil hvor miljøvariabler eksporteres for cron-jobben | `/etc/safekeeper.env` | Nei |
| `FILES_DIR` | Katalog for fil-backup | (tom = deaktivert) | Nei |
| `HETZNER_HOST` | Hetzner StorageBox hostname | (tom = deaktivert) | Nei |
| `HETZNER_USER` | Hetzner StorageBox brukernavn | (tom) | Nei |
| `HETZNER_PORT` | Hetzner SSH-port | `23` | Nei |
| `HETZNER_SFTP_CONNECT_TIMEOUT` | ConnectTimeout (sekunder) for SFTP/SSH-tilkobling til StorageBox | `30` | Nei |
| `HETZNER_SSH_ALIVE_INTERVAL` | ServerAliveInterval (sekunder) for SFTP/SSH | `15` | Nei |
| `HETZNER_SSH_ALIVE_COUNT` | ServerAliveCountMax for SFTP/SSH | `3` | Nei |
| `HETZNER_BACKUP_PATH` | Sti pa StorageBox | `backups/${PROJECT_NAME}` | Nei |
| `HETZNER_HOST_KEY` | Valgfri overstyring av host-key (known_hosts-format, f.eks. `[uXXXXXX.your-storagebox.de]:23 ssh-ed25519 AAAA...`). Tom = innbakte flåtenøkler (`/etc/ssh/ssh_known_hosts`); alltid `StrictHostKeyChecking=yes` | (tom) | Nei |
| `NTFY_URL` | ntfy.sh-URL for proaktiv varsling ved backup-feil | (tom = deaktivert) | Nei |

## Bruk i docker-compose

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
    DB_PORT: 5432
    DB_NAME: ${DB_NAME:-mittprosjekt}
    DB_USER: ${DB_USER:-mittprosjekt}
    DB_PASSWORD: ${DB_PASSWORD:?Sett DB_PASSWORD i .env}
    BACKUP_RETENTION_DAYS: ${BACKUP_RETENTION_DAYS:-30}
    BACKUP_SCHEDULE: ${BACKUP_SCHEDULE:-0 3 * * *}
    BACKUP_RETRY_MAX: ${BACKUP_RETRY_MAX:-3}
    BACKUP_RETRY_DELAY: ${BACKUP_RETRY_DELAY:-5}
    BACKUP_DIR: /backups
    BACKUP_ENCRYPTION_KEY: ${BACKUP_ENCRYPTION_KEY:?Sett BACKUP_ENCRYPTION_KEY i .env}
    HETZNER_HOST: ${HETZNER_HOST:-}
    HETZNER_USER: ${HETZNER_USER:-}
    HETZNER_PORT: ${HETZNER_PORT:-23}
    HETZNER_BACKUP_PATH: ${HETZNER_BACKUP_PATH:-backups/mittprosjekt}
    NTFY_URL: ${NTFY_URL:-}
  volumes:
    - /mnt/nas-apps/mittprosjekt/backups:/backups
    - /home/bruker/.ssh/id_ed25519:/root/.ssh/id_ed25519:ro
  depends_on:
    postgres:
      condition: service_healthy
  networks:
    - internal
```

**Healthcheck**: Sjekker at siste backup var vellykket innen 26 timer (93600 sekunder). Vinduet styres av consumer-appens docker-compose og kan tilpasses direkte i `test`-linjen. Containeren rapporterer `unhealthy` hvis backup ikke har kjort.

## Hetzner StorageBox oppsett

### 1. Bestill StorageBox

Bestill en Hetzner StorageBox (f.eks. BX11) fra [hetzner.com/storage/storage-box](https://www.hetzner.com/storage/storage-box).

### 2. Aktiver SSH-tilgang

1. Logg inn pa [Hetzner Robot](https://robot.hetzner.com/)
2. Ga til **Storage Box** → **Settings**
3. Aktiver **SSH support** (External reachability)
4. Merk: SSH bruker port **23** (ikke 22)

### 3. Legg til SSH-nokkel

```bash
# Kopier din offentlige nokkel til StorageBox
ssh-copy-id -p 23 -s uXXXXXX@uXXXXXX.your-storagebox.de
```

### 4. Test tilkobling

```bash
ssh -p 23 uXXXXXX@uXXXXXX.your-storagebox.de ls
```

### 5. Konfigurer miljovariabler

Legg til i `.env`:

```bash
HETZNER_HOST=uXXXXXX.your-storagebox.de
HETZNER_USER=uXXXXXX
HETZNER_PORT=23
HETZNER_BACKUP_PATH=backups/mittprosjekt
```

## Manuell backup

```bash
docker compose -f docker-compose.tunnel.yml exec backup /usr/local/bin/backup-entrypoint.sh backup
```

## Gjenoppretting

```bash
# List tilgjengelige database-backups
docker compose -f docker-compose.tunnel.yml exec backup restore.sh --list

# Gjenopprett database-backup fra fil
docker compose -f docker-compose.tunnel.yml exec backup restore.sh /backups/mittprosjekt_20260302_030000.sql.gz.gpg

# List tilgjengelige fil-backups
docker compose -f docker-compose.tunnel.yml exec backup restore.sh --list-files

# Gjenopprett fil-backup til valgfri målmappe
docker compose -f docker-compose.tunnel.yml exec backup restore.sh /backups/mittprosjekt_files_20260302_030000.tar.gz.gpg /var/data
```

Restore verifiserer SHA256-checksum automatisk hvis `.sha256`-fil finnes.

### Dump/restore-kompatibilitet mellom PostgreSQL-versjoner

Safekeeper-imagets `pg_dump`/`psql`-klientversjon følger baseimaget i `Dockerfile` (for øyeblikket 19.0). Dette gir følgende krav og begrensninger, verifisert via `tests/manual/verify-dump-restore-matrix.sh` (safekeeper#171):

- **Klient-versjon må være ≥ server-versjon.** `pg_dump`/`psql` støtter offisielt kun servere fra samme major-versjon og eldre — aldri nyere servere enn klienten.
- **Dump er alltid plain-format** (`--format=plain`) — en ren SQL-tekstfil, ikke `pg_dump`s egendefinerte/tar-format. Dette er et bevisst valg for lesbarhet og enkel `psql`-restore, ikke en begrensning ved gjenoppretting.
- **Restore inn i en server ELDRE enn PostgreSQL 17 fungerer korrekt.** `pg_dump` (klient v19) skriver alltid `SET transaction_timeout = 0;` i dump-preamblen — en GUC introdusert i PostgreSQL 17, som ukjent for PostgreSQL 16 og eldre ville forgiftet hele `--single-transaction`-restoren. `restore.sh` filtrerer automatisk bort denne linjen før restore (safekeeper#174), så dette krever ingen manuell inngripen. Verifisert mot `postgres:16-alpine`, `postgres:17-alpine` og `postgres:18-alpine` — alle restorerer korrekt (radantall, innhold og sekvenser intakt).
- **Restore inn i en server ELDRE enn dumpens kilde støttes for øvrig ikke** — kun `transaction_timeout`-GUC-en filtreres bort; andre kilde-versjonsspesifikke SQL-konstruksjoner i dumpen kan fortsatt feile mot en eldre målserver.

## Proaktiv varsling (ntfy)

Når `NTFY_URL` er konfigurert, sender safekeeper en ntfy-varsling umiddelbart ved backup-feil:

```bash
# I .env eller docker-compose environment:
NTFY_URL=https://ntfy.sh/mittprosjekt-backups
# eller lokalt:
NTFY_URL=http://ntfy.tommytv.no/mittprosjekt-backups
```

Varslingen inneholder:
- Feilmelding fra backup-prosessen
- Projekt-navn (`PROJECT_NAME`)
- `Priority: urgent` — sikrer at varsling oppfattes som høyt prioritert
- `Tags: rotating_light` — rødt lys emoji for synlighet

Offsite-opplasting som feiler etter alle forsøk gir ett varsel per kjøring. Den lokale backupen er da intakt, og healthcheck-en forblir grønn, så ntfy er varselet om at offsite-kopien mangler.

**Feilhåndtering**: Hvis ntfy-varsling feiler (f.eks. nettverksfeil, ugyldig URL), loggtes det som en `ADVARSEL`. Varslingsfeil stopper IKKE backup-operasjonen — kun databasen/fil-backup-feilen gjør det.

Hvis `NTFY_URL` er tom eller ikke satt, sendes ingen varsling. Dette moegner operatoerer til a reagere raskt ved backup-problemer i stedet for a stole pa manuelle sjekker eller healthcheck-timeouts.

## Kryptering

Generer nokkel:
```bash
openssl rand -base64 32
```

Sett `BACKUP_ENCRYPTION_KEY` i `.env`.

**VIKTIG**: Lagre krypteringsnokkelen sikkert utenfor systemet! Uten nokkelen kan backups ikke dekrypteres. Anbefalte steder:
- Passordbehandler (Bitwarden, 1Password)
- Fysisk notat i safe
- Ikke kun i `.env` — den er pa samme server som backupene

## Testing

Integrasjonstester for `backup-entrypoint.sh` og `restore.sh` basert på [BATS](https://github.com/bats-core/bats-core). Se [tests/README.md](tests/README.md) for installasjon og detaljer.

```bash
./tests/run.sh
```

## CI/CD

GitHub Actions kjorer automatisk ved push/PR:
1. **ShellCheck** — Linter bash-scripts
2. **Hadolint** — Linter Dockerfile
3. **BATS** — Kjorer integrasjonstester
4. **Docker Build** — Verifiserer at image bygges (krever at alle tre over er grønne)
5. **Issue-varsling** — Sender ntfy push-varsel ved nye issues (kategoriserer BUG/FEATURE)
6. **Dependabot** — Automatisk oppdatering av Docker-baseimage og GitHub Actions (begge ukentlig)
