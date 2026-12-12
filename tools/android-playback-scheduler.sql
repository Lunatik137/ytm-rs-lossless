
SELECT
  COALESCE(p.name, '') AS process,
  t.name AS thread,
  COUNT(CASE WHEN st.state IN ('R', 'R+') THEN 1 END) AS runnable_intervals,
  ROUND(AVG(CASE WHEN st.state IN ('R', 'R+') THEN st.dur END) / 1000000.0, 3) AS avg_runnable_ms,
  ROUND(MAX(CASE WHEN st.state IN ('R', 'R+') THEN st.dur END) / 1000000.0, 3) AS max_runnable_ms,
  ROUND(SUM(CASE WHEN st.state = 'Running' THEN st.dur ELSE 0 END) / 1000000000.0, 3) AS cpu_seconds
FROM thread_state st
JOIN thread t USING (utid)
LEFT JOIN process p USING (upid)
WHERE st.dur > 0 AND (
    p.name GLOB '*ytmrs.lossless*'
    OR t.name GLOB 'SharedPcmMixer*'
    OR p.name IN ('audioserver', 'media.swcodec')
)
GROUP BY p.name, t.name
HAVING runnable_intervals > 0
ORDER BY cpu_seconds DESC;
