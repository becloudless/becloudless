interval=3600
log() { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) $*"; }
# fails only for a corrupt index: xapian-check exits with 1 and does not report "No errors found"
# (any other exit code, killed by the memory limit for instance, is not a verdict)
check() {
  out=$(nice -n 19 xapian-check "$1" 2>&1); rc=$?
  [ "$rc" -ne 1 ] && return 0
  echo "$out" | grep -q "No errors found"
}
log "checking the indexes every $interval seconds"
while true; do
  checked=0; removed=0
  for d in /mail/*/fts-flatcurve /mail/*/.[!.]*/fts-flatcurve; do
    [ -d "$d" ] || continue
    for s in "$d"/*; do
      [ -d "$s" ] || continue
      checked=$((checked + 1))
      check "$s" && continue
      # a shard that is written during the check can look corrupt: it has to fail twice
      log "$s: check failed ($(echo "$out" | tail -1)), checking again in 60s"
      sleep 60
      check "$s" && continue
      log "$s: corrupt, removing the index $d"
      rm -rf "$d"
      removed=$((removed + 1))
      break
    done
  done
  log "$checked shards checked, $removed indexes removed"
  sleep $interval
done
