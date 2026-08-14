\set ON_ERROR_STOP on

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
ALTER DATABASE postgis
    SET search_path TO "$user", public, tiger;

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
