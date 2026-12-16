# ------------------------------------------------------------------------------
# Module : 90_diag_unlock.sh
# Layer  : Diagnostics
# Purpose: Streaming, AI, and CDN unlock probe engine and interactive menu
# ------------------------------------------------------------------------------

UNLOCK_UA='Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36'
UNLOCK_GOOGLE_COOKIE='CONSENT=YES+cb.20210328-17-p0.en+FX+999; SOCS=CAESHAgBEhJnd3NfMjAyNDA5MDUtMF9SQzIaAmVuIAEaBgiA_N62Bg'

unlock_curl_do(){
  local mode=$1 hdr=$2 body=$3 url=$4; shift 4
  local meta="" rc=0 attempt=0
  local -a extra=()
  while :; do
    : >"$hdr"; : >"$body"
    rc=0; meta=""
    UNLOCK_CURL_RC=0
    UNLOCK_HTTP_CODE="000"
    UNLOCK_EFF_URL=""
    extra=()
    [ "$attempt" -gt 0 ] && extra+=(--http1.1)
    meta=$(curl -"$mode" --noproxy '*' --compressed -sS --connect-timeout 4 --max-time 10 \
      -A "$UNLOCK_UA" -H "Accept-Language: en-US,en;q=0.9" \
      -D "$hdr" -o "$body" -w '%{http_code}\t%{url_effective}' "${extra[@]}" "$@" "$url" 2>/dev/null) || rc=$?
    UNLOCK_CURL_RC=$rc
    if [ -n "$meta" ]; then
      UNLOCK_HTTP_CODE=${meta%%$'\t'*}
      UNLOCK_EFF_URL=${meta#*$'\t'}
    fi
    [ "$rc" -eq 0 ] && [ "$UNLOCK_HTTP_CODE" != "000" ] && return 0
    case "$rc" in
      16|18|28|35|52|55|56|92)
        [ "$attempt" -lt 1 ] || return 1
        attempt=$((attempt + 1)) ;;
      *) return 1 ;;
    esac
  done
}

unlock_curl_err_result(){
  local mode=$1 rc=$2
  if [ "$rc" = "6" ]; then
    [ "$mode" = "6" ] && printf 'na|不支持v6' || printf 'err|解析失败'
  elif [ "$rc" = "28" ]; then
    printf 'err|连接超时'
  elif [ "$rc" = "47" ]; then
    printf 'err|重定向过多'
  else
    printf 'err|不可达'
  fi
}

unlock_sanitize_cc(){
  local cc=${1^^}
  [[ "$cc" =~ ^[A-Z]{2,3}$ ]] && printf '%s' "$cc"
}

unlock_iso3_to_iso2(){
  case "${1^^}" in
    USA) printf 'US' ;; GBR) printf 'GB' ;; JPN) printf 'JP' ;; SGP) printf 'SG' ;;
    TWN) printf 'TW' ;; HKG) printf 'HK' ;; MAC) printf 'MO' ;; KOR) printf 'KR' ;;
    DEU) printf 'DE' ;; FRA) printf 'FR' ;; CAN) printf 'CA' ;; AUS) printf 'AU' ;;
    NLD) printf 'NL' ;; IND) printf 'IN' ;; BRA) printf 'BR' ;; CHN) printf 'CN' ;;
    RUS) printf 'RU' ;; IDN) printf 'ID' ;; MYS) printf 'MY' ;; THA) printf 'TH' ;;
    VNM) printf 'VN' ;; PHL) printf 'PH' ;; ITA) printf 'IT' ;; ESP) printf 'ES' ;;
    CHE) printf 'CH' ;; SWE) printf 'SE' ;; NOR) printf 'NO' ;; FIN) printf 'FI' ;;
    POL) printf 'PL' ;; TUR) printf 'TR' ;; ARE) printf 'AE' ;; SAU) printf 'SA' ;;
    ARG) printf 'AR' ;; MEX) printf 'MX' ;; NZL) printf 'NZ' ;; ZAF) printf 'ZA' ;;
    UKR) printf 'UA' ;; IRL) printf 'IE' ;; AUT) printf 'AT' ;; BEL) printf 'BE' ;;
    PRT) printf 'PT' ;; DNK) printf 'DK' ;; ISR) printf 'IL' ;; KAZ) printf 'KZ' ;;
    UZB) printf 'UZ' ;; CZE) printf 'CZ' ;; ROU) printf 'RO' ;; HUN) printf 'HU' ;;
    GRC) printf 'GR' ;; BGR) printf 'BG' ;; HRV) printf 'HR' ;; SVK) printf 'SK' ;;
    LTU) printf 'LT' ;; LVA) printf 'LV' ;; EST) printf 'EE' ;; LUX) printf 'LU' ;;
    ISL) printf 'IS' ;; EGY) printf 'EG' ;; NGA) printf 'NG' ;; KEN) printf 'KE' ;;
    COL) printf 'CO' ;; CHL) printf 'CL' ;; PER) printf 'PE' ;; PAK) printf 'PK' ;;
    BGD) printf 'BD' ;; LKA) printf 'LK' ;; MMR) printf 'MM' ;; KHM) printf 'KH' ;;
    LAO) printf 'LA' ;; CYP) printf 'CY' ;; MLT) printf 'MT' ;; GEO) printf 'GE' ;;
    ARM) printf 'AM' ;; AZE) printf 'AZ' ;; MDA) printf 'MD' ;; SRB) printf 'RS' ;;
    BLR) printf 'BY' ;; PRK) printf 'KP' ;; IRN) printf 'IR' ;; SYR) printf 'SY' ;;
    CUB) printf 'CU' ;; VEN) printf 'VE' ;; MAR) printf 'MA' ;;
    TUN) printf 'TN' ;; DZA) printf 'DZ' ;; *) unlock_sanitize_cc "$1" ;;
  esac
}

