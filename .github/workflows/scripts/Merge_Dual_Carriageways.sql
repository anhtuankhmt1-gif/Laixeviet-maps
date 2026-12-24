-- =============================================================================
-- merge_dual_carriageways.sql (v6.8 — Lái Xe Việt)
-- Mục đích: Gộp các cặp đường đôi 1 chiều song song (motorway, trunk, primary,
-- secondary) thành 1 đường tim duy nhất có thuộc tính `is_merged_dual = true`
-- để lớp `vn-merged-roads-src` trên MapLibre hiển thị gọn đẹp, không bị tách đôi.
--
-- Cách dùng trong repo `anhtuankhmt1-gif/Laixeviet-maps`:
--   1. Ghi đè file `.github/workflows/scripts/merge_dual_carriageways.sql`
--      (hoặc `scripts/merge_dual_carriageways.sql` tùy cấu hình workflow).
--   2. Chạy lại GitHub Actions workflow `build-pmtiles`.
--
-- Lưu ý tương thích:
--   - Tự thử bật `postgis_sfcgal` nếu image có sẵn để dùng `ST_ApproximateMedialAxis`.
--   - Nếu runner không có `postgis_sfcgal`, tự động fallback sang pure PostGIS
--     (`ST_LineMerge` + `ST_SimplifyPreserveTopology`) để không bị lỗi dừng job.
-- =============================================================================

CREATE EXTENSION IF NOT EXISTS postgis;

-- Thử bật postgis_sfcgal nếu có sẵn trên hệ thống (không lỗi nếu thiếu)
DO $$
BEGIN
    CREATE EXTENSION IF NOT EXISTS postgis_sfcgal;
    RAISE NOTICE 'Đã bật extension postgis_sfcgal -> dùng ST_ApproximateMedialAxis';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'Không có postgis_sfcgal (%) -> sẽ dùng fallback pure PostGIS (ST_LineMerge)', SQLERRM;
END $$;

DO $$
BEGIN
    RAISE NOTICE 'Bắt đầu gộp đường đôi (motorway/trunk/primary/secondary), eps=35.0m, buffer=19.0m';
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

-- Gom các đoạn 1 chiều cùng hạng đường, cùng tên/mã tuyến và nằm trong phạm vi eps := 35.0m
DROP TABLE IF EXISTS dual_clusters;
CREATE TABLE dual_clusters AS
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
)
SELECT
    highway,
    road_key,
    cluster_id,
    MAX(name) AS name,
    MAX(ref) AS ref,
    COUNT(*) AS part_count,
    ST_Union(geom_3857) AS union_geom
FROM clustered
WHERE cluster_id IS NOT NULL
GROUP BY highway, road_key, cluster_id
HAVING COUNT(*) >= 2;

CREATE INDEX idx_dual_clusters_geom ON dual_clusters USING GIST (union_geom);

-- Sinh đường tim hợp nhất:
--   • Có postgis_sfcgal -> ST_ApproximateMedialAxis(ST_Buffer(...))
--   • Không có postgis_sfcgal -> pure PostGIS (ST_LineMerge + ST_SimplifyPreserveTopology)
DROP TABLE IF EXISTS merged_dual_roads;
DO $$
DECLARE
    has_medial_axis boolean := (to_regprocedure('st_approximatemedialaxis(geometry)') IS NOT NULL);
BEGIN
    IF has_medial_axis THEN
        RAISE NOTICE 'Dùng nhánh ST_ApproximateMedialAxis (postgis_sfcgal).';
        EXECUTE $sql$
            CREATE TABLE merged_dual_roads AS
            WITH buffered AS (
                SELECT
                    highway,
                    name,
                    ref,
                    part_count,
                    ST_Buffer(
                        union_geom,
                        19.0,
                        'endcap=flat join=round'
                    ) AS corridor_geom,
                    union_geom
                FROM dual_clusters
            ),
            centerlined AS (
                SELECT
                    highway,
                    name,
                    ref,
                    part_count,
                    COALESCE(
                        NULLIF(
                            ST_LineMerge(ST_ApproximateMedialAxis(corridor_geom)),
                            ST_GeomFromText('GEOMETRYCOLLECTION EMPTY', 3857)
                        ),
                        ST_LineMerge(union_geom)
                    ) AS center_geom_3857
                FROM buffered
            )
            SELECT
                ROW_NUMBER() OVER () AS fid,
                highway AS class,
                name,
                ref,
                part_count,
                TRUE AS is_merged_dual,
                ST_Transform(ST_Force2D(center_geom_3857), 4326) AS geom
            FROM centerlined
            WHERE center_geom_3857 IS NOT NULL
              AND NOT ST_IsEmpty(center_geom_3857);
        $sql$;
    ELSE
        RAISE NOTICE 'Không tìm thấy st_approximatemedialaxis(geometry) -> dùng nhánh fallback pure PostGIS.';
        EXECUTE $sql$
            CREATE TABLE merged_dual_roads AS
            WITH centerlined AS (
                SELECT
                    highway,
                    name,
                    ref,
                    part_count,
                    ST_SimplifyPreserveTopology(ST_LineMerge(union_geom), 2.0) AS center_geom_3857
                FROM dual_clusters
            )
            SELECT
                ROW_NUMBER() OVER () AS fid,
                highway AS class,
                name,
                ref,
                part_count,
                TRUE AS is_merged_dual,
                ST_Transform(ST_Force2D(center_geom_3857), 4326) AS geom
            FROM centerlined
            WHERE center_geom_3857 IS NOT NULL
              AND NOT ST_IsEmpty(center_geom_3857);
        $sql$;
    END IF;
END $$;

CREATE INDEX idx_merged_dual_roads_geom ON merged_dual_roads USING GIST (geom);

-- Xuất nhanh thống kê để kiểm tra trong log GitHub Actions
SELECT
    class,
    COUNT(*) AS merged_segments,
    ROUND(SUM(ST_Length(geom::geography)) / 1000.0, 2) AS total_km
FROM merged_dual_roads
GROUP BY class
ORDER BY total_km DESC;
