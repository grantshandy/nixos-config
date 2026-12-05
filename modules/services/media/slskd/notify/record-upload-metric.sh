# shellcheck shell=bash
bytes="${1:-}"
state="${NOTIFY_SPOOL_DIR}/upload-metrics.json"
lock="${NOTIFY_SPOOL_DIR}/upload-metrics.lock"

if [[ -n "$bytes" ]]; then
  [[ "$bytes" =~ ^[0-9]+$ ]]
fi
exec 9>"$lock"
flock 9

if [[ -s "$state" ]]; then
  current="$(cat "$state")"
else
  current='{"files":0,"bytes":0}'
fi

if [[ -n "$bytes" ]]; then
  next="$(jq --argjson bytes "$bytes" \
    '.files = ((.files // 0) + 1) | .bytes = ((.bytes // 0) + $bytes)' \
    <<<"$current")"
else
  next="$current"
fi

state_tmp="$(mktemp --tmpdir="$NOTIFY_SPOOL_DIR" .upload-metrics.json.XXXXXX)"
printf '%s\n' "$next" > "$state_tmp"
mv --force "$state_tmp" "$state"

# Pushed straight into VictoriaMetrics so the event shows up on the
# dashboard immediately, instead of waiting for the next scrape. A
# transient failure here (e.g. VictoriaMetrics not reachable yet
# during a rolling deploy) is logged but not fatal -- the local
# upload-metrics.json state above is already durable, and the next
# successful push carries the correct cumulative totals forward.
if ! printf '%s\n' \
  "slskd_upload_files_total{host=\"${MEDIA_HOST}\"} $(jq --raw-output .files <<<"$next")" \
  "slskd_upload_bytes_total{host=\"${MEDIA_HOST}\"} $(jq --raw-output .bytes <<<"$next")" \
  | curl --silent --show-error --fail --max-time 5 \
      --data-binary @- \
      "${VICTORIA_METRICS_URL}/api/v1/import/prometheus"
then
  echo "warning: failed to push slskd upload metrics to VictoriaMetrics" >&2
fi