unlock_hdr_val(){
  awk -v k="${2,,}:" '{
    gsub(/\r/, "")
    if (index(tolower($0), k) == 1) {
      val = substr($0, length(k) + 1)
      sub(/^[[:space:]]+/, "", val)
      sub(/[[:space:]]+$/, "", val)
      last = val
    }
  } END { print last }' "$1" 2>/dev/null
}

unlock_cf_trace_loc(){
  local mode=$1 url=$2 hdr=$3 body=$4
  if unlock_curl_do "$mode" "$hdr" "$body" "$url"; then
    awk -F= '$1=="loc"{gsub(/\r/,"",$2); if($2 ~ /^[A-Za-z][A-Za-z]$/) print toupper($2); exit}' "$body" 2>/dev/null
  fi
}

unlock_is_cf_challenge(){
  local hdr=$1 body=$2
  grep -qiE '^cf-mitigated:[[:space:]]*challenge' "$hdr" 2>/dev/null && return 0
  grep -qiE 'Just a moment|cf-chl-|Attention Required!|Enable JavaScript and cookies to continue' "$body" 2>/dev/null
}

unlock_is_google_sorry(){
  local body=$1
  [ "$UNLOCK_HTTP_CODE" = "429" ] && return 0
  [[ "$UNLOCK_EFF_URL" =~ sorry\.google\.com|google\.com/sorry|/sorry/index ]] && return 0
  grep -qiE 'unusual traffic from|our systems have detected|unaddressed abuse|/sorry/index|g-recaptcha' "$body" 2>/dev/null
}

unlock_probe_chatgpt(){
  local mode=$1 pfx=$2
  local hdr="${pfx}.hdr" body="${pfx}.body" loc=""
  loc=$(unlock_cf_trace_loc "$mode" "https://chatgpt.com/cdn-cgi/trace" "$hdr" "$body")
  if ! unlock_curl_do "$mode" "$hdr" "$body" "https://chatgpt.com/" -L --max-redirs 3; then
    unlock_curl_err_result "$mode" "$UNLOCK_CURL_RC"; return
  fi
  if grep -qiE 'unsupported_country|not available in your country|services are not available' "$body" 2>/dev/null; then
    printf 'fail|未解锁%s' "${loc:+ ($loc)}"
  elif unlock_is_cf_challenge "$hdr" "$body"; then
    printf 'blocked|风控拦截%s' "${loc:+ ($loc)}"
  elif [ "$UNLOCK_HTTP_CODE" = "429" ]; then
    printf 'blocked|请求受限%s' "${loc:+ ($loc)}"
  elif [ "$UNLOCK_HTTP_CODE" = "403" ]; then
    printf 'fail|未解锁%s' "${loc:+ ($loc)}"
  elif [ "$UNLOCK_HTTP_CODE" = "200" ]; then
    printf 'ok|解锁%s' "${loc:+ ($loc)}"
  else
    printf 'fail|异常(%s)%s' "$UNLOCK_HTTP_CODE" "${loc:+ ($loc)}"
  fi
}

unlock_probe_claude(){
  local mode=$1 pfx=$2
  local hdr="${pfx}.hdr" body="${pfx}.body" loc=""
  loc=$(unlock_cf_trace_loc "$mode" "https://claude.ai/cdn-cgi/trace" "$hdr" "$body")
  if ! unlock_curl_do "$mode" "$hdr" "$body" "https://claude.ai/login" -L --max-redirs 3; then
    unlock_curl_err_result "$mode" "$UNLOCK_CURL_RC"; return
  fi
  if [[ "$UNLOCK_EFF_URL" =~ unavailable|unsupported ]] || grep -qiE 'app-unavailable-in-region|unavailable in your region|not available in your country' "$body" 2>/dev/null; then
    printf 'fail|未解锁%s' "${loc:+ ($loc)}"
  elif [ "$UNLOCK_HTTP_CODE" = "403" ] && unlock_is_cf_challenge "$hdr" "$body"; then
    if unlock_curl_do "$mode" "$hdr" "$body" "https://api.anthropic.com/v1/messages" -X POST -H "content-type: application/json" -d '{}' &&
       [[ "$UNLOCK_HTTP_CODE" =~ ^(401|400|405)$ ]] &&
       ! grep -qiE 'unsupported|not available in your|region' "$body" 2>/dev/null; then
      printf 'ok|解锁%s' "${loc:+ ($loc)}"
    else
      printf 'blocked|风控拦截%s' "${loc:+ ($loc)}"
    fi
  elif [ "$UNLOCK_HTTP_CODE" = "429" ]; then
    printf 'blocked|请求受限%s' "${loc:+ ($loc)}"
  elif [ "$UNLOCK_HTTP_CODE" = "403" ]; then
    printf 'fail|未解锁%s' "${loc:+ ($loc)}"
  elif [ "$UNLOCK_HTTP_CODE" = "200" ]; then
    printf 'ok|解锁%s' "${loc:+ ($loc)}"
  else
    printf 'fail|异常(%s)%s' "$UNLOCK_HTTP_CODE" "${loc:+ ($loc)}"
  fi
}

