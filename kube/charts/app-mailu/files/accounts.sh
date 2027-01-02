api=http://mailu-admin:8080/api/v1
auth="Authorization: Bearer $API_TOKEN"
# the domain is created by the admin of mailu at its start (`initialAccount`)
until curl -fsS -H "$auth" "$api/domain/$DOMAIN" > /dev/null; do sleep 5; done
# the DKIM key of the domain, only when it has none (the call generates a new key each time it is made, the old one is lost)
if ! curl -fsS -H "$auth" "$api/domain/$DOMAIN" | grep -Eq '"dns_dkim": *"[^"]'; then
  curl -fsS -X POST -H "$auth" "$api/domain/$DOMAIN/dkim"
fi
code=$(curl -sS -o /dev/null -w '%{http_code}' -H "$auth" "$api/user/$AUTHELIA_EMAIL")
case "$code" in
  200) curl -fsS -X PATCH -H "$auth" -H 'Content-Type: application/json' \
         -d "{\"raw_password\":\"$AUTHELIA_PASSWORD\"}" "$api/user/$AUTHELIA_EMAIL" ;;
  404) curl -fsS -X POST -H "$auth" -H 'Content-Type: application/json' \
         -d "{\"email\":\"$AUTHELIA_EMAIL\",\"raw_password\":\"$AUTHELIA_PASSWORD\",\"comment\":\"Authelia notifier\"}" "$api/user" ;;
  *) echo "unexpected status $code"; exit 1 ;;
esac
printf '%s\n' "$RELAYS" | while read -r name smtp; do
  case "$name" in ''|'#'*) continue ;; esac
  code=$(curl -sS -o /dev/null -w '%{http_code}' -H "$auth" "$api/relay/$name")
  case "$code" in
    200) curl -fsS -X PATCH -H "$auth" -H 'Content-Type: application/json' \
           -d "{\"smtp\":\"$smtp\"}" "$api/relay/$name" ;;
    404) curl -fsS -X POST -H "$auth" -H 'Content-Type: application/json' \
           -d "{\"name\":\"$name\",\"smtp\":\"$smtp\",\"comment\":\"relayed domain\"}" "$api/relay" ;;
    *) echo "unexpected status $code for the relayed domain $name"; exit 1 ;;
  esac
done
printf '%s\n' "$ACCOUNTS" | while read -r id name; do
  case "$id" in ''|'#'*) continue ;; esac
  email="$id@$DOMAIN"
  name=$(printf '%s' "$name" | tr -d '"\\')
  code=$(curl -sS -o /dev/null -w '%{http_code}' -H "$auth" "$api/user/$email")
  case "$code" in
    200) echo "$email exists" ;;
    404) password=$(tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 32)
         curl -fsS -X POST -H "$auth" -H 'Content-Type: application/json' \
           -d "{\"email\":\"$email\",\"raw_password\":\"$password\",\"displayed_name\":\"$name\",\"comment\":\"lldap user $id\"}" "$api/user" ;;
    *) echo "unexpected status $code for $email"; exit 1 ;;
  esac
done
printf '%s\n' "$FORWARDS" | while read -r id to; do
  case "$id" in ''|'#'*) continue ;; esac
  email="$id@$DOMAIN"
  code=$(curl -sS -o /dev/null -w '%{http_code}' -H "$auth" "$api/user/$email")
  case "$code" in
    200) curl -fsS -X PATCH -H "$auth" -H 'Content-Type: application/json' \
           -d "{\"forward_enabled\":true,\"forward_destination\":[\"$to\"],\"forward_keep\":true}" "$api/user/$email" ;;
    *) echo "unexpected status $code for the forward of $email (is $id a member of app_mailu?)"; exit 1 ;;
  esac
done
# postmaster@ (RFC 5321) and abuse@ (RFC 2142) of every domain of mailu (the one of the app and the ones added in the web UI), to
# `POSTMASTERS`: set again at each run
destination=""
for to in $POSTMASTERS; do destination="$destination${destination:+,}\"$to\""; done
domains=$(curl -fsS -H "$auth" "$api/domain" | grep -o '"name": *"[^"]*"' | sed 's/.*"\([^"]*\)"$/\1/')
for domain in $domains; do
  for alias in postmaster abuse; do
    code=$(curl -sS -o /dev/null -w '%{http_code}' -H "$auth" "$api/alias/$alias@$domain")
    case "$code" in
      200) curl -fsS -X PATCH -H "$auth" -H 'Content-Type: application/json' \
             -d "{\"destination\":[$destination]}" "$api/alias/$alias@$domain" ;;
      404) curl -fsS -X POST -H "$auth" -H 'Content-Type: application/json' \
             -d "{\"email\":\"$alias@$domain\",\"destination\":[$destination],\"comment\":\"postmaster\"}" "$api/alias" ;;
      *) echo "unexpected status $code for the alias $alias@$domain"; exit 1 ;;
    esac
  done
done
