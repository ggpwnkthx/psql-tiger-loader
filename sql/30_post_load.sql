\set ON_ERROR_STOP on

-- PostGIS recommends running this after loading the requested states.
SELECT tiger.install_missing_indexes();

-- VACUUM cannot run inside an explicit transaction. These parent-table
-- ANALYZE operations refresh the inherited statistics used by geocoder plans.
VACUUM (ANALYZE) tiger.addr;
VACUUM (ANALYZE) tiger.edges;
VACUUM (ANALYZE) tiger.faces;
VACUUM (ANALYZE) tiger.featnames;
VACUUM (ANALYZE) tiger.place;
VACUUM (ANALYZE) tiger.cousub;
VACUUM (ANALYZE) tiger.county;
VACUUM (ANALYZE) tiger.state;
VACUUM (ANALYZE) tiger.zcta5;
VACUUM (ANALYZE) tiger.zip_lookup_base;
VACUUM (ANALYZE) tiger.zip_state;
VACUUM (ANALYZE) tiger.zip_state_loc;