unlock_probe_gemini(){
  local mode=$1 pfx=$2
  local hdr="${pfx}.hdr" body="${pfx}.body" cc3="" loc=""
  if ! unlock_curl_do "$mode" "$hdr" "$body" "https://gemini.google.com/app" -L --max-redirs 8 -H "Cookie: $UNLOCK_GOOGLE_COOKIE"; then
    unlock_curl_err_result "$mode" "$UNLOCK_CURL_RC"; return
  fi
  if unlock_is_google_sorry "$body"; then
    printf 'blocked|触发验证'; return
  fi
  cc3=$(grep -oE ',2,1,200,"[A-Z]{3}"' "$body" 2>/dev/null | head -1 | sed -E 's/.*,"([A-Z]{3})"$/\1/')
  [ -n "$cc3" ] && loc=$(unlock_iso3_to_iso2 "$cc3")
  if [ -z "$loc" ]; then
    loc=$(grep -oE '"countryCode"[[:space:]]*:[[:space:]]*"[A-Z]{2}"' "$body" 2>/dev/null | head -1 | sed -E 's/.*"([A-Z]{2})"$/\1/')
    loc=$(unlock_sanitize_cc "$loc")
  fi
  if [ "$UNLOCK_HTTP_CODE" = "403" ]; then
    printf 'blocked|风控拦截%s' "${loc:+ ($loc)}"
  elif [ "$loc" = "CN" ] || grep -q 'www\.google\.cn' "$body" 2>/dev/null; then
    printf 'fail|送中 (CN)'
  elif [ "$UNLOCK_HTTP_CODE" = "451" ] || [[ "$UNLOCK_EFF_URL" =~ unavailable|supported-countries|/faq ]] ||
     grep -qiE "isn't currently supported|not available in your country|currently unavailable in your|not supported in your|不支持该|暂不支持" "$body" 2>/dev/null; then
    printf 'fail|未解锁%s' "${loc:+ ($loc)}"
  elif [ "$UNLOCK_HTTP_CODE" = "200" ] && grep -q 'BardChatUi' "$body" 2>/dev/null; then
    if unlock_curl_do "$mode" "$hdr" "$body" "https://aistudio.google.com/" -I -L --max-redirs 3 &&
       [[ "$UNLOCK_EFF_URL" =~ available-regions ]]; then
      printf 'partial|仅网页%s' "${loc:+ ($loc)}"
    else
      printf 'ok|解锁%s' "${loc:+ ($loc)}"
    fi
  else
    printf 'fail|未解锁%s' "${loc:+ ($loc)}"
  fi
}

unlock_probe_grok(){
  local mode=$1 pfx=$2
  local hdr="${pfx}.hdr" body="${pfx}.body" loc="" 
  loc=$(unlock_cf_trace_loc "$mode" "https://grok.com/cdn-cgi/trace" "$hdr" "$body")
  if ! unlock_curl_do "$mode" "$hdr" "$body" "https://grok.com/" -L --max-redirs 3; then
    unlock_curl_err_result "$mode" "$UNLOCK_CURL_RC"; return
  fi
  if [ -z "$loc" ]; then
    loc=$(grep -oE '\\"countryCode\\":\\"[A-Z]{2}\\"' "$body" 2>/dev/null | head -1 | sed -E 's/.*\\"([A-Z]{2})\\"$/\1/')
    loc=$(unlock_sanitize_cc "$loc")
  fi
  if grep -qiE 'not available in your country|not available in your region|restricted in your region|country is not supported' "$body" 2>/dev/null; then
    printf 'fail|未解锁%s' "${loc:+ ($loc)}"; return
  elif [ "$UNLOCK_HTTP_CODE" = "403" ] && unlock_is_cf_challenge "$hdr" "$body"; then
    if unlock_curl_do "$mode" "$hdr" "$body" "https://api.x.ai/v1/models" &&
       [[ "$UNLOCK_HTTP_CODE" =~ ^(401|400)$ ]] &&
       ! grep -qiE 'unsupported|not available in your|region' "$body" 2>/dev/null; then
      printf 'partial|仅API%s' "${loc:+ ($loc)}"
    else
      printf 'blocked|风控拦截%s' "${loc:+ ($loc)}"
    fi
    return
  elif [ "$UNLOCK_HTTP_CODE" = "429" ]; then
    printf 'blocked|请求受限%s' "${loc:+ ($loc)}"; return
  elif [ "$UNLOCK_HTTP_CODE" = "403" ] || [ "$UNLOCK_HTTP_CODE" = "451" ]; then
    printf 'fail|未解锁%s' "${loc:+ ($loc)}"; return
  elif [ "$UNLOCK_HTTP_CODE" != "200" ]; then
    printf 'fail|异常(%s)%s' "$UNLOCK_HTTP_CODE" "${loc:+ ($loc)}"; return
  fi

  if unlock_curl_do "$mode" "$hdr" "$body" "https://grok.com/rest/app-chat/conversations"; then
    if [ "$UNLOCK_HTTP_CODE" = "401" ] || [ "$UNLOCK_HTTP_CODE" = "200" ]; then
      :
    elif grep -qiE 'not available|unsupported|country|region' "$body" 2>/dev/null && ! grep -qi 'unauthenticated' "$body" 2>/dev/null; then
      printf 'fail|未解锁%s' "${loc:+ ($loc)}"; return
    elif [ "$UNLOCK_HTTP_CODE" = "403" ]; then
      printf 'blocked|风控拦截%s' "${loc:+ ($loc)}"; return
    fi
  fi
  printf 'ok|解锁%s' "${loc:+ ($loc)}" 
}

