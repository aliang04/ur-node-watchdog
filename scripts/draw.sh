#!/bin/bash
# URnetwork clean US residential node watchdog — MULTI-ACCOUNT version.
# Manages up to 5 URnetwork accounts (one node each) and pools them into
# CFPilot panel #4's SOCKS5 (comma-separated, sequential failover), so a
# single dead node no longer takes the residential line down.
# - STAGGERED schedule: the workflow runs every 30 minutes, but each run
#   checks only ONE account. The 5 accounts rotate, one per run, so each
#   account is checked once every 2.5 hours (5 runs x 30 min) and never
#   all at once. The slot comes from the UTC 30-minute period index
#   ((hour*2 + minute/30) % 5). The pool is rebuilt from ALL accounts'
#   stored node files each run, so the other 4 nodes stay in the pool
#   while one is being checked.
# - POOL ORDER: the pool is rebuilt in freshness order, not fixed account
#   order. The target account (just health-checked this run) goes first,
#   then the account checked 30 min ago, 60 min ago, etc. A node confirmed
#   alive 2 hours ago is more likely dead than one confirmed 30 min ago,
#   so the freshest goes first and a dead node no longer sits at the front
#   blocking the connection for 6 seconds per try.
# - Each account needs URN_API_KEY_<SLUG> from environment (GitHub Secrets).
#   Slugs: 04, 07, hackerbroxing, prime8, william88. Account 04 also falls
#   back to the legacy URN_API_KEY secret. An account with no key is skipped
#   (not configured yet) — so this script can be deployed before all 5
#   accounts exist, and each account joins the pool as its key is added.
# - ENC_KEY (one secret, shared) encrypts every account's node link.
# - PANEL4_PASSWORD (GitHub Secret) keeps panel #4's SOCKS5 in sync with
#   the live pool: after every run it PUTs the pool (comma-separated).
#   If the panel sync fails, the nodes are still published and the next run
#   retries the sync (panel4_updated in status.json records the outcome).
# - Per account: node-<slug>.json (encrypted SOCKS link), status-<slug>.json
#   (public metadata, no token), state-<slug>.json (client_id).
# - Combined status.json (public, NO tokens) lists all live nodes + pool_count.
# - Legacy single-account files (node.json / status.json / state.json) are
#   migrated to the -04 suffixed names on first run.
# - Free tier allows 1 active proxy per account: the old client is removed
#   before drawing a replacement for that account.
# - Never prints api_key or auth_token, and never prints the pool string.
# - Exit 0: at least one node live (pool non-empty). Exit 2: no live node.
set -u
API="https://api.bringyour.com"
ENC_KEY="${ENC_KEY:-}"
[ -z "$ENC_KEY" ] && { echo "ENC_KEY is empty"; exit 1; }

ACCOUNTS="04 07 hackerbroxing prime8 william88"

# ---------- migrate legacy single-account files to the -04 names ----------
for f in node status state; do
  if [ ! -f "${f}-04.json" ] && [ -f "${f}.json" ]; then
    cp "${f}.json" "${f}-04.json"
    echo "migrated legacy ${f}.json -> ${f}-04.json"
  fi
done

api_post() { # $1=path $2=json-body ; prints response body (uses global KEY)
  curl -s -m 30 -X POST "$API$1" \
    -H "Authorization: Bearer $KEY" -H "Content-Type: application/json" \
    -d "$2"
}

socks_curl_url() { # $1 = socks://TOKEN@host:port#name -> socks5h://TOKEN@host:port
  echo "$1" | sed -e 's|^socks://|socks5h://|' -e 's|#.*||'
}

link_to_socks5() { # socks://TOKEN:@host:port#name -> TOKEN@host:port (panel SOCKS5 value)
  echo "$1" | sed -e 's|^socks://||' -e 's|#.*$||' -e 's|:@|@|'
}

