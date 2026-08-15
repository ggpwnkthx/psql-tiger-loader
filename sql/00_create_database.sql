\set ON_ERROR_STOP on

-- PGDATABASE is the target database. setup.sh connects this script to ADMIN_DB
-- because CREATE DATABASE cannot run while connected to a database that does
-- not exist yet.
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

-- CREATE DATABASE cannot run inside an explicit transaction block.
SELECT pg_catalog.format(
           'CREATE DATABASE %I WITH OWNER %I TEMPLATE template0 ENCODING %L',
           :'target_database',
           current_user,
           'UTF8'
       )
WHERE NOT EXISTS (
    SELECT 1
    FROM pg_catalog.pg_database
    WHERE datname = :'target_database'
)
\gexec