unlock_netflix_extract_region(){
  local hdr=$1 eff_url=$2 body=$3 orig_url="" cc=""
  orig_url=$(unlock_hdr_val "$hdr" "x-originating-url")
  [ -n "$orig_url" ] || orig_url="$eff_url"
  if [[ "$orig_url" =~ netflix\.com/([a-zA-Z]{2})(-[a-zA-Z]+)?/title/ ]]; then
    cc=${BASH_REMATCH[1]}
  elif [[ "$orig_url" =~ netflix\.com/title/ ]]; then
    cc="US"
  fi
  if [ -z "$cc" ]; then
    cc=$(grep -oE '"(countryCode|currentCountry)"[[:space:]]*:[[:space:]]*"[A-Z]{2}"' "$body" 2>/dev/null | head -1 | sed -E 's/.*"([A-Z]{2})"$/\1/')
  fi
  unlock_sanitize_cc "$cc"
}

unlock_probe_netflix(){
  local mode=$1 pfx=$2
  local hdr="${pfx}.hdr" body="${pfx}.body" loc=""
  if ! unlock_curl_do "$mode" "$hdr" "$body" "https://www.netflix.com/title/81280792" -L --max-redirs 3; then
    unlock_curl_err_result "$mode" "$UNLOCK_CURL_RC"; return
  fi
  if [ "$UNLOCK_HTTP_CODE" = "200" ]; then
    loc=$(unlock_netflix_extract_region "$hdr" "$UNLOCK_EFF_URL" "$body")
    printf 'ok|完整解锁%s' "${loc:+ ($loc)}"
  elif [ "$UNLOCK_HTTP_CODE" = "404" ] || [ "$UNLOCK_HTTP_CODE" = "403" ]; then
    if ! unlock_curl_do "$mode" "$hdr" "$body" "https://www.netflix.com/title/80018499" -L --max-redirs 3; then
      unlock_curl_err_result "$mode" "$UNLOCK_CURL_RC"; return
    fi
    if [ "$UNLOCK_HTTP_CODE" = "200" ]; then
      loc=$(unlock_netflix_extract_region "$hdr" "$UNLOCK_EFF_URL" "$body")
      printf 'orig|仅自制剧%s' "${loc:+ ($loc)}"
    elif [ "$UNLOCK_HTTP_CODE" = "403" ]; then
      printf 'blocked|风控拦截'
    else
      printf 'fail|未解锁'
    fi
  else
    printf 'fail|异常(%s)' "$UNLOCK_HTTP_CODE"
  fi
}

unlock_probe_disney(){
  local mode=$1 pfx=$2
  local hdr="${pfx}.hdr" body="${pfx}.body" assertion="" token="" loc=""
  local auth='Bearer ZGlzbmV5JmJyb3dzZXImMS4wLjA.Cu56AgSfBTDag5NiRA81oLHkDZfu5L3CKadnefEAY84'
  if ! unlock_curl_do "$mode" "$hdr" "$body" "https://disney.api.edge.bamgrid.com/devices" \
    -X POST -H "Authorization: $auth" -H "Content-Type: application/json; charset=UTF-8" \
    -d '{"deviceFamily":"browser","applicationRuntime":"chrome","deviceProfile":"windows","attributes":{}}'; then
    unlock_curl_err_result "$mode" "$UNLOCK_CURL_RC"; return
  fi
  assertion=$(jq -r '.assertion // empty' "$body" 2>/dev/null)
  if [ -n "$assertion" ]; then
    if ! unlock_curl_do "$mode" "$hdr" "$body" "https://disney.api.edge.bamgrid.com/token" \
      -X POST -H "Authorization: $auth" -H "Content-Type: application/x-www-form-urlencoded" \
      --data-urlencode "grant_type=urn:ietf:params:oauth:grant-type:token-exchange" \
      --data-urlencode "latitude=0" --data-urlencode "longitude=0" --data-urlencode "platform=browser" \
      --data-urlencode "subject_token=${assertion}" \
      --data-urlencode "subject_token_type=urn:bamtech:params:oauth:token-type:device"; then
      unlock_curl_err_result "$mode" "$UNLOCK_CURL_RC"; return
    fi
    token=$(jq -r '.access_token // empty' "$body" 2>/dev/null)
    loc=$(jq -r '.extensions.sdk.token.location.countryCode // .token.location.countryCode // empty' "$body" 2>/dev/null)
    [ -n "$loc" ] || loc=$(grep -oE '"countryCode"[[:space:]]*:[[:space:]]*"[A-Z]{2}"' "$body" 2>/dev/null | head -1 | sed -E 's/.*"([A-Z]{2})"$/\1/')
    loc=$(unlock_sanitize_cc "$loc")
    if [ -n "$token" ]; then
      if [ -z "$loc" ] && unlock_curl_do "$mode" "$hdr" "$body" "https://www.disneyplus.com/" -I -L --max-redirs 3; then
        loc=$(unlock_hdr_val "$hdr" "physical-location")
        [ -n "$loc" ] || loc=$(unlock_hdr_val "$hdr" "region")
        loc=$(unlock_sanitize_cc "$loc")
      fi
      printf 'ok|解锁%s' "${loc:+ ($loc)}"; return
    fi
  fi
  if grep -qiE 'forbidden-location|unreliable-location|unauthorized_client' "$body" 2>/dev/null; then
    if [ -z "$loc" ] && unlock_curl_do "$mode" "$hdr" "$body" "https://www.disneyplus.com/" -I -L --max-redirs 3; then
      loc=$(unlock_hdr_val "$hdr" "physical-location")
      [ -n "$loc" ] || loc=$(unlock_hdr_val "$hdr" "region")
      loc=$(unlock_sanitize_cc "$loc")
    fi
    printf 'fail|未解锁%s' "${loc:+ ($loc)}"
  elif unlock_curl_do "$mode" "$hdr" "$body" "https://www.disneyplus.com/" -L --max-redirs 3; then
    if [ -z "$loc" ]; then
      loc=$(unlock_hdr_val "$hdr" "physical-location")
      [ -n "$loc" ] || loc=$(unlock_hdr_val "$hdr" "region")
      loc=$(unlock_sanitize_cc "$loc")
    fi
    if grep -qiE 'coming soon|preview' "$body" 2>/dev/null; then
      printf 'partial|即将上线%s' "${loc:+ ($loc)}"
    else
      printf 'fail|未解锁%s' "${loc:+ ($loc)}"
    fi
  else
    printf 'fail|未解锁%s' "${loc:+ ($loc)}"
  fi
}