# ---------- panel #4 sync ----------
# Ensures CFPilot panel #4's SOCKS5 equals the given pool string, so the
# panel follows every redraw. Uses the panel's own API (login -> PUT /config).
# PANEL4_PASSWORD comes from GitHub Secrets; never printed.
PANEL4_BASE="${PANEL4_BASE:-https://ozcu6b27y5.pages.dev}"
PANEL4_PASSWORD="${PANEL4_PASSWORD:-}"
PANEL4_JAR="/tmp/panel4-cookies.txt"
sync_panel4() { # $1 = desired socks5 pool string (tokens; never echoed)
  local want="$1"
  [ -z "$PANEL4_PASSWORD" ] && { echo "panel #4 sync skipped: PANEL4_PASSWORD not set"; return 1; }
  rm -f "$PANEL4_JAR"
  local login_code
  login_code=$(printf '%s' "{\"password\": \"$PANEL4_PASSWORD\"}" | curl -s -m 30 -o /dev/null -w "%{http_code}" -c "$PANEL4_JAR" -b "$PANEL4_JAR" -X POST "$PANEL4_BASE/api/v1/login" -H "Content-Type: application/json" --data @-)
  if [ "$login_code" != "200" ]; then echo "panel #4 login failed: HTTP $login_code"; return 1; fi
  local cur
  cur=$(curl -s -m 30 -b "$PANEL4_JAR" "$PANEL4_BASE/api/v1/config" | jq -r '.config.socks5 // empty')
  if [ "$cur" = "$want" ]; then echo "panel #4 already in sync"; return 0; fi
  local put_code
  put_code=$(printf '%s' "{\"config\": {\"socks5\": \"$want\"}}" | curl -s -m 30 -o /dev/null -w "%{http_code}" -b "$PANEL4_JAR" -X PUT "$PANEL4_BASE/api/v1/config" -H "Content-Type: application/json" --data @-)
  if [ "$put_code" != "200" ]; then echo "panel #4 config PUT failed: HTTP $put_code"; return 1; fi
  cur=$(curl -s -m 30 -b "$PANEL4_JAR" "$PANEL4_BASE/api/v1/config" | jq -r '.config.socks5 // empty')
  if [ "$cur" = "$want" ]; then echo "panel #4 updated to current pool"; return 0; fi
  echo "panel #4 update verification failed"
  return 1
}

# ---------- health-check one account ----------
# $1 = slug. Returns 0 if the account's node is healthy (sets ACCT_SOCKS5),
# 1 if dead/missing. Single-strike: one 15s generate_204 curl. A false
# deletion is now cheap — the pool still has the other accounts' nodes.
health_check_account() {
  local slug="$1"
  local node_file="node-${slug}.json"
  ACCT_SOCKS5=""
  [ -f "$node_file" ] || return 1
  local iv data
  iv=$(jq -r '.iv // empty' "$node_file")
  data=$(jq -r '.data // empty' "$node_file")
  [ -n "$iv" ] && [ -n "$data" ] || return 1
  echo "$data" | base64 -d > /tmp/cipher.bin 2>/dev/null
  if ! openssl enc -d -aes-256-cbc -K "$ENC_KEY" -iv "$iv" -in /tmp/cipher.bin -out /tmp/link.txt 2>/dev/null; then
    echo "account $slug: node decrypt failed, treating as missing"
    rm -f /tmp/cipher.bin /tmp/link.txt
    return 1
  fi
  local link socks code
  link=$(cat /tmp/link.txt)
  socks=$(socks_curl_url "$link")
  code=$(curl -s -m 15 -o /dev/null -w "%{http_code}" --socks5-hostname "$socks" "https://www.google.com/generate_204")
  echo "account $slug: health-check generate_204=$code"
  rm -f /tmp/cipher.bin /tmp/link.txt
  if [ "$code" = "204" ]; then
    ACCT_SOCKS5=$(link_to_socks5 "$link")
    return 0
  fi
  return 1
}

# ---------- load one account's stored SOCKS5 value (no network) ----------
# $1 = slug. Decrypts node-<slug>.json and sets ACCT_SOCKS5; returns 0 on
# success, 1 if the file is missing/unreadable. Used to rebuild the pool
# from ALL accounts' stored nodes without health-checking them (the stagger
# means only one account gets a live check per run; the others' last-known
# nodes stay in the pool from their files).
load_account_socks5() {
  local slug="$1"
  local node_file="node-${slug}.json"
  ACCT_SOCKS5=""
  [ -f "$node_file" ] || return 1
  local iv data
  iv=$(jq -r '.iv // empty' "$node_file")
  data=$(jq -r '.data // empty' "$node_file")
  [ -n "$iv" ] && [ -n "$data" ] || return 1
  echo "$data" | base64 -d > /tmp/cipher.bin 2>/dev/null
  if ! openssl enc -d -aes-256-cbc -K "$ENC_KEY" -iv "$iv" -in /tmp/cipher.bin -out /tmp/link.txt 2>/dev/null; then
    rm -f /tmp/cipher.bin /tmp/link.txt
    return 1
  fi
  local link
  link=$(cat /tmp/link.txt)
  rm -f /tmp/cipher.bin /tmp/link.txt
  [ -n "$link" ] || return 1
  ACCT_SOCKS5=$(link_to_socks5 "$link")
  return 0
}

