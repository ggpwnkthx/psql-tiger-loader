\set ON_ERROR_STOP on

DO $$
DECLARE
    v_state_count bigint;
    v_zcta_count bigint;
    v_missing text;
BEGIN
    SELECT count(*)
    INTO v_state_count
    FROM tiger_data.state_all;

    IF v_state_count <> 56 THEN
        RAISE EXCEPTION
            'Expected 56 TIGER state/state-equivalent records; found %.',
            v_state_count;
    END IF;

    SELECT count(*)
    INTO v_zcta_count
    FROM tiger_data.zcta5_all;

    IF v_zcta_count = 0 THEN
        RAISE EXCEPTION 'tiger_data.zcta5_all is empty.';
    END IF;

    WITH required(suffix) AS (
        VALUES
            ('addr'),
            ('edges'),
            ('faces'),
            ('featnames'),
            ('place'),
            ('cousub')
    ),
    missing AS (
        SELECT
            s.stusps,
            r.suffix
        FROM tiger_data.state_all AS s
        CROSS JOIN required AS r
        WHERE pg_catalog.to_regclass(
            pg_catalog.format(
                '%I.%I',
                'tiger_data',
                pg_catalog.lower(s.stusps) || '_' || r.suffix
            )
        ) IS NULL
    )
    SELECT pg_catalog.string_agg(
               pg_catalog.format('%s_%s', stusps, suffix),
               ', '
               ORDER BY stusps, suffix
           )
    INTO v_missing
    FROM missing;

    IF v_missing IS NOT NULL THEN
        RAISE EXCEPTION 'Missing state TIGER tables: %', v_missing;
    END IF;
END
$$;

-- Test the built-in normalizer.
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

-- Test address_standardizer integration.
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

-- This address is used by the PostGIS Geocode documentation.
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1
        FROM tiger.geocode(
            '31 - 37 Stewart Street, Boston, MA 02116',
            1
        )
    ) THEN
        RAISE EXCEPTION 'Forward geocoder smoke test returned no result.';
    END IF;
END
$$;

SELECT
    g.rating,
    tiger.pprint_addy(g.addy) AS matched_address,
    public.ST_X(g.geomout) AS longitude,
    public.ST_Y(g.geomout) AS latitude
FROM tiger.geocode(
    '31 - 37 Stewart Street, Boston, MA 02116',
    1
) AS g;
