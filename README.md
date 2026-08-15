# Azure PostgreSQL 18 PostGIS TIGER/Line Geocoder Loader

This project bootstraps a **PostGIS TIGER geocoder database on Azure Database for PostgreSQL – Flexible Server v18** and loads the **U.S. Census TIGER/Line 2025** address dataset.

It is intended as an installation and refresh utility, not as a long-running application service. Run the container against an Azure PostgreSQL 18 server, let it create and populate the database named by `PGDATABASE`, then connect your applications or SQL clients to that database and call the PostGIS TIGER geocoding functions.

## What this loader installs

The setup creates the database named by `PGDATABASE` when it does not already exist and enables these extensions:

- `postgis`
- `fuzzystrmatch`
- `postgis_tiger_geocoder`
- `address_standardizer`

It then loads:

- nationwide TIGER lookup data;
- ZCTA5 data used by TIGER reverse-geocoding ZIP fallback; and
- state/state-equivalent TIGER geocoder tables for all 56 entries published through `tiger_data.state_all`.

The loader intentionally leaves Census tract, block group, and tabulation-block layers disabled because they are not required by the TIGER address geocoder.

This project is for **U.S. TIGER/Line geocoding only**. It does not add Canadian, Mexican, or other international address data.

## Repository layout

```text
.
├── Dockerfile
├── README.md
├── setup.sh
└── sql
    ├── 00_create_database.sql
    ├── 10_extensions.sql
    ├── 20_loader_config.sql
    ├── 30_post_load.sql
    └── 40_smoke_test.sql
```

The SQL files handle database bootstrap, extension creation, TIGER loader configuration, post-load maintenance, and smoke tests. `setup.sh` coordinates those steps with Census downloads and state imports.

## Prerequisites

Before running the loader, make sure you have:

- an **Azure Database for PostgreSQL – Flexible Server running PostgreSQL 18**;
- Docker on a host that can reach the Azure server;
- a PostgreSQL role that can create the target database named by `PGDATABASE`, create the required allowlisted extensions, and create/load objects in that database;
- enough Azure database storage for a nationwide TIGER dataset;
- persistent local/container storage for downloaded Census archives and run logs; and
- outbound network access to the Azure PostgreSQL endpoint and Census data services.

For the initial installation, use the Azure server administrator or another appropriately privileged role.

### Azure extension allowlist

Azure Flexible Server must allow these extensions through the `azure.extensions` server parameter:

```text
postgis,fuzzystrmatch,postgis_tiger_geocoder,address_standardizer
```

The loader checks this parameter during preflight and stops before creating the database if any required extension is missing.

Changing `azure.extensions` is an Azure resource configuration task; it cannot be changed by this container through a normal PostgreSQL connection.

The installed `postgis_tiger_geocoder` extension must be version **3.6.1 or newer**, because this project loads TIGER/Line 2025 data.

### Network access

The Docker host must be able to reach:

- the Azure Flexible Server on TCP 5432, unless you use a different PostgreSQL port;
- `www2.census.gov` over HTTPS for TIGER downloads; and
- `ftp2.census.gov` over TCP 21 only when the Census HTTPS service returns its known rejection page and the loader has to use the official FTP fallback.

Use the appropriate Azure firewall rule, private endpoint, or VNet path for the database connection.

## Quick start

### 1. Build the image

From the repository root:

```bash
docker build -t azure-tiger-geocoder:2025 .
```

The image is based on PostgreSQL 18 and includes the PostgreSQL client, `shp2pgsql`, `aria2c`, `wget`, `unzip`, CA certificates, and the setup scripts.

### 2. Configure authentication

A PostgreSQL password file is preferred over placing a password directly in the container environment.

Create a local `.pgpass` file:

```text
YOUR_SERVER.postgres.database.azure.com:5432:*:YOUR_ADMIN_USER:YOUR_PASSWORD
```

Protect it:

```bash
chmod 0600 .pgpass
```

### 3. Run the loader

```bash
docker run --rm \
  --name tiger-loader \
  -e PGHOST="YOUR_SERVER.postgres.database.azure.com" \
  -e PGUSER="YOUR_ADMIN_USER" \
  -e PGDATABASE="postgis" \
  -e PGPASSFILE="/run/secrets/pgpass" \
  -v "$PWD/.pgpass:/run/secrets/pgpass:ro" \
  -v tiger-data:/data/tiger \
  azure-tiger-geocoder:2025
```