# ---------- redraw one account ----------
# $1 = slug. Uses global KEY (this account's API key). On success writes
# node-<slug>.json / status-<slug>.json / state-<slug>.json, sets ACCT_SOCKS5
# and returns 0. On failure (all tries failed) returns 1.
redraw_account() {
  local slug="$1"
  ACCT_SOCKS5=""
  echo "account $slug: current node dead or missing, redrawing"

  # remove old proxy (free tier: 1 active proxy max)
  local state_file="state-${slug}.json"
  if [ -f "$state_file" ]; then
    local old_id
    old_id=$(jq -r '.created_client_id // empty' "$state_file")
    if [ -n "$old_id" ]; then
      echo "account $slug: removing old client"
      api_post "/network/remove-client" "{\"client_id\": \"$old_id\"}" >/dev/null
      sleep 5
    fi
  fi

  # US location_id
  local loc_resp us_id
  loc_resp=$(api_post "/network/find-provider-locations" '{"query": "United States"}')
  us_id=$(echo "$loc_resp" | jq -r '.locations[] | select(.location_type=="country" and (.name|test("United States"))) | .location_id' | head -n1)
  if [ -z "$us_id" ] || [ "$us_id" = "null" ]; then
    echo "account $slug: US country location_id not found. Response keys: $(echo "$loc_resp" | jq -r 'keys | join(",")')"
    return 1
  fi
  echo "account $slug: US location_id found"

  # provider list, fastest first (top 20)
  local prov_resp prov_count
  prov_resp=$(api_post "/network/find-providers2" "{\"specs\": [{\"location_id\": \"$us_id\"}]}")
  prov_count=$(echo "$prov_resp" | jq -r '(.providers // .clients // []) | length')
  echo "account $slug: providers returned: $prov_count"
  local providers
  mapfile -t providers < <(echo "$prov_resp" | jq -r '(.providers // .clients // []) | sort_by(-(.estimated_bytes_per_second // 0)) | .[0:20][] | "\(.client_id)\t\(.estimated_bytes_per_second // 0)"')

  local tried=0
  local line pid speed
  for line in "${providers[@]}"; do
    [ "$tried" -ge 20 ] && break
    tried=$((tried+1))
    pid=$(echo "$line" | cut -f1)
    speed=$(echo "$line" | cut -f2)
    echo ""
    echo "account $slug --- try $tried: provider ${pid:0:12}... speed=$speed ---"
    local auth_resp created_id token socks_url
    auth_resp=$(api_post "/network/auth-client" "{\"proxy_config\": {\"initial_device_state\": {\"location\": {\"connect_location_id\": {\"client_id\": \"$pid\"}}}}}")
    echo "account $slug: auth-client result keys: $(echo "$auth_resp" | jq -r '(.proxy_config_result // {}) | keys | join(",")')"
    created_id=$(echo "$auth_resp" | jq -r '.proxy_config_result.client_id // .client_id // empty')
    token=$(echo "$auth_resp" | jq -r '.proxy_config_result.auth_token // empty')
    socks_url=$(echo "$auth_resp" | jq -r '.proxy_config_result.socks_proxy_url // empty')
    echo "account $slug: token present: $([ -n "$token" ] && echo yes || echo no) | socks_proxy_url present: $([ -n "$socks_url" ] && echo yes || echo no) | created client_id present: $([ -n "$created_id" ] && echo yes || echo no)"
    if [ -z "$token" ]; then
      echo "account $slug: NO auth_token issued"
      [ -n "$created_id" ] && api_post "/network/remove-client" "{\"client_id\": \"$created_id\"}" >/dev/null
      sleep 15
      continue
    fi
    local host port
    if [ -n "$socks_url" ]; then
      # NOTE: returned socks_proxy_url carries NO credentials (bare host:port);
      # the auth_token must be supplied as the SOCKS username.
      host=$(echo "$socks_url" | sed -E 's#^[a-z0-9+.-]+://([^@]*@)?([^:/]+):([0-9]+).*#\2#')
      port=$(echo "$socks_url" | sed -E 's#^[a-z0-9+.-]+://([^@]*@)?([^:/]+):([0-9]+).*#\3#')
    else
      host="crisp.bringyour.com"; port="7117"
    fi
    local socks="socks5h://${token}:@${host}:${port}"
    echo "account $slug: socks gateway host: $host port: $port"
    sleep 3
    # verify exit via ip-api through the SOCKS proxy (read .proxy/.hosting raw:
    # jq '// empty' swallows boolean false, which wrongly rejects clean nodes)
    local info status country region city isp org as proxy hosting qip
    info=$(curl -s -m 30 --socks5-hostname "$socks" "http://ip-api.com/json/?fields=status,country,regionName,city,isp,org,as,proxy,hosting,query")
    echo "account $slug: ip-api: $info"
    status=$(echo "$info" | jq -r '.status // empty')
    country=$(echo "$info" | jq -r '.country // empty')
    region=$(echo "$info" | jq -r '.regionName // empty')
    city=$(echo "$info" | jq -r '.city // empty')
    isp=$(echo "$info" | jq -r '.isp // empty')
    org=$(echo "$info" | jq -r '.org // empty')
    as=$(echo "$info" | jq -r '.as // empty')
    proxy=$(echo "$info" | jq -r '.proxy')
    hosting=$(echo "$info" | jq -r '.hosting')
    qip=$(echo "$info" | jq -r '.query // empty')
    local ok=1 reasons=""
    [ "$status" != "success" ] && { ok=0; reasons="$reasons status!=success;"; }
    [ "$country" != "United States" ] && { ok=0; reasons="$reasons country!=US;"; }
    [ "$proxy" != "false" ] || [ "$hosting" != "false" ] && { ok=0; reasons="$reasons proxy=$proxy hosting=$hosting;"; }
    echo "$org $isp" | grep -qiE "linode|akamai|amazon|aws|digitalocean|vultr|ovh|hetzner|google cloud|microsoft|azure|alibaba|tencent cloud|oracle cloud|datacenter|data center|hosting|choopa|colo" && { ok=0; reasons="$reasons org/isp looks datacenter;"; }
    [ -z "$city" ] || [ -z "$region" ] && { ok=0; reasons="$reasons missing city/region;"; }
    if [ "$ok" = "1" ]; then
      sleep 5
      local info2 qip2
      info2=$(curl -s -m 30 --socks5-hostname "$socks" "http://ip-api.com/json/?fields=status,query,country")
      echo "account $slug: re-check: $info2"
      qip2=$(echo "$info2" | jq -r '.query // empty')
      [ "$qip2" != "$qip" ] && { ok=0; reasons="$reasons exit IP changed on re-check;"; }
      if [ "$ok" = "1" ]; then
        local x xok
        x=$(curl -s -m 15 "http://ipwho.is/${qip}?fields=country,country_code,city")
        echo "account $slug: ipwho.is cross-check: $x"
        xok=$(echo "$x" | jq -r '.success // empty')
        if [ "$xok" = "false" ] || [ -z "$xok" ]; then
          echo "account $slug: ipwho.is unavailable/rate-limited, skipping cross-check (ip-api already confirmed US twice)"
        else
          local xcc
          xcc=$(echo "$x" | jq -r '.country_code // empty')
          [ "$xcc" != "US" ] && { ok=0; reasons="$reasons ipwho.is country!=US;"; }
        fi
      fi
    fi
    if [ "$ok" != "1" ]; then
      echo "account $slug: REJECT:$reasons"
      [ -n "$created_id" ] && { api_post "/network/remove-client" "{\"client_id\": \"$created_id\"}" >/dev/null; echo "account $slug: removed created client"; }
      sleep 15
      continue
    fi
    echo "account $slug: ACCEPTED candidate; running live tests"
    local code204 codex speed_out speed_bps dt
    code204=$(curl -s -m 30 -o /dev/null -w "%{http_code}" --socks5-hostname "$socks" "https://www.google.com/generate_204")
    codex=$(curl -s -m 30 -L -o /dev/null -w "%{http_code}" --socks5-hostname "$socks" "https://x.com/")
    speed_out=$(curl -s -m 60 -o /dev/null -w "%{speed_download} %{time_total}" --socks5-hostname "$socks" "https://speed.cloudflare.com/__down?bytes=1000000")
    speed_bps=$(echo "$speed_out" | awk '{print $1}')
    dt=$(echo "$speed_out" | awk '{print $2}')
    echo "account $slug: generate_204=$code204 x.com=$codex speed_download=$speed_bps B/s time_total=${dt}s"
    if [ "$code204" != "204" ] || [ "$codex" != "200" ] || [ -z "$speed_bps" ] || [ "${speed_bps%.*}" = "0" ]; then
      echo "account $slug: live test FAILED; removing"
      [ -n "$created_id" ] && api_post "/network/remove-client" "{\"client_id\": \"$created_id\"}" >/dev/null
      sleep 15
      continue
    fi
    local city_s isp_s link speed_kb now iv cipher
    city_s=$(echo "$city" | tr ' ' '-' | tr -cd 'A-Za-z0-9-.')
    isp_s=$(echo "$isp" | tr ' ' '-' | tr -cd 'A-Za-z0-9-.')
    link=$(printf 'socks://%s:@%s:%s#URnetwork-US-%s-%s-Clean' "$token" "$host" "$port" "$city_s" "$isp_s")
    speed_kb=$(awk -v b="$speed_bps" 'BEGIN{printf "%.1f", b/1024}')
    now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    # encrypt the link (AES-256-CBC, ENC_KEY from secrets, fresh random IV)
    iv=$(openssl rand -hex 16)
    printf '%s' "$link" | openssl enc -aes-256-cbc -K "$ENC_KEY" -iv "$iv" | base64 -w0 > /tmp/cipher.b64
    cipher=$(cat /tmp/cipher.b64)
    rm -f /tmp/cipher.b64
    jq -n --arg iv "$iv" --arg data "$cipher" '{iv: $iv, data: $data}' > "node-${slug}.json"
    jq -n \
      --arg tried "$tried" --arg exit_ip "$qip" --arg country "$country" \
      --arg region "$region" --arg city "$city" --arg isp "$isp" --arg org "$org" \
      --arg as "$as" --argjson proxy "$proxy" --argjson hosting "$hosting" \
      --arg socks_host "$host" --argjson socks_port "$port" \
      --arg generate_204 "$code204" --arg x_com "$codex" --arg speed_kbps "$speed_kb" \
      --arg updated_at "$now" \
      '{tried: ($tried|tonumber), exit_ip: $exit_ip, country: $country, region: $region,
        city: $city, isp: $isp, org: $org, as: $as, proxy: $proxy, hosting: $hosting,
        socks_host: $socks_host, socks_port: $socks_port,
        generate_204: $generate_204, x_com: $x_com, speed_kbps: ($speed_kbps|tonumber),
        updated_at: $updated_at}' > "status-${slug}.json"
    jq -n --arg created_client_id "$created_id" --arg provider_client_id "$pid" \
      --arg updated_at "$now" \
      '{created_client_id: $created_client_id, provider_client_id: $provider_client_id,
        updated_at: $updated_at}' > "state-${slug}.json"
    ACCT_SOCKS5=$(link_to_socks5 "$link")
    echo "account $slug: SUCCESS after $tried tries (exit $qip, $city, $isp)"
    return 0
  done
  echo ""
  echo "account $slug: ALL $tried TRIES FAILED"
  return 1
}

