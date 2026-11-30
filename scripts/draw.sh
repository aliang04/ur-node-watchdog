#!/bin/bash
# URnetwork clean US residential node watchdog (GitHub Action version).
# Adapted from the verified urn-draw.sh (ran on Stockholm 2026-11-30).
# - URN_API_KEY and ENC_KEY come from environment (GitHub Secrets).
# - PANEL4_PASSWORD (GitHub Secret) lets it keep CFPilot panel #4's SOCKS5
#   in sync with the current node: after a healthy check and after every
#   redraw it PUTs the panel's /config so the panel follows the node.
#   If the panel sync fails, the node is still published and the next run
#   retries the sync (panel4_updated in status.json records the outcome).
# - First health-checks the current node (decrypt node.json, test it).
#   Only redraws when it is dead or missing.
# - Free tier allows 1 active proxy: the old client is removed before drawing.
# - Never prints api_key or auth_token. Writes node.json (encrypted SOCKS link),
#   status.json (public metadata, no token) and state.json (client_id).
# - Exit 0: node healthy, or new node published. Exit 2: all tries failed.
set -u
API="https://api.bringyour.com"
KEY="${URN_API_KEY:-}"
ENC_KEY="${ENC_KEY:-}"
[ -z "$KEY" ] && { echo "URN_API_KEY is empty"; exit 1; }
[ -z "$ENC_KEY" ] && { echo "ENC_KEY is empty"; exit 1; }