unlock_probe_youtube(){
  local mode=$1 pfx=$2
  local hdr="${pfx}.hdr" body="${pfx}.body" loc=""
  if ! unlock_curl_do "$mode" "$hdr" "$body" "https://www.youtube.com/premium" -L --max-redirs 4; then
    unlock_curl_err_result "$mode" "$UNLOCK_CURL_RC"; return
  fi
  if [[ "$UNLOCK_EFF_URL" =~ consent\.(youtube|google)\.com ]]; then
    if ! unlock_curl_do "$mode" "$hdr" "$body" "https://www.youtube.com/premium" -L --max-redirs 4 -H "Cookie: $UNLOCK_GOOGLE_COOKIE"; then
      unlock_curl_err_result "$mode" "$UNLOCK_CURL_RC"; return
    fi
  fi
  if unlock_is_google_sorry "$body"; then
    printf 'blocked|触发验证'; return
  fi
  if grep -q 'www\.google\.cn' "$body" 2>/dev/null; then
    printf 'fail|送中 (CN)'; return
  fi
  loc=$(grep -oE '"INNERTUBE_CONTEXT_GL"[[:space:]]*:[[:space:]]*"[A-Z]{2}"' "$body" 2>/dev/null | head -1 | sed -E 's/.*"([A-Z]{2})"$/\1/')
  [ -n "$loc" ] || loc=$(grep -oE '"contentRegion"[[:space:]]*:[[:space:]]*"[A-Z]{2}"' "$body" 2>/dev/null | head -1 | sed -E 's/.*"([A-Z]{2})"$/\1/')
  [ -n "$loc" ] || loc=$(grep -oE '"countryCode"[[:space:]]*:[[:space:]]*"[A-Z]{2}"' "$body" 2>/dev/null | head -1 | sed -E 's/.*"([A-Z]{2})"$/\1/')
  loc=$(unlock_sanitize_cc "$loc")
  if [ "$loc" = "CN" ]; then
    printf 'fail|送中 (CN)'
  elif grep -qiE 'Premium is not available in your country|YouTube Premium is not available in your country|This offer is not available in your country' "$body" 2>/dev/null; then
    if [ -n "$loc" ] && [ "$loc" != "US" ]; then
      printf 'fail|未解锁 (%s)' "$loc"
    else
      printf 'fail|未解锁'
    fi
  elif [ "$UNLOCK_HTTP_CODE" = "200" ] && grep -q 'ytcfg' "$body" 2>/dev/null; then
    printf 'ok|解锁%s' "${loc:+ ($loc)}"
  else
    printf 'fail|未解锁'
  fi
}

unlock_probe_spotify(){
  local mode=$1 pfx=$2
  local hdr="${pfx}.hdr" body="${pfx}.body" launched="" loc="" sp_status=""
  if ! unlock_curl_do "$mode" "$hdr" "$body" "https://spclient.wg.spotify.com/signup/public/v1/account" \
    -X POST -H "Content-Type: application/x-www-form-urlencoded" \
    -d "birth_day=11&birth_month=11&birth_year=2000&collect_personal_info=undefined&creation_flow=&creation_point=https%3A%2F%2Fwww.spotify.com%2Fhk-en%2F&displayname=test&gender=male&iagree=1&key=a1e486e2729f46d6bb368d6b2bcda326&platform=www&referrer=&send-email=0&thirdpartyemail=0&validate=1"; then
    unlock_curl_err_result "$mode" "$UNLOCK_CURL_RC"; return
  fi
  launched=$(jq -r 'if has("is_country_launched") then (.is_country_launched|tostring) else empty end' "$body" 2>/dev/null)
  loc=$(jq -r '.country // empty' "$body" 2>/dev/null)
  loc=$(unlock_sanitize_cc "$loc")
  sp_status=$(jq -r '.status // empty' "$body" 2>/dev/null)
  if [ "$launched" = "true" ]; then
    printf 'ok|解锁%s' "${loc:+ ($loc)}"
  elif [ "$launched" = "false" ]; then
    printf 'fail|未解锁%s' "${loc:+ ($loc)}"
  elif [ "$sp_status" = "320" ] || [ "$sp_status" = "1" ] || [ -n "$loc" ]; then
    printf 'ok|解锁%s' "${loc:+ ($loc)}"
  elif [ "$UNLOCK_HTTP_CODE" = "403" ] || [ "$UNLOCK_HTTP_CODE" = "429" ] || grep -qi 'captcha' "$body" 2>/dev/null; then
    if unlock_curl_do "$mode" "$hdr" "$body" "https://open.spotify.com/" -L --max-redirs 3 &&
       [ "$UNLOCK_HTTP_CODE" = "200" ] && ! grep -qiE 'not available in your country|unavailable' "$body" 2>/dev/null; then
      printf 'ok|解锁'
    else
      printf 'blocked|风控拦截'
    fi
  else
    printf 'fail|未解锁'
  fi
}

