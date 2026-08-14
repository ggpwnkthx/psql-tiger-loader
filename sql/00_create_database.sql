\set ON_ERROR_STOP on

-- Run while connected to the server's administrative database.
-- CREATE DATABASE cannot run inside an explicit transaction block.

SELECT format(
           'CREATE DATABASE %I WITH OWNER %I TEMPLATE template0 ENCODING %L',
           'postgis',
           current_user,
           'UTF8'
       )
WHERE NOT EXISTS (
    SELECT 1
    FROM pg_catalog.pg_database
    WHERE datname = 'postgis'
)
\gexec
