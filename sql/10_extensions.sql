\set ON_ERROR_STOP on

-- psql uses PGDATABASE as the target connection database. Import it as a psql
-- variable as well so database-scoped DDL never depends on a hard-coded name.
\getenv target_database PGDATABASE

\if :{?target_database}
    SELECT pg_catalog.nullif(:'target_database', '') IS NOT NULL AS pgdatabase_valid
    \gset
\else
    \set pgdatabase_valid false
\endif

\if :pgdatabase_valid
\else
    \echo 'ERROR: PGDATABASE must name the target database.'
    \quit 3
\endif

SELECT current_database() = :'target_database' AS pgdatabase_matches_connection
\gset

\if :pgdatabase_matches_connection
\else
    \echo 'ERROR: current database does not match PGDATABASE.'
    \quit 3
\endif

BEGIN;

CREATE EXTENSION IF NOT EXISTS postgis;
CREATE EXTENSION IF NOT EXISTS fuzzystrmatch;
CREATE EXTENSION IF NOT EXISTS postgis_tiger_geocoder;

-- Optional to the core TIGER geocoder, but required for
-- tiger.pagc_normalize_address(), which is included in this setup.
CREATE EXTENSION IF NOT EXISTS address_standardizer;

-- Older TIGER loader releases do not reliably create this schema themselves.
CREATE SCHEMA IF NOT EXISTS tiger_data AUTHORIZATION CURRENT_USER;

COMMIT;

-- Make the tiger functions available to ordinary sessions while retaining
-- "$user" and public ahead of tiger in the search path.
SELECT pg_catalog.format(
           'ALTER DATABASE %I SET search_path TO "$user", public, tiger',
           :'target_database'
       )
\gexec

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

-- Verify the extension's packaged address normalization before downloading data.
SELECT
    n.address,
    n.streetname,
    n.streettypeabbrev,
    n.zip
FROM tiger.normalize_address(
    '1 Devonshire Place, Boston, MA 02109'
) AS n;