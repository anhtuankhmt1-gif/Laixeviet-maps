
-- =============================================================================
-- merge_dual_carriageways.sql (v7.0 FULL UNION ALL — Lái Xe Việt)
-- Mục đích: Xuất TOÀN BỘ mạng đường motorway/trunk/primary/secondary để thay thế
-- triệt để lớp đường nền OpenFreeMap (KHÔNG bị 3 đường song song như bản overlay):
--   1. Các cặp đường đôi 1 chiều song song -> gộp thành 1 đường tim (`is_merged_dual = true`).
--   2. Các đoạn đường đơn KHÔNG nằm trong cụm gộp -> giữ nguyên hình học gốc (`is_merged_dual = false`).
--
-- Cách dùng trong repo `anhtuankhmt1-gif/Laixeviet-maps`:
--   1. Ghi đè `.github/workflows/scripts/merge_dual_carriageways.sql`.
--   2. Chạy lại GitHub Actions workflow `build-pmtiles`.
--   3. Sau khi tải `vietnam-merged.pmtiles` mới về app, đổi
--      `ENABLE_FULL_REPLACED_MERGED_ROADS = true` trong `MainMapStyleHelpers.kt`.
-- =============================================================================

CREATE EXTENSION IF NOT EXISTS postgis;

DO $$
BEGIN
    CREATE EXTENSION IF NOT EXISTS postgis_sfcgal;
    RAISE NOTICE 'Đã bật extension postgis_sfcgal -> dùng ST_ApproximateMedialAxis';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'Không có postgis_sfcgal (%) -> sẽ dùng fallback pure PostGIS (ST_LineMerge)', SQLERRM;
END $$;

DO $$
BEGIN
    RAISE NOTICE 'Bắt đầu gộp đường đôi (FULL UNION ALL: motorway/trunk/primary/secondary), eps=35.0m, buffer=19.0m';
END $$;

DROP TABLE IF EXISTS dual_candidates;
CREATE TABLE dual_candidates AS
SELECT
    osm_id,
    COALESCE(NULLIF(TRIM(name), ''), highway || '_' || COALESCE(ref, '')) AS road_key,
    highway,
    ref,
    name,
    oneway,
    ST_Transform(way, 3857) AS geom_3857
FROM planet_osm_line
WHERE highway IN ('motorway', 'trunk', 'primary', 'secondary')
  AND oneway IN ('yes', '1', 'true', '-1')
  AND way IS NOT NULL
  AND ST_Length(ST_Transform(way, 3857)) >= 25.0;

CREATE INDEX idx_dual_candidates_geom ON dual_candidates USING GIST (geom_3857);
CREATE INDEX idx_dual_candidates_key ON dual_candidates (highway, road_key);

-- Lưu lại danh sách osm_id thuộc các cụm đã gộp để loại ra khi ghép đường đơn
DROP TABLE IF EXISTS dual_clustered_members;
CREATE TABLE dual_clustered_members AS
WITH clustered AS (
    SELECT
        c1.osm_id,
        c1.highway,
        c1.road_key,
        c1.name,
        c1.ref,
        c1.geom_3857,
        ST_ClusterDBSCAN(c1.geom_3857, eps := 35.0, minpoints := 2)
            OVER (PARTITION BY c1.highway, c1.road_key) AS cluster_id
    FROM dual_candidates c1
),
valid_clusters AS (
    SELECT highway, road_key, cluster_id
    FROM clustered
    WHERE cluster_id IS NOT NULL
    GROUP BY highway, road_key, cluster_id
    HAVING COUNT(*) >= 2
)
SELECT c.osm_id, c.highway, c.road_key, c.name, c.ref, c.geom_3857, c.cluster_id
FROM clustered c
JOIN valid_clusters v
  ON c.highway = v.highway
 AND c.road_key = v.road_key
 AND c.cluster_id = v.cluster_id;

CREATE INDEX idx_dual_members_osmid ON dual_clustered_members (osm_id);

DROP TABLE IF EXISTS dual_clusters;
CREATE TABLE dual_clusters AS
SELECT
    highway,
    road_key,
    cluster_id,
    MAX(name) AS name,
    MAX(ref) AS ref,
    COUNT(*) AS part_count,
    ST_Union(geom_3857) AS union_geom
FROM dual_clustered_members
GROUP BY highway, road_key, cluster_id;

CREATE INDEX idx_dual_clusters_geom ON dual_clusters USING GIST (union_geom);

DROP TABLE IF EXISTS merged_dual_roads;
CREATE TABLE merged_dual_roads (
    fid bigserial PRIMARY KEY,
    class text,
    name text,
    ref text,
    part_count bigint,
    is_merged_dual boolean,
    geom geometry(Geometry, 4326)
);

