# Migrating a legacy Express Plus or Lightsail install

This document covers stacks deployed **before November 2025**, which run MySQL 5.7 inside the retired `openemr/mysql-xtrabackup` container. If that describes your instance, the recovery procedure in the current [README](README.md) does not apply to you, and you cannot reach a current appliance by changing image tags.

> **Status:** validated end-to-end on 2026-10-07/08 against a live production practice (~2,500 patients, ~5 GB database, OpenEMR 7.0.3 → 8.4.1, MySQL 5.7.28 → MariaDB 11.8). The cutover order and the backup sections were revised after that run: the legacy site now stops before the final dump, so practice downtime is longer than the nine minutes that run took (see [Cutover](#cutover-and-hop-b)). The revised order was tested on 2026-12-29 with a small test database, 7.0.3 → 8.5.0, not on a live practice. Rehearse on a copy before running it against your own.

## Am I affected?

On the instance:

```
docker compose ls
docker compose -p lightsail ps
```

You are on a legacy stack if any of the following are true:

* The compose project is named `lightsail` rather than `appliance`.
* `docker compose ps` shows `openemr/mysql-xtrabackup`.
* `mysql -V` inside the database container reports 5.7.x.
* `docker volume ls` shows `lightsail_sqlbackup`, `lightsail_sitevolume`, `lightsail_databasevolume`, `lightsail_logvolume01`.
* `/etc/cron.daily/duplicity-backups` calls `/root/xbackup-wrapper.sh` via `docker exec`.

The OpenEMR application on these stacks is typically 7.0.x, with `--character-set-server=utf8` on the database — meaning **every table is utf8mb3**, not utf8mb4.

## Why this is a migration and not an upgrade

**The database engine changes.** Legacy runs MySQL 5.7; current runs MariaDB 11.8. There is no in-place path between them. The data must move as a logical dump. (Note that OpenEMR 8.4.0 raised the supported floor to MariaDB 10.11+ / MySQL 8.4+, so staying on 5.7 is no longer an option on current releases at all.)

**Your existing backups cannot be restored into the new stack.** Legacy backups capture the database as Percona XtraBackup 2.4 *physical* output — a copy of the MySQL 5.7 data directory. The current `restore.sh` replays mariabackup manifests. The formats are not interchangeable, and physical backups cannot cross engines at all. The Recovery stack template becomes useful to you only *after* this migration, not as a vehicle for it.

**The character set changes.** Because `sql/database.sql` declares no charset, your tables inherited utf8mb3 from the server. A naive dump and load into the utf8mb4 appliance produces utf8mb3 tables in a utf8mb4 server: it works, it looks fine, and it silently keeps the 3-byte limitation. This must be handled deliberately — and on MariaDB ≥ 11.5 there is a second collation trap, covered in Hop A.

## Why this is time-sensitive

The `openemr/mysql-xtrabackup` image **cannot be rebuilt**. Its Dockerfile is `FROM debian:jessie`, installs MySQL from `repo.mysql.com/apt/debian/ jessie`, and fetches GPG keys from `ha.pool.sks-keyservers.net`, which has been offline since 2021. The only reason legacy stacks function is that a prebuilt image remains published on Docker Hub.

Consequently, a legacy site's disaster recovery depends on that Docker Hub tag continuing to exist. If it is ever pruned, the physical backups become unrestorable and the only remaining path is a logical dump taken from a still-running container. **Take and retain a logical dump now, independent of whether you migrate today.**

## What your legacy backups actually contain

The legacy duplicity job archives two volume mountpoints:

* `lightsail_sqlbackup` — XtraBackup physical output. Not usable in the new stack.
* `lightsail_sitevolume` — the OpenEMR `sites/` tree: patient documents, `sqlconf.php`, and the `docker-version` marker. **This is usable and you will reuse it.**

Two exclusions apply (`recovery`, `prerecovery-mysql-datadir`), and the raw MySQL data directory (`lightsail_databasevolume`) is *not* in the archive.

> **arm64 warning.** The legacy backup script skipped the database entirely on arm64:
> ```
> if [[ $(dpkg --print-architecture) != arm64 ]]; then
>   docker exec ... /root/xbackup-wrapper.sh
> fi
> ```
> and the legacy restore exits before the database step on arm. If your instance is arm64, **you have no database backups at all** — only `sites/`. A logical dump from the running container is your only copy. Treat this as urgent.

> **Local-disk warning.** If `/root/cloud-backups-enabled` is absent, the legacy duplicity job has been writing to `file:///root/backups/` on the instance itself — "off-site" in name only. Verify where your archives actually live before trusting them.

## Prerequisites

Confirm all of these before touching anything:

* **Compose v2.** `docker compose version` must work (space, not hyphen). Compose v1 is EOL, names containers differently (`_` vs `-`), and lacks the label-based project operations this guide depends on. Do not install the `docker-compose` 1.x package your distribution may suggest.
* **Application credentials.** You need an OpenEMR login to validate the migrated site. Infrastructure access alone gets you through the technical verification, but the clinical pass — charts, documents, billing — needs a real user. Arrange this *before* the window, not during it.
* **The practice informed and idle.** Agree on a window; verify nobody is working at cutover time (procedure below).
* **Room for the new stack's data.** The new stack keeps `sites/` and its database backups under `/opt/appliance/backups`, the paths the current appliance tooling expects. If `/` is small, put that tree on the data volume first: `mkdir -p /mnt/docker/appliance && ln -s /mnt/docker/appliance /opt/appliance`.
* **Disk budget: ~2× the database size, not on the root volume.** The dump (larger than the datadir if it holds blob data, thanks to `--hex-blob`) plus a working copy will not fit on a stock 16 GB root. Stage everything on the data volume. The Docker data root is deliberately non-traversable by non-root users — create your staging directory with sudo and keep working as root (or prefix everything); do not loosen the Docker root's permissions.
* **EBS snapshots of all attached volumes.** In the console, use Create snapshot with resource type **Instance** — one click snapshots every attached volume as a consistency set. Wait for **Completed** before anything destructive. (The console will likely flag these older launches as *Not encrypted*; put "migrate to encrypted volumes" on the post-migration list — these very snapshots can later be copied-with-encryption and swapped in.)

Paths in this guide assume a staging directory such as `/mnt/docker/migration` owned by root; adjust to your layout.

## Strategy: two hops, side by side

Do not combine the engine change with the version upgrade. Split it:

**Hop A — engine swap, same OpenEMR version.** MySQL 5.7 → MariaDB, OpenEMR stays at your current 7.0.x.
**Hop B — version upgrade, same engine.** OpenEMR 7.0.x → current, MariaDB unchanged.

The payoff for this ordering: Hop A puts the site inside the tooling the project actually validates, so Hop B — the riskier operation — is the one with a rehearsed rollback behind it.

**Build the new stack beside the old one, not over it.** The new stack is its own compose project in its own directory, publishing on side ports (8080/8443), while the legacy stack keeps serving production untouched. Capture, convert, load, verify and a full rehearsal of the Hop B upgrade all happen on the side with no downtime. The real cutover then repeats the sync and the upgrade with the legacy site stopped, so that nothing entered in the meantime is lost, and users land on an already-upgraded, already-verified system. The legacy project directory (`~/openemr-devops/packages/lightsail/`, with its `docker-compose.yml → docker-compose.prod.yml` symlink) is **never edited** — it is your rollback definition.

### The version markers cooperate with this

The container's `check_upgrade()` compares `/root/docker-version` in the image against `sites/default/docker-version` in your site, and fires the `fsupgrade` chain only when the image's number is strictly greater. The numbers themselves change between releases (7.0.x images carry `7`; 8.4.1 carries `15`, 8.5.0 carries `16`), so do not rely on a lookup table — the invariant is:

> **Site marker == the image's own `/root/docker-version` ⇒ restarts are inert. Image greater ⇒ the upgrade chain fires once.**

Check the image's marker directly: `docker exec <container> cat /root/docker-version`.

Hop A therefore pins the new stack to the **same 7.0.x tag your site runs** (use 7.0.3 if that is what you have — do not drift to 7.0.4/7.0.5, which would put newer code over your schema without triggering anything, since they share the marker). Hop B is then a tag change to the current release, which fires the chain exactly once.

## Hop A — engine swap

### A1. Snapshot everything

Multi-volume EBS snapshot per Prerequisites. Confirm **Completed** in the console. Nothing below is reversible without it.

### A2. Take a logical dump

Dump with binary passthrough so no transcoding occurs — the stored bytes are already valid UTF-8, and you want them to arrive unchanged. Keep both `--default-character-set=binary` and `--hex-blob`: together they make mysqldump write text columns as hex, so the later `sed` has no row text to alter.

```
docker exec lightsail-mysql-1 mysqldump \
  --default-character-set=binary --skip-set-charset \
  --single-transaction --routines --triggers --events --hex-blob \
  -uroot -p<rootpw> openemr > /mnt/docker/migration/openemr-legacy.sql

tail -1 /mnt/docker/migration/openemr-legacy.sql     # expect "Dump completed"
grep -c 'CREATE TABLE' /mnt/docker/migration/openemr-legacy.sql   # note the count; you will re-check it
```

Compress a copy and move it off the instance now. **This file is retained permanently** — it is the only copy of the legacy database that does not depend on the unrebuildable Docker image staying published. If the instance has the CloudFormation S3 bucket, note that the instance role typically allows `s3:PutObject` only under the `Backup/` prefix — upload there (e.g. `s3://$BUCKET/Backup/MIGRATION-<date>-...`) with the stack's KMS key (`--sse aws:kms --sse-kms-key-id ...`). Foreign files in that prefix are safe: duplicity's retention only deletes files matching its own naming scheme.

Optional but recommended: check what you are hauling. Legacy sites often carry a multi-GB audit `log` table; trimming it pre-dump shrinks every later step.

```
docker exec lightsail-mysql-1 mysql -uroot -p<rootpw> -N -e "
SELECT table_name, ROUND((data_length+index_length)/1024/1024) AS mb
FROM information_schema.tables WHERE table_schema='openemr'
ORDER BY 2 DESC LIMIT 10;"
```

Also record baseline row counts for later comparison (patient_data, form_encounter, billing, documents at minimum).

### A3. Extract the sites tree

```
SITEVOL=$(docker volume inspect lightsail_sitevolume -f '{{.Mountpoint}}')
cat $SITEVOL/default/docker-version            # must match your running image's marker — stop if absent
tar czf /mnt/docker/migration/openemr-sites.tar.gz -C $SITEVOL .
tar tzf /mnt/docker/migration/openemr-sites.tar.gz | wc -l    # sanity: roughly matches find $SITEVOL | wc -l
grep -E "\\\$(host|login|pass|dbase)" $SITEVOL/default/sqlconf.php   # record these; the new stack must match them
```

If `docker-version` is missing, create it containing your image's marker before restoring — an absent marker reads as `0` and the install path may stamp it current, leaving new code over an old schema with no upgrade ever having run.

### A4. Convert the schema charset in the dump

Do this before loading, not after: the old schema is the smallest it will ever be. Work on a copy — never sed the retained original.

```
cp /mnt/docker/migration/openemr-legacy.sql /mnt/docker/migration/openemr-mb4.sql
LC_ALL=C sed -i -E '/^INSERT INTO /!{
s/([= ])utf8(mb3)?(_[a-z0-9_]+)?([^a-zA-Z0-9_]|$)/\1utf8mb4\3\4/g
s/DEFINER=`[^`]*`@`[^`]*`//g
}' /mnt/docker/migration/openemr-mb4.sql
```

Notes on the expressions:

* `/^INSERT INTO /!` skips the row data. mysqldump writes each INSERT on one line, so everything else is schema and metadata.
* The first substitution covers `utf8` and `utf8mb3` wherever they name a charset or collation, including the `/*!40101 SET character_set_client = utf8 */;` that mysqldump emits before **every** CREATE TABLE even with `--skip-set-charset`.
* Stripping `DEFINER` avoids restore failures on views/routines/triggers stamped with a MySQL account that will not exist in MariaDB.

Verify — all three, not just the first:

```
cd /mnt/docker/migration
grep -av '^INSERT INTO ' openemr-mb4.sql | grep -acE 'utf8(mb3)?([^m]|$)'       # expect 0
grep -c 'CREATE TABLE' openemr-mb4.sql                                         # unchanged from A2
cmp <(grep -a '^INSERT INTO ' openemr-legacy.sql) \
    <(grep -a '^INSERT INTO ' openemr-mb4.sql) && echo rows identical          # expect "rows identical"
```

The last check compares the row data itself, byte for byte.

### A5. Stand up the side-by-side stack

Create the new project directory (e.g. `/mnt/docker/migration/appliance`) and a compose file shaped on the current appliance package, with these deliberate choices:

```yaml
name: appliance

services:
  mysql:
    image: mariadb:11.8
    restart: unless-stopped
    command: ['mariadbd', '--character-set-server=utf8mb4', '--character-set-collations=utf8mb4=utf8mb4_general_ci']
    environment:
      MYSQL_ROOT_PASSWORD: root
    volumes:
      - databasevolume:/var/lib/mysql
      - databasebackupvolume:/opt/mysqlbak/host

  openemr:
    image: openemr/openemr:7.0.3        # pin to YOUR current version — see marker discussion
    restart: unless-stopped
    ports:
      - "8080:80"
      - "8443:443"
    volumes:
      - sitevolume:/var/www/localhost/htdocs/openemr/sites
      - logvolume01:/var/log
      - letsencrypt:/etc/letsencrypt
      - sslvolume:/etc/ssl
    environment:
      MYSQL_HOST: mysql
      MYSQL_ROOT_PASS: root
      MYSQL_USER: openemr               # must match sqlconf.php $login
      MYSQL_PASS: <from sqlconf.php>    # must match sqlconf.php $pass
      OE_USER: admin
      OE_PASS: <random throwaway>
      # DOMAIN: emr.example.org         # keep commented until cutover — see below
      # EMAIL: admin@example.org
      OPENEMR_DOCKER_ENV_TAG: appliance
    depends_on:
      - mysql

volumes:
  databasevolume:
  databasebackupvolume:
    driver_opts:
      type: none
      device: /opt/appliance/backups/in/mysql
      o: bind
  sitevolume:
    driver_opts:
      type: none
      device: /opt/appliance/backups/in/site
      o: bind
  logvolume01:
  letsencrypt:
  sslvolume:
```

Why each choice:

* **`name: appliance`** pins the project in the file, so a forgotten `-p` cannot bind these definitions to the wrong project. (Compose resolves the *file* from the current directory and the *project* from `-p`/`name:`/directory name — they can disagree silently.)
* **`--character-set-collations=utf8mb4=utf8mb4_general_ci`** is required on MariaDB ≥ 11.5. mysqldump omits COLLATE on tables that used their charset's default, and bare `CHARSET=utf8mb4` then takes the *charset's* default collation — which MariaDB 11.5+ changed to `uca1400_ai_ci`, silently overriding your database-level COLLATE. Without this flag every table loads as uca1400, the verification in A7 fails, and future upgrade SQL that specifies `utf8mb4_general_ci` explicitly would leave you with mixed collations.
* **Volume names, bind mounts and `MYSQL_ROOT_PASSWORD` match the current appliance package**, so its backup manager can be installed later without changes (see [Moving to the appliance backup tooling](#moving-to-the-appliance-backup-tooling)). Its installer does not read `MARIADB_ROOT_PASSWORD`.
* **The service stays named `mysql`** because the restored `sqlconf.php` says `$host = 'mysql'` and compose publishes services under their service names per-project. Keep the name, and the restored config connects with zero edits; the two projects' networks are separate, so there is no collision with the legacy stack's `mysql`.
* **Cert paths get named volumes.** The legacy compose names neither `/etc/letsencrypt` nor `/etc/ssl` — they are image-declared *anonymous* volumes, silently destroyed on container replacement. Name them.
* **`DOMAIN`/`EMAIL` stay commented out until cutover.** With `DOMAIN` set, the entrypoint runs certbot — which cannot succeed from the side ports — **and a certbot failure exits the container**. The restart policy then loops it, and every lap burns one of Let's Encrypt's five failed validations per account+hostname per hour, potentially locking the domain out of issuance right when cutover needs it.
* **`MYSQL_USER`/`MYSQL_PASS` must match the restored sqlconf exactly** — they are consulted on every boot (readiness checks, upgrades). **`OE_USER`/`OE_PASS` are fresh-install-only** — set them to throwaway random values so that if the app container ever accidentally starts against an empty sites volume, the resulting fresh install cannot be entered with `admin`/`pass`.

Create the bind mount directories, then bring up **the database service only**:

```
mkdir -p /opt/appliance/backups/in/site /opt/appliance/backups/in/mysql /opt/appliance/backups/out
cd /mnt/docker/migration/appliance
docker compose up -d mysql
until docker exec appliance-mysql-1 mariadb -uroot -proot -e 'SELECT 1' >/dev/null 2>&1; do sleep 2; done; echo ready
```

Use that readiness poll (or watch for `mariadbd: ready for connections` in the logs) after **every** start or recreate of the database service — issuing SQL into a still-initializing container is the most common self-inflicted error in this procedure.

### A6. Load, grant, seed — in this order

The openemr container must never start against an empty sites volume (it would run a fresh install over your loaded database). The order is: load database → create grants → seed sites → only then start the app.

```
docker exec -i appliance-mysql-1 mariadb -uroot -proot -e \
  "CREATE DATABASE openemr CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci;"
time docker exec -i appliance-mysql-1 mariadb -uroot -proot openemr < /mnt/docker/migration/openemr-mb4.sql
```

Expect minutes, not hours (a ~5 GB dump loads in under five minutes on gp3-class storage). If it errors, capture the statement, fix at the dump level, `DROP DATABASE` and reload clean — never patch a half-loaded database.

```
docker exec -i appliance-mysql-1 mariadb -uroot -proot -e \
  "CREATE USER 'openemr'@'%' IDENTIFIED BY '<pass from sqlconf>';
   GRANT ALL PRIVILEGES ON openemr.* TO 'openemr'@'%'; FLUSH PRIVILEGES;"
```

(Grants live outside the database and survive any later DROP/reload.)

Seed the sites directory. Use the bind mount path, not the volume's `Mountpoint`: Docker mounts that only while a container is using it, so files written there beforehand would never be seen.

```
APPSITE=/opt/appliance/backups/in/site
tar xzf /mnt/docker/migration/openemr-sites.tar.gz -C $APPSITE

cat $APPSITE/default/docker-version                       # marker intact
grep -E "\\\$(host|login|dbase)" $APPSITE/default/sqlconf.php
ls $APPSITE/default/documents | head                      # patient documents present
diff <(find $SITEVOL -type f | sed "s|$SITEVOL||" | sort) \
     <(find $APPSITE -type f | sed "s|$APPSITE||" | sort)  # expect empty
```

Ownership from tar's preservation is sufficient — the entrypoint chowns the tree to its web user and normalizes permissions on every start.

Turn off the background services in this copy **before the app first starts**:

```
docker exec appliance-mysql-1 mariadb -uroot -proot openemr -e \
  "UPDATE background_services SET active = 0;"
```

The copy has the practice's real settings, and any logged-in browser tab runs these services. Left on, the copy can download and acknowledge incoming Direct messages, which the live site then never gets, and send queued email and claims a second time. For the same reason, do not send anything or save **Administration > Config** while testing in the copy: saving Config can turn a service back on.

First app start, watched live:

```
docker compose up -d openemr
docker compose logs -f openemr
```

**Good boot:** the entrypoint finds the configured site and says nothing about installing or upgrading — the silence is the success — then runs its permission sweep and prints `Starting Apache!`. **Bad boot — stop immediately:** anything about setup, site creation, or `Upgrade detected`.

### A7. Verify before declaring Hop A done

Database level:

```
docker exec appliance-mysql-1 mariadb -uroot -proot -N openemr -e "
SELECT @@version, @@character_set_server;
SELECT table_collation, COUNT(*) FROM information_schema.tables
 WHERE table_schema='openemr' AND table_type='BASE TABLE' GROUP BY table_collation;  -- exactly one row: utf8mb4_general_ci
SELECT COUNT(*) FROM information_schema.columns
 WHERE table_schema='openemr' AND character_set_name LIKE 'utf8mb3%';  -- 0
SELECT 'patient_data', COUNT(*) FROM patient_data UNION ALL
SELECT 'form_encounter', COUNT(*) FROM form_encounter UNION ALL
SELECT 'documents', COUNT(*) FROM documents;"                   -- match your A2 baseline
```

Application level, on the side port (`https://<instance>:8443`). On AWS the side port is **not reachable by default** — and since this staging copy holds live PHI, prefer an SSH tunnel (`ssh -L 8443:localhost:8443 user@instance`, then browse `https://localhost:8443`) over opening the security group. Expect a self-signed certificate warning (DOMAIN is commented out — this is correct at this stage).

Log in with real credentials: open a patient chart (one with accented or non-Latin names if any exist — mojibake here means a transcoding error in A2, not a display bug), open a stored document, run one report, and check the billing screens.

## Cutover and Hop B

Two ordering rules govern everything:

* **The legacy site stops before the final dump.** Anything saved after that dump would be missing from the new stack, with no warning.
* **The final sync happens before Hop B.** A dump from the legacy stack is old-schema; loading it after the upgrade would destroy the upgrade.

So the practice is down from C1 until C5 finishes: a dump, a load, the upgrade and your checks. **Rehearse first and time it.** Run C2 through C4 once while the legacy site is still serving, then start again at C1 for the real cutover. C2 resets the new stack, so the rehearsal leaves nothing behind. It also turns the background services off, in the rehearsal and in the real cutover; only C5 turns them back on. For the ~5 GB validation database, a rehearsed sync took ~15 minutes and the upgrade ~4 minutes before Apache started. Book the window from your own rehearsal, not from those numbers.

### C1. Idle check, then stop the legacy site

```
docker exec lightsail-mysql-1 mysql -uroot -p<rootpw> -N openemr -e \
  "SELECT MAX(id) FROM log; SELECT MAX(date) FROM form_encounter;"
```

Run it twice, a few minutes apart, to see whether anyone is still working. If `log` advances, inspect before concluding someone is: the `comments` column is base64 — decode a sample. An abandoned browser tab generates hours of `dated_reminders` polling and ends in a forced-timeout logout; that is idle in fact despite the row count.

Then stop the legacy application. Its database stays up for the dump:

```
docker update --restart unless-stopped lightsail-openemr-1 lightsail-mysql-1
docker compose -p lightsail stop openemr
```

The `docker update` first matters because the legacy compose sets `restart: always`, and an *always*-container that was manually stopped **resurrects on daemon restart** — a 3 AM host reboot would bring the old stack back up to fight the new one for ports 80/443. `unless-stopped` stays down.

**Until users are on the new stack, you can back out with nothing lost:** `docker compose -p lightsail start`.

### C2. Final sync

Always do this, even if nothing seems to have changed. Remove the new application container first, so it cannot write while you replace its data and Hop B starts from a clean one:

```
cd /mnt/docker/migration/appliance
docker compose rm -sf openemr
```

1. Repeat A2's dump to a fresh file, and A4's `sed` and all three checks on a copy of it.
2. Reload the database: readiness poll, `DROP DATABASE openemr;`, then A6's `CREATE DATABASE` and load. The grants survive.
3. Save the practice's background service settings for C5, then turn the services off in the new stack, as in A6. Your test login in C4 would otherwise collect Direct messages that are lost if you then back out.

```
docker exec lightsail-mysql-1 mysql -uroot -p<rootpw> -N openemr -e \
  "SELECT CONCAT('UPDATE background_services SET active = ', active, ' WHERE name = ', QUOTE(name), ';')
   FROM background_services;" > /mnt/docker/migration/services.sql &&
docker exec appliance-mysql-1 mariadb -uroot -proot openemr -e \
  "UPDATE background_services SET active = 0;"
cat /mnt/docker/migration/services.sql       # one UPDATE per service
```

4. Replace the sites tree with an exact copy, which also puts the old version marker back:

```
set -o pipefail
SITEVOL=$(docker volume inspect lightsail_sitevolume -f '{{.Mountpoint}}')
APPSITE=/opt/appliance/backups/in/site
find $APPSITE -mindepth 1 -delete
tar cf - -C $SITEVOL . | tar xf - -C $APPSITE
diff <(find $SITEVOL -type f | sed "s|$SITEVOL||" | sort) \
     <(find $APPSITE -type f | sed "s|$APPSITE||" | sort)  # expect empty
```

5. Compare row counts between the two databases. With the legacy site stopped they must match exactly.

### C3. Hop B rollback point

```
set -o pipefail
docker exec appliance-mysql-1 mariadb-dump -uroot -proot \
  --single-transaction --routines --triggers --events openemr | gzip \
  > /mnt/docker/migration/openemr-hopA-verified.sql.gz && echo dump ok
zcat /mnt/docker/migration/openemr-hopA-verified.sql.gz | tail -1     # expect "Dump completed"
```

Do not continue without both lines. Without `pipefail`, a failed dump still leaves a valid but useless `.gz`.

### C4. Hop B — on the side ports

```
sed -i 's|image: openemr/openemr:[^ ]*|image: openemr/openemr:<current>|' docker-compose.yml
grep 'image: openemr/' docker-compose.yml       # confirm the new tag
docker compose up -d openemr
docker compose logs -f openemr
```

What to expect: the pull, then `check_upgrade()` sees the image marker above the site marker and runs the `fsupgrade` chain — `sql_upgrade` stepping through every intermediate release. Two things about how this *looks*:

* **It is long and it is quiet.** A multi-major upgrade on a ~5 GB database ran ~4 minutes before Apache in the validation run, and a nearly empty test database took about as long (the 8.4.x entrypoint prints `[TIMING]` lines — a normal non-upgrade boot is ~10 s for comparison). Individual ALTERs on large tables sit silent for a minute or more. Silence with the container Up is work.
* **It looks like a loop and usually isn't.** The chain prints a near-identical block per version plus walls of `Skipping section #IfMissingColumn ...` lines — that is the idempotent-upgrade machinery confirming guards, not repetition. Before concluding it is looping, check `docker inspect -f '{{.RestartCount}}' <container>` and grep-count a chain line that should appear once. (And if it genuinely did re-run: the upgrade SQL's guards make second passes skip what the first applied — it is not corrupting anything.)

As of 8.4.0, the upgrade scripts abort loudly on failure rather than continuing past errors. Wait for `Starting Apache!`, then verify the destination as well as the journey:

```
docker exec appliance-openemr-1 cat /var/www/localhost/htdocs/openemr/sites/default/docker-version
docker exec appliance-openemr-1 cat /root/docker-version            # the two must now be EQUAL
docker exec appliance-mysql-1 mariadb -uroot -proot -N openemr -e "SELECT v_major, v_minor, v_patch, v_database FROM version;"
docker exec appliance-openemr-1 grep '\$v_database' /var/www/localhost/htdocs/openemr/version.php
```

**The markers are the proof the upgrade finished**: the site marker is written last, after every step has succeeded, and equal markers mean restarts are now inert. `v_database` must also equal the value in `version.php`, but do not rely on it alone, because it reaches its final value early, while later steps are still running.

The upgrade can add background services that are already on: a site older than 7.0.2 gets `Email_Service` this way. **Before you log in**, add those to the settings saved in C2, then turn everything off again:

```
docker exec appliance-mysql-1 mariadb -uroot -proot -N openemr -e \
  "SELECT CONCAT('UPDATE background_services SET active = 1 WHERE name = ', QUOTE(name), ';')
   FROM background_services WHERE active = 1;" >> /mnt/docker/migration/services.sql &&
docker exec appliance-mysql-1 mariadb -uroot -proot openemr -e \
  "UPDATE background_services SET active = 0;"
```

The `&&` in C2 and here leaves the services on if their settings could not be saved. If you see an error, fix it and run the block again before logging in.

Then log in on the side port once more.

If Hop B fails, bring the practice back first: `docker compose -p lightsail start`. The legacy stack is unchanged, and nothing has been entered in the new one. Then stop the new service and investigate; to retry, start again at C1.

### C5. The flip

```
# 1. Stop the rest of the legacy stack.
docker compose -p lightsail stop
```

Use **`stop`, never `down`**, at cutover: `stop` leaves the containers whole, so rollback is to stop the new `openemr` service and run `docker compose -p lightsail start` — seconds, no recreation. Once the background services are back on (step 2 below) or users have entered data in the new stack, rolling back loses what it has received. (`down` — without `-v`, ever — is for decommission weeks later. These label-based `-p` operations work from any directory under compose v2.)

Now put the practice's real domain and contact email in the commented `DOMAIN` and `EMAIL` lines of `docker-compose.yml`. The example values would make certbot fail and the container loop. If the practice has no domain, leave both lines commented out and drop the last two expressions from the `sed` below.

```
grep -E 'DOMAIN:|EMAIL:' docker-compose.yml       # the real values, not example.org

# 2. Background services back to the practice's own settings, saved in C2 and C4.
docker exec -i appliance-mysql-1 mariadb -uroot -proot openemr < /mnt/docker/migration/services.sql
docker exec appliance-mysql-1 mariadb -uroot -proot openemr -e \
  "SELECT name, active FROM background_services;"     # must match services.sql

# 3. Real ports, DOMAIN back on, recreate.
sed -i 's/"8080:80"/"80:80"/; s/"8443:443"/"443:443"/; s/^\( *\)# DOMAIN:/\1DOMAIN:/; s/^\( *\)# EMAIL:/\1EMAIL:/' docker-compose.yml
docker compose up -d openemr
docker compose logs -f openemr
```

Markers are equal, so no upgrade fires; certbot now has a real port 80 and (if DNS already points at this instance) issues cleanly — the validation run's whole boot was ~10 seconds, certificate included, with renewal scheduled by the image.

**If certbot fails here** (most likely a rate limit from earlier failed attempts): the container will exit and loop. Deploy the parachute — stop the service, re-comment DOMAIN/EMAIL, `up -d`: the practice is live on the self-signed certificate within a minute, fully functional, only the browser warning differs. Uncomment the same two lines and recreate an hour later.

### C6. Confirm from the outside

`https://<real domain>` from a machine off the instance: certificate, login page rendering the practice's name (that title comes from the migrated database — seeing it is itself a verification), real login if you hold credentials. Then have the practice do a clinical click-through — chart, stored document, billing — at first opportunity, and give them the triage frame: data-shaped oddities (missing values, wrong characters/dates) point at the migration and get checked against the intact legacy copy; behavior-shaped ones (UI, moved features) are almost certainly the several major versions of application change that just landed, not migration damage.

## Close-out

**Immediately (same night):**

* **Post-flip dump, off-box.** Until a backup job exists, it is the only copy of the upgraded database anywhere.
* **Replace — do not merely disable — the legacy backup cron.** Two reasons it must not keep running: its stage 1 greps `docker ps` for any container matching `mysql` and will `docker exec` into your *new* database container (where its wrapper script does not exist); worse, its stage 2 would keep "backing up" the frozen legacy volumes with healthy-looking timestamps while `remove-all-but-n-full` ages out the chains that hold the real pre-migration state — a healthy-looking backup of the wrong thing. But plain disabling leaves the instance with zero automated backups, so replace the script body with an interim that is correct for the new stack:

```bash
#!/bin/bash
# Interim post-migration backup: dumps the new DB, ships via duplicity.
# Replace with the appliance backup tooling when convenient.
set -e
STAGING=/mnt/docker/migration/nightly
mkdir -p $STAGING
docker exec appliance-mysql-1 mariadb-dump -uroot -proot \
  --single-transaction --routines --triggers --events openemr > $STAGING/openemr-nightly.sql
# duplicity does not follow symlinks, and /opt/appliance may be one.
SITES=$(readlink -f /opt/appliance/backups/in/site)

if [[ -f /root/cloud-backups-enabled ]]; then
  S3=$(cat /root/.cloud-s3.txt)
  KMS=$(cat /root/.cloud-kms.txt)
  PASSPHRASE=$(aws s3 cp s3://$S3/Backup/passphrase.txt - --sse aws:kms --sse-kms-key-id $KMS)
  export PASSPHRASE
  TARGET=boto3+s3://$S3/Backup/appliance
  ENCRYPTION=
else
  # On this instance only: copy it elsewhere yourself.
  mkdir -p /root/backups/appliance
  TARGET=file:///root/backups/appliance
  ENCRYPTION=--no-encryption
fi

duplicity $ENCRYPTION --full-if-older-than 9D --include $STAGING --include $SITES \
  --exclude '**' / $TARGET

# Stop here, before old backups are pruned, if no patient documents are in the archive.
echo "Patient documents in the archive:"
duplicity list-current-files $ENCRYPTION $TARGET | grep -cE '/documents/(.*/)?[0-9]+/.'

duplicity remove-all-but-n-full 2 --force $TARGET
```

  Details that matter, each learned the hard way:
  * **Dump raw, not gzipped.** Gzip output is not rsyncable — a few changed rows shift every later byte and duplicity ships ~the whole file nightly (a ~450 MB "incremental" of a quiet night, observed). Raw .sql deltas down to what actually changed; duplicity's gpg stage compresses each volume anyway, and a restore loses the gunzip step. Budget staging disk at database size. (Second-best: `gzip --rsyncable`.)
  * **The target nests under `Backup/`** because the CloudFormation `WebserverRole` allows `s3:PutObject` on `Backup/*` only — a sibling prefix gets AccessDenied. Prefix separation inside `Backup/` is sufficient: duplicity retention is per-target-URL and never evaluates the legacy chains sitting above it (nor vice versa), so the final pre-migration archives age on *your* schedule.
  * **No key setup is needed** — the exported PASSPHRASE puts duplicity in symmetric-gpg mode, the same mechanism the legacy chain used; a new prefix inherits it with zero keyring work.
  * **The recovery stack cannot restore these archives.** It expects the appliance's own backup format. Until you have moved to that tooling, recovery means launching a new stack and loading the dump and `sites/` tree by hand.
  * **Without S3, the backups stay on the instance.** The script then writes to `/root/backups/appliance`, next to the legacy chain. Copy them somewhere else.
  * **Run it once by hand** and confirm a full lands in the target before trusting the night. The count of patient documents it prints must be close to what `find /opt/appliance/backups/in/site/*/documents | grep -cE '/documents/(.*/)?[0-9]+/.'` prints. If the count is 0, the script stops with an error: the archive has the database but no documents. Also run `find /opt/appliance/backups/in/site/*/documents -type l`, which must print nothing: duplicity saves a symlink but not the files it points to, so back those up separately.
* Verify the migration artifacts (legacy dump, hopA dump, post-flip dump, sites tarball) are off-box, then delete the uncompressed working copies to reclaim disk. Keep the `appliance` project directory: it holds the running stack's compose file.

**Next morning — verify the backup actually ran, in three layers (the logs are the least reliable layer):**

1. *Did cron fire?* Note Ubuntu's crontab runs the dailies as `test -x /usr/sbin/anacron || run-parts ...` — with no anacron installed there is no anacron spool stamp, and `run-parts --report` only logs jobs that print. An empty log grep proves nothing either way.
2. *Did the script succeed?* Fresh timestamp on the staging dump.
3. *Did it land?* New `duplicity-inc.*` + signatures in the S3 prefix, or `duplicity collection-status` showing the chain. **Check the chain, never the cron** — a backup chain can be silently dead for weeks while cron reports success.

**Within days/weeks:**

* [Move to the appliance backup tooling](#moving-to-the-appliance-backup-tooling), and rehearse a restore.
* [Change the database root password](#changing-the-database-root-password) from the package default. Both backup methods store it.
* Close any staging ports opened in the security group; remove any orphaned partial uploads from failed prefix attempts.
* Plan the move to encrypted EBS volumes (copy the pre-migration snapshots with encryption enabled, swap volumes in a maintenance window).
* Pick a legacy decommission date. Until then the stopped stack is your deep rollback. At decommission: `docker compose -p lightsail down` — **never `-v`** — and retain the volumes, the stack's KMS key, and the S3 archives for as long as your records-retention policy requires. Deleting the KMS key renders the retained archives and final snapshots permanently undecryptable, which for a covered entity is a retention violation, not a cleanup step.
* Keep the A2 logical dump permanently, independent of everything else.

## Moving to the appliance backup tooling

Do this once the new stack has settled. Until then your backups cannot be restored by the recovery stack.

1. **Get a second copy of this repository.** Do not pull in the old one, which holds your legacy compose file.

   ```
   git clone --single-branch https://github.com/openemr/openemr-devops.git /root/openemr-devops-current
   ```

2. **Install the backup agent** as the appliance's `launch.sh` does, then run a first backup:

   ```
   cd /root/openemr-devops-current/utilities/mariadb-backup-manager
   chmod a+x *.sh
   ./install.sh -p appliance --cycles 2 --incrementals 6
   ./backup.sh
   ls /opt/appliance/backups/in/mysql       # expect a .gz and a .manifest
   ```

   The agent lives inside the database container. Rerun `install.sh` whenever that container is recreated.

3. **Move the legacy archives out of the way (S3 stacks).** The appliance script writes to `Backup/` itself, where the legacy chains are. Left there, each new full backup deletes an old legacy one. And if the last legacy full is under seven days old, duplicity refuses to add to it, because the source directory differs, and nothing is backed up at all.

   ```
   S3=$(cat /root/.cloud-s3.txt); KMS=$(cat /root/.cloud-kms.txt)
   aws s3 mv s3://$S3/Backup/ s3://$S3/Backup/legacy/ --recursive \
     --exclude '*' --include 'duplicity-*' --sse aws:kms --sse-kms-key-id $KMS --dryrun
   ```

   Check that the list holds only `duplicity-*` files, then run it again without `--dryrun`. Leave `passphrase.txt` where it is: old and new archives both need it.

4. **Replace the interim cron script**, pointing it at the second copy:

   ```
   sed 's|/root/openemr-devops/|/root/openemr-devops-current/|' \
     /root/openemr-devops-current/packages/appliance/backup.sh > /etc/cron.daily/duplicity-backups
   chmod 755 /etc/cron.daily/duplicity-backups
   /etc/cron.daily/duplicity-backups
   ```

   Confirm that a full backup lands, then rehearse a restore into a recovery stack before you rely on it.

## Changing the database root password

Both the interim script and the backup agent keep their own copy of this password, so changing it only in the database stops the backups.

1. Change it in the database:

   ```
   docker exec -it appliance-mysql-1 mariadb -uroot -p -e \
     "ALTER USER 'root'@'%' IDENTIFIED BY '<new>', 'root'@'localhost' IDENTIFIED BY '<new>';"
   ```

2. Put the new password in `/mnt/docker/migration/appliance/docker-compose.yml`, in both `MYSQL_ROOT_PASSWORD` (the `mysql` service) and `MYSQL_ROOT_PASS` (the `openemr` service), then recreate the containers:

   ```
   cd /mnt/docker/migration/appliance
   docker compose up -d
   ```

3. Update the backup you are using:
   * **Interim script:** replace `-proot` in `/etc/cron.daily/duplicity-backups`, and make the file readable by root only (`chmod 700`).
   * **Appliance tooling:** reinstall the agent, which reads the new password from the recreated container, and check the database backup by itself:

     ```
     cd /root/openemr-devops-current/utilities/mariadb-backup-manager
     ./install.sh -p appliance --cycles 2 --incrementals 6
     ./backup.sh
     ls -lt /opt/appliance/backups/in/mysql/*.manifest | head -n 1   # must be from just now
     ```

     The cron script carries on when the database backup fails, so a new archive alone does not prove that it worked. A failed run also leaves a `.gz`; only a good one updates the `.manifest`.
4. Run `/etc/cron.daily/duplicity-backups` by hand and confirm that a new archive lands.

## Support

Ask on the OpenEMR [forums](https://community.open-emr.org/) or Slack before improvising on a live practice. If you run this migration, please report anything that differed from the above so this document stays validated.
