# shellcheck shell=bash
logger --tag slskd-upload-notify "received UploadFileComplete event"

line="$(jq -e -c '
  . as $event
  | ($event.transfer.filename // $event.remoteFilename // $event.localFilename)
  | gsub("\\\\"; "/")
  | split("/") as $parts
  | ($parts[-1] | sub("\\.[^.]+$"; "")) as $song
  | ($parts[0:-1]) as $dirs
  | ($dirs[-1] // "Unknown album") as $leaf
  | {
      user: $event.transfer.username,
      song: $song,
      album: (
        if ($leaf | test("^(cd|dis[ck])[ _-]?[0-9]+$"; "i"))
        then ($dirs[-2] // $leaf)
        else $leaf
        end
      ),
      bytes: ($event.transfer.bytesTransferred // $event.transfer.size)
    }
' <<<"$SLSKD_SCRIPT_DATA")"

key="$(printf '%s\0%s' \
  "$(printf '%s' "$line" | jq -r .user)" \
  "$(printf '%s' "$line" | jq -r .album)" \
  | sha256sum | cut -c1-20)"
printf '%s\n' "$line" >> "${NOTIFY_SPOOL_DIR}/$key.jsonl"
logger --tag slskd-upload-notify -- "spooled $key: $(printf '%s' "$line" | jq -r '"\(.song) from \(.album) — \(.bytes) bytes to \(.user)"')"

if ! "$RECORD_UPLOAD_METRIC" "$(printf '%s' "$line" | jq --raw-output .bytes)"; then
  logger --tag slskd-upload-notify --priority warning "failed to update upload metrics"
fi
