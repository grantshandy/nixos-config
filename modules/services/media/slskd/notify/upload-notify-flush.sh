# shellcheck shell=bash
cd "$NOTIFY_SPOOL_DIR" || exit
now="$(date +%s)"

for file in *.jsonl; do
  [[ -e "$file" ]] || continue
  (( now - $(stat -c %Y "$file") >= NOTIFY_IDLE_SECONDS )) || continue

  sending="$file.sending"
  mv "$file" "$sending"
  logger --tag slskd-upload-notify -- "publishing batch $sending after ${NOTIFY_IDLE_SECONDS}s idle"

  if jq -s --arg topic "$NTFY_TOPIC" '
    def human_size:
      if . >= 1073741824 then
        "\((. / 107374182.4 | round) / 10) GiB"
      elif . >= 1048576 then
        "\((. / 104857.6 | round) / 10) MiB"
      elif . >= 1024 then
        "\((. / 102.4 | round) / 10) KiB"
      else
        "\(.) B"
      end;
    (map(.bytes) | add) as $bytes
    | {
        topic: $topic,
        title: (
          if length == 1
          then "Uploaded \(.[0].song)"
          else "Uploaded \(.[0].album)"
          end
        ),
        message: (
          if length == 1
          then "Album: \(.[0].album) • \($bytes | human_size) sent to \(.[0].user)"
          else "\(length) files • \($bytes | human_size) sent to \(.[0].user)"
          end
        ),
        tags: ["arrow_up", "musical_note"]
      }
  ' "$sending" \
    | curl --fail --silent --show-error \
        --header 'Content-Type: application/json' \
        --data-binary @- \
        "$NTFY_URL"
  then
    logger --tag slskd-upload-notify -- "published batch $sending"
    rm "$sending"
  else
    # Keep failed deliveries in the spool for the next timer tick.
    cat "$sending" >> "$file"
    rm "$sending"
    exit 1
  fi
done