DO $$
DECLARE
    has_medial_axis boolean := (to_regprocedure('st_approximatemedialaxis(geometry)') IS NOT NULL);
    rec record;
    corridor geometry;
    center_3857 geometry;
    ok_sfcgal bigint := 0;
    fallback_count bigint := 0;
BEGIN
    IF has_medial_axis THEN
        RAISE NOTICE 'Dùng ST_ApproximateMedialAxis theo từng cluster (có bảo vệ EXCEPTION).';
        FOR rec IN
            SELECT highway, name, ref, part_count, union_geom
            FROM dual_clusters
        LOOP
            center_3857 := NULL;
            BEGIN
                corridor := ST_CollectionExtract(
                    ST_MakeValid(
                        ST_Force2D(
                            ST_SimplifyPreserveTopology(
                                ST_Buffer(rec.union_geom, 19.0, 'endcap=flat join=round'),
                                1.0
                            )
                        )
                    ),
                    3
                );
                IF corridor IS NOT NULL AND NOT ST_IsEmpty(corridor) THEN
                    EXECUTE 'SELECT ST_LineMerge(ST_ApproximateMedialAxis($1))'
                        INTO center_3857
                        USING corridor;
                END IF;
                IF center_3857 IS NULL OR ST_IsEmpty(center_3857) THEN
                    center_3857 := ST_SimplifyPreserveTopology(ST_LineMerge(rec.union_geom), 2.0);
                    fallback_count := fallback_count + 1;
                ELSE
                    ok_sfcgal := ok_sfcgal + 1;
                END IF;
            EXCEPTION WHEN OTHERS THEN
                center_3857 := ST_SimplifyPreserveTopology(ST_LineMerge(rec.union_geom), 2.0);
                fallback_count := fallback_count + 1;
            END;

            IF center_3857 IS NOT NULL AND NOT ST_IsEmpty(center_3857) THEN
                INSERT INTO merged_dual_roads (class, name, ref, part_count, is_merged_dual, geom)
                VALUES (
                    rec.highway,
                    rec.name,
                    rec.ref,
                    rec.part_count,
                    TRUE,
                    ST_Transform(ST_Force2D(center_3857), 4326)
                );
            END IF;
        END LOOP;
        RAISE NOTICE 'Hoàn tất gộp đường đôi: % cụm dùng SFCGAL medial axis, % cụm fallback ST_LineMerge.', ok_sfcgal, fallback_count;
    ELSE
        RAISE NOTICE 'Không có st_approximatemedialaxis(geometry) -> dùng pure PostGIS.';
        INSERT INTO merged_dual_roads (class, name, ref, part_count, is_merged_dual, geom)
        SELECT
            highway AS class,
            name,
            ref,
            part_count,
            TRUE AS is_merged_dual,
            ST_Transform(
                ST_Force2D(ST_SimplifyPreserveTopology(ST_LineMerge(union_geom), 2.0)),
                4326
            ) AS geom
        FROM dual_clusters
        WHERE union_geom IS NOT NULL
          AND NOT ST_IsEmpty(union_geom);
    END IF;
END $$;

CREATE INDEX idx_merged_dual_roads_geom ON merged_dual_roads USING GIST (geom);

-- View FULL UNION ALL cho ogr2ogr (gồm cả đường đôi đã gộp + đường đơn giữ nguyên)
DROP VIEW IF EXISTS vn_roads_merged;
CREATE VIEW vn_roads_merged AS
SELECT
    name,
    class AS highway,
    ref,
    is_merged_dual,
    geom
FROM merged_dual_roads
WHERE geom IS NOT NULL

UNION ALL

SELECT
    p.name,
    p.highway,
    p.ref,
    FALSE AS is_merged_dual,
    ST_Transform(ST_Force2D(p.way), 4326) AS geom
FROM planet_osm_line p
LEFT JOIN dual_clustered_members m ON p.osm_id = m.osm_id
WHERE p.highway IN ('motorway', 'trunk', 'primary', 'secondary')
  AND p.way IS NOT NULL
  AND m.osm_id IS NULL;

-- Xuất thống kê kiểm tra trong log GitHub Actions (đã ép kiểu ::numeric)
SELECT
    highway AS class,
    is_merged_dual,
    COUNT(*) AS segments,
    ROUND((SUM(ST_Length(geom::geography)) / 1000.0)::numeric, 2) AS total_km
FROM vn_roads_merged
GROUP BY highway, is_merged_dual
ORDER BY highway, is_merged_dual DESC;
