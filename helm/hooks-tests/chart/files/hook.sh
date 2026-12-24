#!/bin/sh
# Run by the chart's hook Jobs as: hook.sh preflight|seed|migrate|goodbye
# Environment from the Job: RELEASE, REVISION, CHART, TITLE and TARGET (values.schemaVersion).
# Every hook that mounts the PVC (/data) also appends its line to /data/hooks.log, which nginx
# serves, so the order in which the hooks ran stays readable after their pods are gone.
set -eu
DATA=/data

log() {
  line="$(date -u '+%Y-%m-%d %H:%M:%S') revision $REVISION: $*"
  echo "$line"
  if [ -d "$DATA" ]; then
    echo "$line" >>"$DATA/hooks.log"
  fi
}

# Write the page and the schema marker for schema version $1. Schema 2 adds the hooks.log link.
page() {
  {
    echo "<!DOCTYPE html>"
    echo "<html><head><title>$TITLE</title></head><body>"
    echo "<h1>$TITLE</h1>"
    echo "<p>Schema $1, written by revision $REVISION of $RELEASE ($CHART).</p>"
    if [ "$1" -ge 2 ]; then
      echo '<p><a href="hooks.log">hooks.log</a></p>'
    fi
    echo "</body></html>"
  } >"$DATA/index.html"
  echo "$1" >"$DATA/schema-version"
}

case "${1:-}" in
  preflight)
    log "pre-install preflight: checking the values before anything is created"
    if [ -z "$TITLE" ]; then
      log "pre-install preflight: title is empty, refusing to install"
      exit 1
    fi
    case "$TARGET" in
      '' | *[!0-9]*)
        log "pre-install preflight: schemaVersion '$TARGET' is not a whole number"
        exit 1
        ;;
    esac
    log "pre-install preflight: ok"
    ;;
  seed)
    if [ -f "$DATA/index.html" ]; then
      log "post-install seed: a page is already there (schema $(cat "$DATA/schema-version")), kept as it is"
    else
      page "$TARGET"
      log "post-install seed: wrote the first page, schema $TARGET"
    fi
    ;;
  migrate)
    current=$(cat "$DATA/schema-version" 2>/dev/null || echo 1)
    if [ "$current" -gt "$TARGET" ]; then
      log "pre-upgrade migrate: the data is schema $current, newer than $TARGET; refusing to downgrade"
      exit 1
    fi
    if [ "$current" -eq "$TARGET" ]; then
      log "pre-upgrade migrate: the data is already schema $TARGET, nothing to migrate"
    fi
    while [ "$current" -lt "$TARGET" ]; do
      next=$((current + 1))
      case "$next" in
        2) log "pre-upgrade migrate: schema 1 -> 2 (the page gets a link to hooks.log)" ;;
        *)
          log "pre-upgrade migrate: no migration from schema $current to $next, stopping"
          exit 1
          ;;
      esac
      current=$next
    done
    page "$current"
    ;;
  goodbye)
    log "pre-delete goodbye: $RELEASE is being uninstalled; the data stays on the kept PVC"
    ;;
  *)
    echo "usage: hook.sh preflight|seed|migrate|goodbye" >&2
    exit 2
    ;;
esac