unlock_probe_youtube_cdn(){
  local mode=$1 pfx=$2
  local hdr="${pfx}.hdr" body="${pfx}.body" node="" iata=""
  if ! unlock_curl_do "$mode" "$hdr" "$body" "https://redirector.googlevideo.com/report_mapping?di=no"; then
    unlock_curl_err_result "$mode" "$UNLOCK_CURL_RC"; return
  fi
  node=$(awk -F'=>' 'NF>1{gsub(/^[[:space:]]+/, "", $2); split($2, a, /[[:space:]]+/); if(a[1]!=""){print a[1]; exit}}' "$body" 2>/dev/null)
  if [[ "$node" =~ -([a-zA-Z]{3})[0-9] ]]; then
    iata=${BASH_REMATCH[1]^^}
  elif [[ "$node" =~ ^([a-zA-Z]{3})[0-9] ]]; then
    iata=${BASH_REMATCH[1]^^}
  elif [[ "$node" =~ ^[a-zA-Z]{2}([a-zA-Z]{3})[a-zA-Z]- ]]; then
    iata=${BASH_REMATCH[1]^^}
  else
    iata=$(grep -oE '\.[a-zA-Z]{3}[0-9]{2}' "$body" 2>/dev/null | head -1 | sed -E 's/^\.([a-zA-Z]{3}).*/\1/')
    iata=${iata^^}
  fi
  if [[ "$iata" =~ ^[A-Z]{3}$ ]]; then
    printf 'info|%s' "$iata"
  elif [ -n "$node" ]; then
    [ "${#node}" -gt 10 ] && node="${node:0:9}…"
    printf 'info|%s' "$node"
  else
    printf 'info|未知'
  fi
}

unlock_cdn_emit(){
  [[ "$1" =~ $2 ]] && printf 'info|%s' "$1" || printf 'info|未知'
}

unlock_probe_cf_cdn(){
  local mode=$1 hdr="${2}.hdr" body="${2}.body" colo=""
  unlock_curl_do "$mode" "$hdr" "$body" "https://www.cloudflare.com/cdn-cgi/trace" || { unlock_curl_err_result "$mode" "$UNLOCK_CURL_RC"; return; }
  colo=$(awk -F= '$1=="colo"{gsub(/\r/,"",$2); print toupper($2); exit}' "$body" 2>/dev/null)
  unlock_cdn_emit "$colo" '^[A-Z0-9]{3,6}$'
}

unlock_probe_cloudfront_cdn(){
  local mode=$1 hdr="${2}.hdr" body="${2}.body" pop=""
  unlock_curl_do "$mode" "$hdr" "$body" "https://aws.amazon.com/" -I || { unlock_curl_err_result "$mode" "$UNLOCK_CURL_RC"; return; }
  pop=$(unlock_hdr_val "$hdr" "x-amz-cf-pop"); pop=${pop^^}
  unlock_cdn_emit "${pop:0:3}" '^[A-Z]{3}$'
}

unlock_probe_fastly_cdn(){
  local mode=$1 hdr="${2}.hdr" body="${2}.body" edge=""
  unlock_curl_do "$mode" "$hdr" "$body" "https://pypi.org/" -I || { unlock_curl_err_result "$mode" "$UNLOCK_CURL_RC"; return; }
  edge=$(unlock_hdr_val "$hdr" "x-served-by" | sed -nE 's/.*-([A-Za-z]{3})[[:space:]]*$/\1/p')
  unlock_cdn_emit "${edge^^}" '^[A-Z]{3}$'
}

unlock_probe_bunny_cdn(){
  local mode=$1 hdr="${2}.hdr" body="${2}.body" srv="" pop=""
  unlock_curl_do "$mode" "$hdr" "$body" "https://bunny.net/" -I || { unlock_curl_err_result "$mode" "$UNLOCK_CURL_RC"; return; }
  srv=$(unlock_hdr_val "$hdr" "server")
  [[ "${srv^^}" =~ ^BUNNYCDN-([A-Z0-9]+)- ]] && pop=${BASH_REMATCH[1]}
  unlock_cdn_emit "$pop" '^[A-Z0-9]{2,6}$'
}

unlock_probe_gcore_cdn(){
  local mode=$1 hdr="${2}.hdr" body="${2}.body" pop=""
  unlock_curl_do "$mode" "$hdr" "$body" "https://gcore.com/" -I || { unlock_curl_err_result "$mode" "$UNLOCK_CURL_RC"; return; }
  pop=$(unlock_hdr_val "$hdr" "x-id"); pop=${pop%%-*}
  unlock_cdn_emit "${pop^^}" '^[A-Z0-9]{2,6}$'
}

