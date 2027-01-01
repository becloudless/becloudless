# ready once an edge node answered in the last 3 minutes (the edge nodes send a keepalive every 25 seconds)
wg show wg0 latest-handshakes | awk -v now="$(date +%s)" '$2 > now - 180 {ok = 1} END {exit !ok}'