The container entrypoint runs the complete setup automatically. There are no positional command-line arguments and there is no state-selection option: this bundle loads the full nationwide dataset.

If you cannot use a password file, `PGPASSWORD` is supported as a fallback:

```bash
docker run --rm \
  --name tiger-loader \
  -e PGHOST="YOUR_SERVER.postgres.database.azure.com" \
  -e PGUSER="YOUR_ADMIN_USER" \
  -e PGDATABASE="postgis" \
  -e PGPASSWORD="YOUR_PASSWORD" \
  -v tiger-data:/data/tiger \
  azure-tiger-geocoder:2025
```

Prefer `PGPASSFILE` when possible because environment variables are easier to expose through process and container inspection.

## Configuration

The loader is configured entirely through environment variables.

| Variable | Required | Default | Purpose |
|---|---:|---|---|
| `PGHOST` | Yes | none | Azure PostgreSQL server hostname. |
| `PGPORT` | No | `5432` | PostgreSQL port. |
| `PGUSER` | Yes | none | Role used for bootstrap and loading. |
| `PGPASSFILE` | One auth method required | none | Preferred libpq password file. |
| `PGPASSWORD` | One auth method required | none | Password fallback when `PGPASSFILE` is not used. |
| `PGDATABASE` | No | `postgis` | Target database to create, configure, and load. |
| `ADMIN_DB` | No | `postgres` | Existing database used only for server checks and `CREATE DATABASE`. |
| `PGSSLMODE` | No | `verify-full` | libpq TLS mode. |
| `PGSSLROOTCERT` | No | `system` | CA trust source used by libpq. |
| `PGCONNECT_TIMEOUT` | No | `20` | PostgreSQL connection timeout in seconds. |
| `TIGER_DATA_DIR` | No | `/data/tiger` | Persistent download, generated-script, scratch, and log root. |
| `TIGER_LOG_DIR` | No | `$TIGER_DATA_DIR/logs` | Optional override for persistent run logs. |

The target database is controlled by `PGDATABASE` and defaults to `postgis`. The TIGER vintage is intentionally fixed at `2025`.

`DOWNLOAD_WORKERS` and `STATE_WORKERS` are not supported tuning variables. Download and import concurrency are selected automatically.

## TLS behavior

The secure defaults are:

```text
PGSSLMODE=verify-full
PGSSLROOTCERT=system
```

With PostgreSQL 18 libpq, `sslrootcert=system` uses the operating-system CA trust store and performs hostname verification.

If your environment requires a specific CA file, mount it into the container and set `PGSSLROOTCERT` to that path. Avoid weakening `PGSSLMODE` unless you have a controlled reason to do so.

## What happens during a run

`setup.sh` executes seven high-level phases:

1. **Preflight** — verifies required tools, authentication, PostgreSQL major version 18, and the Azure extension allowlist.
2. **Database bootstrap** — creates the `PGDATABASE` target if necessary, creates the extensions, verifies the TIGER geocoder extension version, and configures TIGER/Line 2025.
3. **Nation data** — generates and runs the PostGIS nation loader for national lookup tables and ZCTA5.
4. **State archive prefetch** — generates state loader scripts, reuses cached Census files, downloads missing archives, and validates download results.
5. **State imports** — loads incomplete states with bounded parallel `shp2pgsql`/COPY streams.
6. **Post-load maintenance** — installs any missing geocoder indexes and refreshes parent-table statistics.
7. **Validation** — verifies the nationwide structure and runs normalization and forward-geocoding smoke tests.

A successful run ends with a summary containing the state/state-equivalent count, ZCTA5 row count, and detailed log path.

## Persistent data and logs

Mount `/data/tiger` on persistent storage. The loader uses it for:

```text
/data/tiger/
├── generated/   # PostGIS-generated and optimized loader scripts
├── logs/        # Complete run transcripts
├── temp/        # Temporary extraction/work directories
└── www2.census.gov/...  # Cached Census archives and .not-found markers
```

