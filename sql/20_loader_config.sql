\set ON_ERROR_STOP on

\if :{?staging_fold}
\else
    \echo 'ERROR: setup.sh must pass -v staging_fold=/path/to/tiger-data'
    \quit 3
\endif

BEGIN;

-- Pin the installation to the TIGER/Line vintage supported by the Azure
-- PostgreSQL 18 PostGIS 3.6.1 package.
UPDATE tiger.loader_variables
SET
    tiger_year   = '2025',
    website_root = 'https://www2.census.gov/geo/tiger/TIGER2025',
    staging_fold = :'staging_fold';

-- ZCTA5 is not required for normal forward geocoding, but Reverse_Geocode
-- can use it to supply ZIP codes when road data has no ZIP.
UPDATE tiger.loader_lookuptables
SET load = true
WHERE table_name = 'zcta520';

-- These census/statistical layers are not used by the TIGER address geocoder.
-- Keeping them disabled avoids unnecessary download, storage, and index I/O.
UPDATE tiger.loader_lookuptables
SET load = false
WHERE lookup_name IN ('tract', 'bg', 'tabblock20');

COMMIT;

DO $$
DECLARE
    v_year text;
    v_root text;
BEGIN
    SELECT tiger_year, website_root
    INTO v_year, v_root
    FROM tiger.loader_variables;

    IF v_year <> '2025' THEN
        RAISE EXCEPTION 'Unexpected TIGER year: %', v_year;
    END IF;

    IF v_root <> 'https://www2.census.gov/geo/tiger/TIGER2025' THEN
        RAISE EXCEPTION 'Unexpected TIGER website root: %', v_root;
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM tiger.loader_lookuptables
        WHERE table_name = 'zcta520'
          AND load
    ) THEN
        RAISE EXCEPTION 'ZCTA5 loading was not enabled.';
    END IF;
END
$$;

SELECT
    tiger_year,
    website_root,
    staging_fold
FROM tiger.loader_variables;
