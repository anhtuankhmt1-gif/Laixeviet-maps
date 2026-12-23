```sql
-- Gộp các nhánh đường đôi (dual carriageway) một chiều song song thành 1 đường tim (centerline)
-- Dùng trong workflow .github/workflows/build-vietnam-pmtiles.yml (PostGIS + SFCGAL).
-- Yêu cầu extension: postgis, postgis_sfcgal.

CREATE EXTENSION IF NOT EXISTS postgis;
CREATE EXTENSION IF NOT EXISTS postgis_sfcgal;

DROP TABLE IF EXISTS vn_roads_merged;

-- 1. Tách riêng các đoạn đường lớn 1 chiều có tên hoặc mã hiệu (ref)
CREATE TEMP TABLE dual_candidates AS
SELECT
    osm_id,
    highway,
    COALESCE(NULLIF(TRIM(name), ''), NULLIF(TRIM(ref), '')) AS road_key,
    ST_Transform(way, 3857) AS geom
FROM planet_osm_line
WHERE highway IN ('trunk', 'primary', 'secondary')
  AND oneway IN ('yes', '1', 'true')
  AND (NULLIF(TRIM(name), '') IS NOT NULL OR NULLIF(TRIM(ref), '') IS NOT NULL);

CREATE INDEX idx_dual_candidates_geom ON dual_candidates USING GIST (geom);
CREATE INDEX idx_dual_candidates_key ON dual_candidates (road_key, highway);

-- 2. Gom cụm các nhánh song song cùng road_key cách nhau <= 25 m và rút trục giữa (medial axis)
CREATE TEMP TABLE dual_clusters AS
SELECT
    road_key,
    highway,
    ST_ClusterDBSCAN(geom, eps := 25.0, minpoints := 2) OVER (PARTITION BY road_key, highway) AS cluster_id,
    geom
FROM dual_candidates;

CREATE TABLE vn_roads_merged AS
-- Nhóm đã gộp thành 1 đường tim duy nhất (centerline)
SELECT
    road_key AS name,
    highway,
    TRUE AS is_merged_dual,
    ST_Transform(
        ST_LineMerge(
            ST_ApproximateMedialAxis(
                ST_Buffer(ST_Collect(geom), 14.0, 'endcap=flat join=round')
            )
        ),
        4326
    ) AS geom
FROM dual_clusters
WHERE cluster_id IS NOT NULL
GROUP BY road_key, highway, cluster_id

UNION ALL

-- Giữ nguyên toàn bộ các đường không thuộc cặp đường đôi (hẻm, đường nhánh, đường 1 làn)
SELECT
    COALESCE(NULLIF(TRIM(name), ''), NULLIF(TRIM(ref), '')) AS name,
    highway,
    FALSE AS is_merged_dual,
    ST_Transform(way, 4326) AS geom
FROM planet_osm_line
WHERE highway IN ('motorway', 'trunk', 'primary', 'secondary', 'tertiary', 'unclassified', 'residential')
  AND osm_id NOT IN (
      SELECT osm_id FROM dual_candidates dc
      JOIN dual_clusters cl ON cl.road_key = dc.road_key AND cl.highway = dc.highway
      WHERE cl.cluster_id IS NOT NULL
        AND ST_DWithin(dc.geom, cl.geom, 1.0)
  );

CREATE INDEX idx_vn_roads_merged_geom ON vn_roads_merged USING GIST (geom);
```