Persistence is important because a nationwide load downloads many Census archives. Reusing the volume allows later runs to reuse valid downloads and skip states that are already complete.

### Progress output

Container stdout/stderr is intentionally concise. Follow it with:

```bash
docker logs -f tiger-loader
```

It reports phase transitions, download heartbeats and validation progress, state completion, and the final summary.

### Detailed logs

Every run writes the complete command and subprocess transcript to:

```text
/data/tiger/logs/tiger-loader-YYYYMMDDTHHMMSSZ-PID.log
```

`/data/tiger/logs/latest.log` is a best-effort symlink to the newest run.

While the container is running:

```bash
docker exec -it tiger-loader \
  tail -f /data/tiger/logs/latest.log
```

Detailed logs can be large on a fresh nationwide load, so include the persistent volume in your normal retention and housekeeping plan.

## Download behavior

The fast download path uses a single `aria2c` manager with adaptive concurrency:

```text
--optimize-concurrent-downloads=2:4
--max-concurrent-downloads=16
--split=1
--max-connection-per-server=1
```

The 16-download value is a safety ceiling, not a fixed worker count.

After the bulk transfer, the loader checks every archive reference. Items that cannot be classified safely are retried through a stricter `wget` path.

### Census HTTPS fallback

Census HTTPS can occasionally return an HTTP 200 response containing a small rejection HTML page instead of the requested ZIP file. When the loader recognizes that condition, it retries the same object through the Census anonymous FTP service and validates the resulting ZIP before accepting it.

The loader otherwise fails closed:

- valid cached ZIPs are reused;
- corrupt or incomplete ZIPs are rejected;
- confirmed Census HTTP 404 responses are treated as unpublished objects;
- DNS, TLS, timeout, HTTP 5xx, FTP, and unrelated network failures are fatal.

### Confirmed 404 cache

Some TIGER relationship files legitimately do not exist for some states or territories even though the PostGIS-generated loader references them.

For a confirmed Census HTTP 404, the loader writes a small `.not-found` marker next to the expected ZIP path. Later runs reuse that negative result instead of requesting the same unpublished object again.

A missing local ZIP without a matching confirmed-404 marker is treated as an error.

## Parallel state imports

State imports are parallelized conservatively.

The loader calculates the state worker count as the minimum of:

- available container CPUs;
- current PostgreSQL connection headroom, while reserving eight slots; and
- a hard ceiling of four concurrent state workers.

States with more archive references are scheduled first to reduce end-of-run tail time.

Before any parallel worker starts, each generated PostGIS state script is validated to ensure its `tiger_staging` and `tiger_data` table names are state-prefixed. Each active state gets its own extraction directory under:

```text
/data/tiger/temp/states/<state>/
```

The optimized state script preserves the PostGIS-generated DDL, `shp2pgsql -D`, COPY stream, derived ZIP tables, indexes, constraints, and maintenance steps while removing download, shared-temp cleanup, repeated staging-schema reset, and repeated ZIP-extraction commands that are unsafe or redundant during parallel execution.

State scratch data is deleted after that state loads successfully.

## Reruns and interrupted loads

The loader is designed to be rerunnable against a persistent TIGER volume and an existing target database.

On rerun:

- a complete nation dataset is reused;
- a state with all nine expected state tables is skipped;
- a partially loaded state is removed with the PostGIS-generated state cleanup script and loaded again;
- cached valid Census archives are reused;
- confirmed 404 markers are reused; and
- post-load maintenance and validation run again.

A **partial nation load is not repaired automatically**. If the nation phase was interrupted and only some required nation objects exist, the loader stops. On a new installation, the simplest recovery is normally to recreate the database named by `PGDATABASE` and rerun the loader.

## Verifying the installation manually

Connect to the target database:

```bash
psql \
  "host=YOUR_SERVER.postgres.database.azure.com port=5432 dbname=YOUR_TARGET_DATABASE user=YOUR_ADMIN_USER sslmode=verify-full sslrootcert=system"
```

Check the required extensions:

```sql
SELECT
    e.extname,
    e.extversion
FROM pg_catalog.pg_extension AS e
WHERE e.extname IN (
    'postgis',
    'fuzzystrmatch',
    'postgis_tiger_geocoder',
    'address_standardizer'
)
ORDER BY e.extname;
```