api_post() { # $1=path $2=json-body ; prints response body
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
# Ensures CFPilot panel #4's SOCKS5 equals the current node, so the panel
# follows every redraw. Uses the panel's own API (login -> PUT /config).
# PANEL4_PASSWORD comes from GitHub Secrets; never printed.
PANEL4_BASE="${PANEL4_BASE:-https://ozcu6b27y5.pages.dev}"
PANEL4_PASSWORD="${PANEL4_PASSWORD:-}"
PANEL4_JAR="/tmp/panel4-cookies.txt"
sync_panel4() { # $1 = desired socks5 value (TOKEN@host:port)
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
  if [ "$cur" = "$want" ]; then echo "panel #4 updated to current node"; return 0; fi
  echo "panel #4 update verification failed"
  return 1
}

# ---------- 1. health-check current node ----------
if [ -f node.json ]; then
  IV=$(jq -r '.iv // empty' node.json)
  DATA=$(jq -r '.data // empty' node.json)
  if [ -n "$IV" ] && [ -n "$DATA" ]; then
    echo "$DATA" | base64 -d > /tmp/cipher.bin 2>/dev/null
    if openssl enc -d -aes-256-cbc -K "$ENC_KEY" -iv "$IV" -in /tmp/cipher.bin -out /tmp/link.txt 2>/dev/null; then
      CUR_LINK=$(cat /tmp/link.txt)
      CUR_SOCKS=$(socks_curl_url "$CUR_LINK")
      CODE=$(curl -s -m 15 -o /dev/null -w "%{http_code}" --socks5-hostname "$CUR_SOCKS" "https://www.google.com/generate_204")
      echo "health-check current node: generate_204=$CODE"
      if [ "$CODE" = "204" ]; then
        echo "current node healthy"
        WANT5=$(link_to_socks5 "$CUR_LINK")
        rm -f /tmp/cipher.bin /tmp/link.txt
        if sync_panel4 "$WANT5"; then
          [ -f status.json ] && jq '.panel4_updated = true' status.json > /tmp/status.json && mv /tmp/status.json status.json
          echo "panel #4 in sync, nothing to do"
        else
          echo "WARNING: panel #4 sync failed; will retry next run"
          [ -f status.json ] && jq '.panel4_updated = false' status.json > /tmp/status.json && mv /tmp/status.json status.json
        fi
        exit 0
      fi
    else
      echo "node.json decrypt failed, treating as missing"
    fi
  fi
  rm -f /tmp/cipher.bin /tmp/link.txt
fi
echo "current node dead or missing, redrawing"

# ---------- 2. remove old proxy (free tier: 1 active proxy max) ----------
if [ -f state.json ]; then
  OLD_ID=$(jq -r '.created_client_id // empty' state.json)
  if [ -n "$OLD_ID" ]; then
    echo "removing old client"
    api_post "/network/remove-client" "{\"client_id\": \"$OLD_ID\"}" >/dev/null
    sleep 5
  fi
fi

# ---------- 3. US location_id ----------
LOC_RESP=$(api_post "/network/find-provider-locations" '{"query": "United States"}')
US_ID=$(echo "$LOC_RESP" | jq -r '.locations[] | select(.location_type=="country" and (.name|test("United States"))) | .location_id' | head -n1)
if [ -z "$US_ID" ] || [ "$US_ID" = "null" ]; then
  echo "US country location_id not found. Response keys: $(echo "$LOC_RESP" | jq -r 'keys | join(",")')"
  exit 1
fi
echo "US location_id found"

# ---------- 4. provider list, fastest first (top 20) ----------
PROV_RESP=$(api_post "/network/find-providers2" "{\"specs\": [{\"location_id\": \"$US_ID\"}]}")
PROV_COUNT=$(echo "$PROV_RESP" | jq -r '(.providers // .clients // []) | length')
echo "providers returned: $PROV_COUNT"
mapfile -t PROVIDERS < <(echo "$PROV_RESP" | jq -r '(.providers // .clients // []) | sort_by(-(.estimated_bytes_per_second // 0)) | .[0:20][] | "\(.client_id)\t\(.estimated_bytes_per_second // 0)"')

tried=0
for line in "${PROVIDERS[@]}"; do
  [ "$tried" -ge 20 ] && break
  tried=$((tried+1))
  PID=$(echo "$line" | cut -f1)
  SPEED=$(echo "$line" | cut -f2)
  echo ""
  echo "--- try $tried: provider ${PID:0:12}... speed=$SPEED ---"
  AUTH_RESP=$(api_post "/network/auth-client" "{\"proxy_config\": {\"initial_device_state\": {\"location\": {\"connect_location_id\": {\"client_id\": \"$PID\"}}}}}")
  echo "auth-client result keys: $(echo "$AUTH_RESP" | jq -r '(.proxy_config_result // {}) | keys | join(",")')"
  CREATED_ID=$(echo "$AUTH_RESP" | jq -r '.proxy_config_result.client_id // .client_id // empty')
  TOKEN=$(echo "$AUTH_RESP" | jq -r '.proxy_config_result.auth_token // empty')
  SOCKS_URL=$(echo "$AUTH_RESP" | jq -r '.proxy_config_result.socks_proxy_url // empty')
  echo "token present: $([ -n "$TOKEN" ] && echo yes || echo no) | socks_proxy_url present: $([ -n "$SOCKS_URL" ] && echo yes || echo no) | created client_id present: $([ -n "$CREATED_ID" ] && echo yes || echo no)"
  if [ -z "$TOKEN" ]; then
    echo "NO auth_token issued"
    [ -n "$CREATED_ID" ] && api_post "/network/remove-client" "{\"client_id\": \"$CREATED_ID\"}" >/dev/null
    sleep 15
    continue
  fi
  if [ -n "$SOCKS_URL" ]; then
    # NOTE: returned socks_proxy_url carries NO credentials (bare host:port);
    # the auth_token must be supplied as the SOCKS username.
    HOST=$(echo "$SOCKS_URL" | sed -E 's#^[a-z0-9+.-]+://([^@]*@)?([^:/]+):([0-9]+).*#\2#')
    PORT=$(echo "$SOCKS_URL" | sed -E 's#^[a-z0-9+.-]+://([^@]*@)?([^:/]+):([0-9]+).*#\3#')
  else
    HOST="crisp.bringyour.com"; PORT="7117"
  fi
  SOCKS="socks5h://${TOKEN}:@${HOST}:${PORT}"
  echo "socks gateway host: $HOST port: $PORT"
  sleep 3
  # verify exit via ip-api through the SOCKS proxy (read .proxy/.hosting raw:
  # jq '// empty' swallows boolean false, which wrongly rejects clean nodes)
  INFO=$(curl -s -m 30 --socks5-hostname "$SOCKS" "http://ip-api.com/json/?fields=status,country,regionName,city,isp,org,as,proxy,hosting,query")
  echo "ip-api: $INFO"
  STATUS=$(echo "$INFO" | jq -r '.status // empty')
  COUNTRY=$(echo "$INFO" | jq -r '.country // empty')
  REGION=$(echo "$INFO" | jq -r '.regionName // empty')
  CITY=$(echo "$INFO" | jq -r '.city // empty')
  ISP=$(echo "$INFO" | jq -r '.isp // empty')
  ORG=$(echo "$INFO" | jq -r '.org // empty')
  AS=$(echo "$INFO" | jq -r '.as // empty')
  PROXY=$(echo "$INFO" | jq -r '.proxy')
  HOSTING=$(echo "$INFO" | jq -r '.hosting')
  QIP=$(echo "$INFO" | jq -r '.query // empty')
  OK=1; REASONS=""
  [ "$STATUS" != "success" ] && { OK=0; REASONS="$REASONS status!=success;"; }
  [ "$COUNTRY" != "United States" ] && { OK=0; REASONS="$REASONS country!=US;"; }
  [ "$PROXY" != "false" ] || [ "$HOSTING" != "false" ] && { OK=0; REASONS="$REASONS proxy=$PROXY hosting=$HOSTING;"; }
  echo "$ORG $ISP" | grep -qiE "linode|akamai|amazon|aws|digitalocean|vultr|ovh|hetzner|google cloud|microsoft|azure|alibaba|tencent cloud|oracle cloud|datacenter|data center|hosting|choopa|colo" && { OK=0; REASONS="$REASONS org/isp looks datacenter;"; }
  [ -z "$CITY" ] || [ -z "$REGION" ] && { OK=0; REASONS="$REASONS missing city/region;"; }
  if [ "$OK" = "1" ]; then
    sleep 5
    INFO2=$(curl -s -m 30 --socks5-hostname "$SOCKS" "http://ip-api.com/json/?fields=status,query,country")
    echo "re-check: $INFO2"
    QIP2=$(echo "$INFO2" | jq -r '.query // empty')
    [ "$QIP2" != "$QIP" ] && { OK=0; REASONS="$REASONS exit IP changed on re-check;"; }
    if [ "$OK" = "1" ]; then
      X=$(curl -s -m 15 "http://ipwho.is/${QIP}?fields=country,country_code,city")
      echo "ipwho.is cross-check: $X"
      XOK=$(echo "$X" | jq -r '.success // empty')
      if [ "$XOK" = "false" ] || [ -z "$XOK" ]; then
        echo "ipwho.is unavailable/rate-limited, skipping cross-check (ip-api already confirmed US twice)"
      else
        XCC=$(echo "$X" | jq -r '.country_code // empty')
        [ "$XCC" != "US" ] && { OK=0; REASONS="$REASONS ipwho.is country!=US;"; }
      fi
    fi
  fi
  if [ "$OK" != "1" ]; then
    echo "REJECT:$REASONS"
    [ -n "$CREATED_ID" ] && { api_post "/network/remove-client" "{\"client_id\": \"$CREATED_ID\"}" >/dev/null; echo "removed created client"; }
    sleep 15
    continue
  fi
  echo "ACCEPTED candidate; running live tests"
  CODE204=$(curl -s -m 30 -o /dev/null -w "%{http_code}" --socks5-hostname "$SOCKS" "https://www.google.com/generate_204")
  CODEX=$(curl -s -m 30 -L -o /dev/null -w "%{http_code}" --socks5-hostname "$SOCKS" "https://x.com/")
  SPEED_OUT=$(curl -s -m 60 -o /dev/null -w "%{speed_download} %{time_total}" --socks5-hostname "$SOCKS" "https://speed.cloudflare.com/__down?bytes=1000000")
  SPEED_BPS=$(echo "$SPEED_OUT" | awk '{print $1}')
  DT=$(echo "$SPEED_OUT" | awk '{print $2}')
  echo "generate_204=$CODE204 x.com=$CODEX speed_download=$SPEED_BPS B/s time_total=${DT}s"
  if [ "$CODE204" != "204" ] || [ "$CODEX" != "200" ] || [ -z "$SPEED_BPS" ] || [ "${SPEED_BPS%.*}" = "0" ]; then
    echo "live test FAILED; removing"
    [ -n "$CREATED_ID" ] && api_post "/network/remove-client" "{\"client_id\": \"$CREATED_ID\"}" >/dev/null
    sleep 15
    continue
  fi
  CITY_S=$(echo "$CITY" | tr ' ' '-' | tr -cd 'A-Za-z0-9-.')
  ISP_S=$(echo "$ISP" | tr ' ' '-' | tr -cd 'A-Za-z0-9-.')
  LINK=$(printf 'socks://%s:@%s:%s#URnetwork-US-%s-%s-Clean' "$TOKEN" "$HOST" "$PORT" "$CITY_S" "$ISP_S")
  SPEED_KB=$(awk -v b="$SPEED_BPS" 'BEGIN{printf "%.1f", b/1024}')
  NOW=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  # encrypt the link (AES-256-CBC, ENC_KEY from secrets, fresh random IV)
  IV=$(openssl rand -hex 16)
  printf '%s' "$LINK" | openssl enc -aes-256-cbc -K "$ENC_KEY" -iv "$IV" | base64 -w0 > /tmp/cipher.b64
  CIPHER=$(cat /tmp/cipher.b64)
  rm -f /tmp/cipher.b64
  jq -n --arg iv "$IV" --arg data "$CIPHER" '{iv: $iv, data: $data}' > node.json
  # sync panel #4 to the new node (panel follows every redraw)
  WANT5=$(link_to_socks5 "$LINK")
  if sync_panel4 "$WANT5"; then PANEL4_OK=true; else PANEL4_OK=false; echo "WARNING: panel #4 sync failed; node is published, panel will retry next run"; fi
  PANEL4_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  jq -n \
    --arg tried "$tried" --arg exit_ip "$QIP" --arg country "$COUNTRY" \
    --arg region "$REGION" --arg city "$CITY" --arg isp "$ISP" --arg org "$ORG" \
    --arg as "$AS" --argjson proxy "$PROXY" --argjson hosting "$HOSTING" \
    --arg socks_host "$HOST" --argjson socks_port "$PORT" \
    --arg generate_204 "$CODE204" --arg x_com "$CODEX" --arg speed_kbps "$SPEED_KB" \
    --argjson panel4_updated "$PANEL4_OK" --arg panel4_updated_at "$PANEL4_AT" \
    --arg updated_at "$NOW" \
    '{tried: ($tried|tonumber), exit_ip: $exit_ip, country: $country, region: $region,
      city: $city, isp: $isp, org: $org, as: $as, proxy: $proxy, hosting: $hosting,
      socks_host: $socks_host, socks_port: $socks_port,
      generate_204: $generate_204, x_com: $x_com, speed_kbps: ($speed_kbps|tonumber),
      panel4_updated: $panel4_updated, panel4_updated_at: $panel4_updated_at,
      updated_at: $updated_at}' > status.json
  jq -n --arg created_client_id "$CREATED_ID" --arg provider_client_id "$PID" \
    --arg updated_at "$NOW" \
    '{created_client_id: $created_client_id, provider_client_id: $provider_client_id,
      updated_at: $updated_at}' > state.json
  echo "SUCCESS after $tried tries"
  cat status.json
  exit 0
done
echo ""
echo "ALL $tried TRIES FAILED, stopping as instructed"
exit 2