unlock_display_width(){
  local plain=$1 ascii bytes cjk
  ascii=${plain//[^ -~]/}
  bytes=${#plain}
  cjk=$(( (bytes - ${#ascii}) / 3 ))
  printf '%d' "$(( ${#ascii} + 2 * cjk ))"
}

unlock_pad_spaces(){
  local plain=$1 target=$2 width pad
  width=$(unlock_display_width "$plain")
  pad=$((target - width))
  [ "$pad" -lt 1 ] && pad=1
  printf '%*s' "$pad" ''
}

unlock_color_of(){
  case "$1" in
    ok) printf '%s' "$GREEN" ;;
    orig|partial|blocked) printf '%s' "$YELLOW" ;;
    fail) printf '%s' "$RED" ;;
    info) printf '%s' "$CYAN" ;;
    *) printf '%s' "$SKY" ;;
  esac
}

unlock_symbol_of(){
  case "$1" in
    ok) printf '✓' ;;
    orig|partial) printf '~' ;;
    blocked) printf '!' ;;
    fail) printf '✗' ;;
    info) printf '•' ;;
    *) printf '-' ;;
  esac
}

unlock_exit_summary(){
  local exit_id label
  exit_id=$(state_get exit 2>/dev/null || printf 'direct')
  label=$(exit_label 2>/dev/null || printf '直连')
  if [ "$exit_id" = "warp" ]; then
    label="${label} ($(warp_mode_label))"
  fi
  if [ "$exit_id" != "direct" ] && ! systemctl is-active --quiet sing-box; then
    label="${label} (服务未运行, 实际走直连)"
  fi
  printf '%s' "$label"
}

unlock_probe_stacks(){
  (
    local p4="" p6="" t4="" t6="" ip4="" ip6=""
    trap 'kill_tree "$p4"; kill_tree "$p6"; rm -f "$t4" "$t6"' EXIT
    trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP
    t4=$(mktemp) || exit 1; t6=$(mktemp) || exit 1
    (
      local out=""
      out=$(warp_trace 4 2>/dev/null || get_ip_info 4 2>/dev/null) || exit 0
      cut -f1 <<<"$out" >"$t4"
    ) & p4=$!
    (
      local out=""
      out=$(warp_trace 6 2>/dev/null || get_ip_info 6 2>/dev/null) || exit 0
      cut -f1 <<<"$out" >"$t6"
    ) & p6=$!
    wait "$p4" "$p6" 2>/dev/null || true
    ip4=$(tr -d '\r\n[:space:]' <"$t4" 2>/dev/null)
    ip6=$(tr -d '\r\n[:space:]' <"$t6" 2>/dev/null)
    printf '%s|%s\n' "$ip4" "$ip6"
  )
}

unlock_render_header(){
  local exit_text=$1 ip4=$2 ip6=$3 show_ips=${4:-1}
  printf '%b出口类型:%b %b%s%b\n' "$SKY" "$PLAIN" "$YELLOW" "$exit_text" "$PLAIN"
  [ "$show_ips" = 1 ] || return 0
  if [ -n "$ip4" ]; then
    printf '%b出口 IPv4:%b %b%s%b\n' "$SKY" "$PLAIN" "$CYAN" "$ip4" "$PLAIN"
  else
    printf '%b出口 IPv4:%b %b无%b\n' "$SKY" "$PLAIN" "$YELLOW" "$PLAIN"
  fi
  if [ -n "$ip6" ]; then
    printf '%b出口 IPv6:%b %b%s%b\n' "$SKY" "$PLAIN" "$CYAN" "$ip6" "$PLAIN"
  else
    printf '%b出口 IPv6:%b %b无%b\n' "$SKY" "$PLAIN" "$YELLOW" "$PLAIN"
  fi
}