Check nationwide loader counts:

```sql
SELECT
    (SELECT count(*) FROM tiger_data.state_all) AS state_equivalents,
    (SELECT count(*) FROM tiger_data.zcta5_all) AS zcta5_rows;
```

A complete load should report 56 state/state-equivalent rows and a nonzero ZCTA5 row count.

## Using the geocoder

### Normalize an address

```sql
SELECT
    n.address,
    n.streetname,
    n.streettypeabbrev,
    n.location,
    n.stateabbrev,
    n.zip
FROM tiger.normalize_address(
    '1 Devonshire Place, Boston, MA 02109'
) AS n;
```

### Normalize with `address_standardizer`

```sql
SELECT
    n.address,
    n.streetname,
    n.streettypeabbrev,
    n.location,
    n.stateabbrev,
    n.zip
FROM tiger.pagc_normalize_address(
    '1 Devonshire Place, Boston, MA 02109'
) AS n;
```

### Forward geocode an address

```sql
SELECT
    g.rating,
    tiger.pprint_addy(g.addy) AS matched_address,
    public.ST_X(g.geomout) AS longitude,
    public.ST_Y(g.geomout) AS latitude
FROM tiger.geocode(
    '31 - 37 Stewart Street, Boston, MA 02116',
    5
) AS g
ORDER BY g.rating
LIMIT 5;
```

Lower TIGER ratings generally represent better matches. Applications should decide what rating threshold and fallback behavior are acceptable for their use case rather than assuming every returned candidate is equally good.

## Troubleshooting

### `PGHOST` or `PGUSER` is missing

Both are required. Set `PGHOST` to the Azure Flexible Server hostname and `PGUSER` to the installation role.

### Authentication fails

Use a readable `PGPASSFILE` with mode `0600`, or provide `PGPASSWORD`. Confirm that the password-file host, port, and username match the connection settings.

### Required Azure extensions are missing

Add the missing extension names to the Flexible Server `azure.extensions` parameter, wait for the Azure configuration change to finish, and rerun the container.

### The server is not PostgreSQL 18

This bundle deliberately stops when the remote major version is not 18. Use a PostgreSQL 18 Flexible Server for this release.

### `postgis_tiger_geocoder` is too old

TIGER/Line 2025 loading requires `postgis_tiger_geocoder` 3.6.1 or newer. Confirm the extension version available on the Azure PostgreSQL 18 server.

### A state import fails

Inspect `/data/tiger/logs/latest.log` for the underlying `psql`, `shp2pgsql`, download, or extraction error. Fix the cause and rerun. Partial state tables are detected and repaired automatically before that state is attempted again.

### Download failures repeat

Check DNS, outbound HTTPS access, TLS trust, and the detailed log. The FTP fallback is used only for the recognized Census HTTPS rejection response; general network failures remain fatal by design.

### A territory has limited street-number matches

Census does not publish every TIGER relationship file for every geography. The loader tolerates only explicitly confirmed 404s and does not invent missing address ranges. A geography with no published `ADDR` relationship data cannot provide normal TIGER street-number geocoding for those missing ranges.

## Source documentation

- [PostGIS TIGER installation and loading](https://postgis.net/docs/manual-3.6/en/postgis_installation.html)
- [PostGIS `Loader_Generate_Nation_Script`](https://postgis.net/docs/manual-3.6/en/Loader_Generate_Nation_Script.html)
- [PostGIS `Loader_Generate_Script`](https://postgis.net/docs/manual-3.6/Loader_Generate_Script.html)
- [PostGIS 3.6.1 release notes](https://postgis.net/2025/11/PostGIS-3.6.1/)
- [Azure PostgreSQL extension versions](https://learn.microsoft.com/azure/postgresql/extensions/concepts-extensions-by-engine)
- [Azure extension allowlisting](https://learn.microsoft.com/azure/postgresql/extensions/how-to-allow-extensions)
- [PostgreSQL 18 libpq TLS](https://www.postgresql.org/docs/18/libpq-ssl.html)
- [aria2 adaptive concurrency](https://aria2.github.io/manual/en/html/aria2c.html#cmdoption-optimize-concurrent-downloads)