# ---------- staggered run: check ONE account, rebuild pool from all ----------
# One account per 30-minute run, rotating. Slot from the UTC 30-minute
# period index: ((hour*2 + minute/30) % 5) -> 0..4.
#   0 -> 04, 1 -> 07, 2 -> hackerbroxing, 3 -> prime8, 4 -> william88.
# Each account is checked once every 2.5 hours (5 runs x 30 min).
HOUR=$(date -u +%H)
MINUTE=$(date -u +%M)
PERIOD=$(( 10#$HOUR * 2 + 10#$MINUTE / 30 ))
SLOT=$(( PERIOD % 5 ))
ACCOUNTS_ARR=(04 07 hackerbroxing prime8 william88)
TARGET="${ACCOUNTS_ARR[$SLOT]}"
echo "staggered run: UTC ${HOUR}:${MINUTE} period $PERIOD -> slot $SLOT -> target account $TARGET"

# resolve the target account's API key
UPPER=$(echo "$TARGET" | tr '[:lower:]' '[:upper:]')
VAR="URN_API_KEY_${UPPER}"
KEY="${!VAR:-}"
if [ "$TARGET" = "04" ] && [ -z "$KEY" ]; then KEY="${URN_API_KEY:-}"; fi

TARGET_LIVE=0
if [ -z "$KEY" ]; then
  echo "account $TARGET: no API key configured, skipping this run"
else
  ACCT_SOCKS5=""
  if health_check_account "$TARGET"; then
    echo "account $TARGET: current node healthy"
    TARGET_LIVE=1
  elif redraw_account "$TARGET"; then
    echo "account $TARGET: new node drawn"
    TARGET_LIVE=1
  else
    echo "account $TARGET: no live node this run"
  fi
fi

# Build the pool from ALL accounts' stored node files, in FRESHNESS order
# (most recently checked first). The target (just checked this run) goes
# first, then the account checked 30 min ago, 60 min ago, etc. The other
# accounts are NOT health-checked this run (that's the stagger); their
# last-known nodes stay in the pool. The target account is included only
# if it was confirmed live this run (a failed redraw must not leave its
# dead node in the pool).
POOL=""          # comma-separated SOCKS5 values (tokens; never echoed)
POOL_COUNT=0
LIVE_SLUGS=""

# freshness order: SLOT (just now), SLOT-1 (30 min ago), SLOT-2 (60 min),
# SLOT-3 (90 min), SLOT-4 (120 min), wrapping around the 5 accounts.
ORDERED_SLUGS=""
for k in 0 1 2 3 4; do
  IDX=$(( (SLOT - k + 5) % 5 ))
  ORDERED_SLUGS="$ORDERED_SLUGS ${ACCOUNTS_ARR[$IDX]}"
done
echo "pool order by freshness:$ORDERED_SLUGS"

for SLUG in $ORDERED_SLUGS; do
  if [ "$SLUG" = "$TARGET" ] && [ "$TARGET_LIVE" != "1" ]; then
    echo "account $SLUG: target this run but not live, excluded from pool"
    continue
  fi
  ACCT_SOCKS5=""
  if load_account_socks5 "$SLUG"; then
    if [ -z "$POOL" ]; then POOL="$ACCT_SOCKS5"; else POOL="$POOL,$ACCT_SOCKS5"; fi
    POOL_COUNT=$((POOL_COUNT+1))
    LIVE_SLUGS="$LIVE_SLUGS $SLUG"
  else
    echo "account $SLUG: no stored node file, not in pool"
  fi
done

if [ "$POOL_COUNT" -eq 0 ]; then
  echo ""
  echo "NO LIVE NODE in any account, pool empty; leaving panel #4 as-is"
  exit 2
fi

echo ""
echo "live nodes in pool: $POOL_COUNT ($LIVE_SLUGS )"

# ---------- sync panel #4 to the pool ----------
PANEL4_OK=false
if sync_panel4 "$POOL"; then PANEL4_OK=true; else echo "WARNING: panel #4 sync failed; nodes are published, panel will retry next run"; fi
PANEL4_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)

# ---------- combined public status (metadata only, NO tokens) ----------
NOW=$(date -u +%Y-%m-%dT%H:%M:%SZ)
: > /tmp/nodes.jsonl
for SLUG in $LIVE_SLUGS; do
  jq --arg acct "$SLUG" '. + {account: $acct}' "status-${SLUG}.json" >> /tmp/nodes.jsonl
done
NODES_JSON=$(jq -s '.' /tmp/nodes.jsonl)
rm -f /tmp/nodes.jsonl
jq -n --argjson nodes "$NODES_JSON" --argjson pool_count "$POOL_COUNT" \
  --argjson panel4_updated "$PANEL4_OK" --arg panel4_updated_at "$PANEL4_AT" \
  --arg updated_at "$NOW" \
  '{nodes: $nodes, pool_count: $pool_count, panel4_updated: $panel4_updated,
    panel4_updated_at: $panel4_updated_at, updated_at: $updated_at}' > status.json
cat status.json
echo "POOL OK: $POOL_COUNT live node(s), panel #4 sync: $PANEL4_OK"
exit 0
