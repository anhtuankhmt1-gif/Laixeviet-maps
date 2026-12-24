
-- =============================================================================
-- merge_dual_carriageways.sql (v6.9 — Lái Xe Việt)
-- Mục đích: Gộp các cặp đường đôi 1 chiều song song (motorway, trunk, primary,
-- secondary) thành 1 đường tim duy nhất có thuộc tính `is_merged_dual = true`
-- để lớp `vn-merged-roads-src` trên MapLibre hiển thị gọn đẹp, không bị tách đôi.
--
-- Cách dùng trong repo `anhtuankhmt1-gif/Laixeviet-maps`:
--   1. Ghi đè file `.github/workflows/scripts/merge_dual_carriageways.sql`.
--   2. Chạy lại GitHub Actions workflow `build-pmtiles`.
--
-- Cải tiến v6.9:
--   - Làm sạch polygon hành lang bằng `ST_MakeValid` + `ST_SimplifyPreserveTopology`
--     trước khi đưa vào `ST_ApproximateMedialAxis` (chạy nhanh hơn & ít lỗi CGAL).
--   - Bọc từng cluster trong `BEGIN ... EXCEPTION WHEN OTHERS` để nếu 1 vài cụm
--     OSM lỗi hình học, tự fallback `ST_LineMerge` cho riêng cụm đó chứ KHÔNG
--     làm sập cả job GitHub Actions.
--   - Vẫn giữ tự phát hiện `postgis_sfcgal` (không có thì chạy pure PostGIS).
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

-- Tạo bảng kết quả rỗng trước, sau đó xử lý từng cluster an toàn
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
        RAISE NOTICE 'Hoàn tất: % cụm dùng SFCGAL medial axis, % cụm fallback ST_LineMerge.', ok_sfcgal, fallback_count;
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

-- Xuất nhanh thống kê để kiểm tra trong log GitHub Actions
SELECT
    class,
    COUNT(*) AS merged_segments,
        ROUND((SUM(ST_Length(geom::geography)) / 1000.0)::numeric, 2) AS total_km

FROM merged_dual_roads
GROUP BY class
ORDER BY total_km DESC;
DROP VIEW IF EXISTS vn_roads_merged;
CREATE VIEW vn_roads_merged AS
SELECT
    name,
    class AS highway,
    ref,
    is_merged_dual,
    geom
FROM merged_dual_roads;