unlock_run_and_render(){
  local has_v4=$1 has_v6=$2
  local -a groups=(
    "AI 服务|ai"
    "全球主流流媒体|global"
    "热门 CDN 节点|cdn"
  )
  local -a checks=(
    "ai|chatgpt|ChatGPT|unlock_probe_chatgpt"
    "ai|claude|Claude|unlock_probe_claude"
    "ai|gemini|Google Gemini|unlock_probe_gemini"
    "ai|grok|Grok|unlock_probe_grok"
    "global|netflix|Netflix|unlock_probe_netflix"
    "global|disney|Disney+|unlock_probe_disney"
    "global|youtube|YouTube Premium|unlock_probe_youtube"
    "global|spotify|Spotify|unlock_probe_spotify"
    "cdn|yt_cdn|YouTube CDN|unlock_probe_youtube_cdn"
    "cdn|cf_cdn|Cloudflare|unlock_probe_cf_cdn"
    "cdn|cloudfront|CloudFront|unlock_probe_cloudfront_cdn"
    "cdn|fastly|Fastly|unlock_probe_fastly_cdn"
    "cdn|bunny|Bunny CDN|unlock_probe_bunny_cdn"
    "cdn|gcore|Gcore CDN|unlock_probe_gcore_cdn"
  )
  (
    local work_dir="" entry grp id label fn mode res st txt col sym res_line
    local g_entry g_title g_id r4 r6 st4 txt4 st6 txt6 col4 col6 sym4 sym6 p6
    local -a pids=()
    trap 'for p in "${pids[@]}"; do kill_tree "$p"; done; [ -n "$work_dir" ] && rm -rf -- "$work_dir"' EXIT
    trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP
    work_dir=$(mktemp -d) || exit 1
    for entry in "${checks[@]}"; do
      IFS='|' read -r grp id label fn <<<"$entry"
      for mode in 4 6; do
        [ "$mode" = "4" ] && [ "$has_v4" != "1" ] && continue
        [ "$mode" = "6" ] && [ "$has_v6" != "1" ] && continue
        ( "$fn" "$mode" "$work_dir/${id}_${mode}" > "$work_dir/${id}_${mode}.res" 2>/dev/null ) &
        pids+=("$!")
        if [ "${#pids[@]}" -ge 10 ]; then
          for p in "${pids[@]}"; do wait "$p" 2>/dev/null || true; done
          pids=()
        fi
      done
    done
    for p in "${pids[@]}"; do wait "$p" 2>/dev/null || true; done
    pids=()

    local yt_r gm_r gm_loc
    for mode in 4 6; do
      [ -f "$work_dir/youtube_${mode}.res" ] || continue
      yt_r=$(cat "$work_dir/youtube_${mode}.res" 2>/dev/null)
      [ "$yt_r" = "fail|未解锁" ] || continue
      gm_r=$(cat "$work_dir/gemini_${mode}.res" 2>/dev/null)
      if [[ "$gm_r" =~ \(CN\) ]]; then
        printf 'fail|送中 (CN)' > "$work_dir/youtube_${mode}.res"
      elif [[ "$gm_r" == fail\|* ]] && [[ "$gm_r" =~ \(([A-Z]{2})\) ]]; then
        gm_loc=${BASH_REMATCH[1]}
        printf 'fail|未解锁 (%s)' "$gm_loc" > "$work_dir/youtube_${mode}.res"
      fi
    done

    for g_entry in "${groups[@]}"; do
      IFS='|' read -r g_title g_id <<<"$g_entry"
      printf '\n%b[ %s ]%b\n' "$PURPLE" "$g_title" "$PLAIN"
      for entry in "${checks[@]}"; do
        IFS='|' read -r grp id label fn <<<"$entry"
        [ "$grp" = "$g_id" ] || continue
        printf '%b%s%b\n' "$WHITE" "$label" "$PLAIN"
        if [ "$has_v4" = "1" ] && [ "$has_v6" = "1" ]; then
          r4=$(cat "$work_dir/${id}_4.res" 2>/dev/null); [ -n "$r4" ] || r4="err|无结果"
          r6=$(cat "$work_dir/${id}_6.res" 2>/dev/null); [ -n "$r6" ] || r6="err|无结果"
          st4=${r4%%|*}; txt4=${r4#*|}; txt4=${txt4/ \(/\(}; col4=$(unlock_color_of "$st4"); sym4=$(unlock_symbol_of "$st4")
          st6=${r6%%|*}; txt6=${r6#*|}; txt6=${txt6/ \(/\(}; col6=$(unlock_color_of "$st6"); sym6=$(unlock_symbol_of "$st6")
          p6=$(unlock_pad_spaces "$txt4" 13)
          res_line="  ${DIM}v4:${PLAIN}${col4}${sym4}${txt4}${PLAIN}${p6}${DIM}v6:${PLAIN}${col6}${sym6}${txt6}${PLAIN}"
        else
          mode="4"; [ "$has_v4" = "1" ] || mode="6"
          res=$(cat "$work_dir/${id}_${mode}.res" 2>/dev/null); [ -n "$res" ] || res="err|无结果"
          st=${res%%|*}; txt=${res#*|}; txt=${txt/ \(/\(}; col=$(unlock_color_of "$st"); sym=$(unlock_symbol_of "$st")
          res_line="  ${DIM}v${mode}:${PLAIN}${col}${sym}${txt}${PLAIN}"
        fi
        printf '%b\n' "$res_line"
      done
    done
  )
}

menu_unlock(){
  local refresh=1 choice exit_text="" stacks="" ip4="" ip6="" has_v4=0 has_v6=0 report=""
  while :; do
    if [ "$refresh" = "1" ]; then
      exit_text=$(unlock_exit_summary)
      ui_title "解锁查询"
      tell "出口类型: ${YELLOW}${exit_text}${PLAIN}"
      tell ""
      tell "${DIM}正在检测当前出口解锁状态...${PLAIN}"
      stacks=$(unlock_probe_stacks)
      IFS='|' read -r ip4 ip6 <<<"$stacks"
      has_v4=0; has_v6=0
      [ -n "$ip4" ] && has_v4=1
      [ -n "$ip6" ] && has_v6=1
      if [ "$has_v4" = "1" ] || [ "$has_v6" = "1" ]; then
        report=$(unlock_run_and_render "$has_v4" "$has_v6")
      else
        report=""
      fi
      refresh=0
    fi
    ui_title "解锁查询"
    unlock_render_header "$exit_text" "$ip4" "$ip6"
    if [ "$has_v4" = "1" ] || [ "$has_v6" = "1" ]; then
      printf '%s\n' "$report"
    else
      tell ""
      tell_warn "当前出口 IPv4 / IPv6 均不可达, 无法进行解锁检测"
    fi
    tell ""
    menu_item 1 "重新检测"
    menu_item 0 "返回"
    choice=$(prompt "请选择")
    case "$choice" in
      1) refresh=1 ;;
      0) break ;;
      *) tell_warn "输入无效, 请重新选择"; sleep 1 ;;
    esac
  done
}
