#!/bin/sh
set -u

. /lib.sh

XRAY_PID=
PAUSE_PID=
RESTART_REQUESTED=0
STOPPING=0
ROUTING_ACTIVE=0
PROBE_BLOCKED=0
PROBE_BLOCK_REPORTED=0
GEODATA_LEASE_DIR=
GEODATA_BLOCKED_RUNTIME=
GEODATA_PREFLIGHT_DIR=
GEODATA_PREFLIGHT_METADATA=
GEODATA_PREFLIGHT_ERROR=
LISTENER_BLOCKED_SIGNATURE=

create_profile() {
  create_id=$1
  create_file=$(profile_path "$create_id") || return 1
  cat > "$create_file" <<EOF
PROFILE_VERSION=1
NAME_B64=$(b64_encode 'Новая подписка')
URL_B64=
HEADERS_B64=
USE_PROFILE_HEADERS=1
SELECTED_INDEX=0
SELECTED_FINGERPRINT=
REFRESH_SECONDS=3600
TIMEOUT_SECONDS=30
INSECURE_TLS=0
USE_PROVIDER_TITLE=1
USE_PROVIDER_INTERVAL=1
EOF
  chmod 600 "$create_file" 2>/dev/null || true
}

initialize_storage() {
  if ! finish_interrupted_restore; then
    event_log ERROR system 'an interrupted backup restore could not be finished: check the storage'
    exit 1
  fi
  [ -z "$RESTORE_FINISHED" ] || event_log INFO system "interrupted backup restore $RESTORE_FINISHED"
  mkdir -p "$APP_DIR" "$PROFILES_DIR"
  first=
  for file in "$PROFILES_DIR"/p-*.conf; do
    [ -f "$file" ] || continue
    first=${file##*/}; first=${first%.conf}; break
  done
  if [ -z "$first" ]; then
    first=p-$(date +%s)
    create_profile "$first"
  fi
  if [ ! -f "$STATE" ]; then
    ACTIVE_PROFILE_ID=$first RUN_ENABLED=0 GLOBAL_HEADERS_B64= LISTENER_MODE=auto REDIR_PORT=12345 TPROXY_PORT=12346
    LOG_LEVEL=warning XRAY_LOG_ERROR=/dev/stderr XRAY_LOG_ACCESS=/dev/stdout XRAY_LOG_DNS=0 XRAY_LOG_MASK_ADDRESS=0
    NETWORK_DISABLE_IPV6=1 NETWORK_DISABLE_MULTICAST=1 NETWORK_QDISC=fq_codel
    NETWORK_CT_ESTABLISHED=86400 NETWORK_CT_SYN_SENT=5 NETWORK_CT_SYN_RECV=5
    NETWORK_CT_FIN_WAIT=10 NETWORK_CT_CLOSE_WAIT=10 NETWORK_CT_LAST_ACK=10
    NETWORK_CT_TIME_WAIT=10 NETWORK_CT_CLOSE=10 NETWORK_CT_UNACKNOWLEDGED=300 NETWORK_CT_UDP_STREAM=180
    NETWORK_TCP_NOTSENT_LOWAT=131072 NETWORK_TCP_SLOW_START_AFTER_IDLE=0 NETWORK_TCP_MTU_PROBING=1
    NETWORK_TCP_FIN_TIMEOUT=30 NETWORK_TCP_CONGESTION=system NETWORK_TCP_BUFFER_MAX=system
    XRAY_SNIFFING_ENABLED=1 XRAY_SNIFFING_ROUTE_ONLY=1
    XRAY_SNIFFING_INHERIT=1 XRAY_SNIFFING_EXCLUDE_B64= XRAY_SNIFFING_EXCLUDE_IPS_B64=
    XRAY_SNIFFING_DEST=http:tls:quic XRAY_SNIFFING_METADATA_ONLY=0
    # Свой x-hwid у каждой установки: с общим значением все роутеры одного
    # пользователя выглядели для провайдера одним устройством.
    DEFAULT_HWID=RouterOS-$(openssl rand -hex 8 2>/dev/null || true)
    [ "${#DEFAULT_HWID}" -eq 25 ] || DEFAULT_HWID=RouterOS-Solomon
    DNS_INBOUND_ENABLED=1 DNS_INBOUND_PORT=53 DNS_INBOUND_LISTEN=0.0.0.0 FAKEDNS_GUARD_ENABLED=1
    TUN_MTU=1500 LOCAL_SOCKS_LISTEN=0.0.0.0 LOCAL_HTTP_LISTEN=0.0.0.0
    DNS_OVERRIDE_ENABLED=0 DNS_OVERRIDE_B64=
    ROUTING_RULES_ENABLED=0 ROUTING_RULES_POSITION=before ROUTING_RULES_B64=
    EXTRA_OUTBOUNDS_ENABLED=0 EXTRA_OUTBOUNDS_B64=
    INBOUND_STRIP_SOCKS=1 INBOUND_STRIP_HTTP=1
    LOCAL_SOCKS_ENABLED=0 LOCAL_SOCKS_PORT=1080 LOCAL_SOCKS_USER_B64= LOCAL_SOCKS_PASS_B64=
    LOCAL_HTTP_ENABLED=0 LOCAL_HTTP_PORT=1081 LOCAL_HTTP_USER_B64= LOCAL_HTTP_PASS_B64=
    XRAY_PROBE_URL_B64=aHR0cHM6Ly93d3cuZ3N0YXRpYy5jb20vZ2VuZXJhdGVfMjA0 XRAY_PROBE_TIMEOUT_SECONDS=5 XRAY_PROBE_HTTP_METHOD=HEAD
    GEODATA_STORAGE=memory
    FAILOVER_ENABLED=0 FAILOVER_INTERVAL_SECONDS=300
    UI_THEME=auto UI_ACCENT=
    write_state
  fi
  # Хвосты install_build_candidates_locked, если контейнер убили между cp и mv.
  rm -f "$PROFILES_DIR"/p-*.conf.next.* "$PROFILES_DIR"/p-*.conf.previous.* 2>/dev/null || true
  load_settings
  if ! valid_profile_id "$ACTIVE_PROFILE_ID" || [ ! -f "$(profile_path "$ACTIVE_PROFILE_ID" 2>/dev/null)" ]; then
    ACTIVE_PROFILE_ID=$first
    write_state
  fi
  for profile in "$PROFILES_DIR"/p-*.conf; do
    [ -f "$profile" ] || continue
    id=${profile##*/}; id=${id%.conf}
    [ -s "$(profile_source "$id")" ] && queue_job "$id" build || true
  done
}

# Remnawave выбирает формат подписки по User-Agent, поэтому строка клиентская.
effective_headers() {
  header_profile=$1
  load_settings
  header_global=$RUNTIME_DIR/request-global.$$.headers
  header_local=$RUNTIME_DIR/request-local.$$.headers
  b64_decode "$GLOBAL_HEADERS_B64" | awk -v default_hwid="$DEFAULT_HWID" '
    BEGIN {
      count=5
      order[1]="x-hwid"
      order[2]="x-device-os"
      order[3]="x-ver-os"
      order[4]="x-device-model"
      order[5]="user-agent"
      fallback["x-hwid"]=default_hwid
      fallback["x-device-os"]="RouterOS"
      fallback["x-ver-os"]="7"
      fallback["x-device-model"]="MikroTik"
      fallback["user-agent"]="Happ/4.0.1/Android/35"
    }
    {
      line=$0
      sub(/\r$/, "", line)
      # Ведущая решётка — заголовок выключен: хранится, но не отправляется.
      off=0
      if (sub(/^[[:space:]]*#/, "", line)) off=1
      separator=index(line, ":")
      if (separator < 2) next
      key=substr(line, 1, separator - 1)
      value=substr(line, separator + 1)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", key)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", value)
      normalized=tolower(key)
      if (normalized in fallback) {supplied[normalized]=value; seen[normalized]=1; disabled[normalized]=off}
      else if (key ~ /^[A-Za-z0-9-]+$/ && !off) custom[++custom_count]=key ": " value
    }
    END {
      # Обязательный ключ уходит со значением пользователя, а если тот его не
      # задавал — со значением по умолчанию. Снятая галочка убирает его совсем.
      for (i=1; i<=count; i++) {
        key=order[i]
        if (disabled[key]) continue
        value=(seen[key] && supplied[key] != "") ? supplied[key] : fallback[key]
        print key ": " value
      }
      for (i=1; i<=custom_count; i++) print custom[i]
    }
  ' > "$header_global"
  if [ "$(state_get "$header_profile" USE_PROFILE_HEADERS 1)" = 1 ]; then
    b64_decode "$(state_get "$header_profile" HEADERS_B64)" > "$header_local"
  else
    : > "$header_local"
  fi
  awk '
    function trim(value) {gsub(/^[[:space:]]+|[[:space:]]+$/, "", value); return value}
    function add(line, separator, key, value, normalized) {
      sub(/\r$/, "", line)
      separator=index(line, ":")
      if (separator < 2) return
      key=trim(substr(line, 1, separator - 1))
      value=trim(substr(line, separator + 1))
      if (key !~ /^[A-Za-z0-9-]+$/) return
      normalized=tolower(key)
      if (FILENAME == ARGV[2] && value == "" && normalized ~ /^(x-hwid|x-device-os|x-ver-os|x-device-model|user-agent)$/) return
      if (!(normalized in position)) {position[normalized]=++count; order[count]=normalized}
      names[normalized]=key
      values[normalized]=value
    }
    {add($0)}
    END {for (i=1; i<=count; i++) {normalized=order[i]; print names[normalized] ": " values[normalized]}}
  ' "$header_global" "$header_local"
  rm -f "$header_global" "$header_local"
}

response_header() {
  response_log=$1
  response_name=$2
  awk -v wanted="$response_name" '
    /^[[:space:]]*HTTP\/[0-9.]+[[:space:]]+[0-9][0-9][0-9]/ {value=""; next}
    {
      line=$0
      sub(/^[[:space:]]+/, "", line)
      sub(/\r$/, "", line)
      split_at=index(line, ":")
      if (split_at == 0) next
      name=tolower(substr(line, 1, split_at - 1))
      if (name == tolower(wanted)) {
        value=substr(line, split_at + 1)
        sub(/^[[:space:]]+/, "", value)
      }
    }
    END {print value}
  ' "$response_log"
}

response_status() {
  awk '/^[[:space:]]*HTTP\/[0-9.]+[[:space:]]+[0-9][0-9][0-9]/ {status=$2} END {print status}' "$1"
}

response_status_line() {
  awk '/^[[:space:]]*HTTP\/[0-9.]+[[:space:]]+[0-9][0-9][0-9]/ {sub(/^[[:space:]]*/, ""); line=$0} END {print line}' "$1"
}

# Значения печатаются только у заголовков, по которым разбирают ответ
# провайдера. В остальных бывают ключи и токены, а журнал виден в RouterOS.
loggable_header() {
  case "$(printf '%s' "${1%%:*}" | tr '[:upper:]' '[:lower:]')" in
    x-hwid|x-device-os|x-ver-os|x-device-model|user-agent) printf '%s' "$1" ;;
    *) printf '%s: ***' "${1%%:*}" ;;
  esac
}

fetch_profile() {
  fetch_id=$1
  FETCH_CANDIDATE=
  FETCH_META_CANDIDATE=
  FETCH_HTTP_STATUS=
  FETCH_HTTP_LINE=
  FETCH_BYTES=0
  FETCH_SHA256=
  fetch_profile_file=$(profile_path "$fetch_id") || return 1
  FETCH_SIGNATURE=$(request_signature "$fetch_profile_file")
  fetch_url=$(b64_decode "$(state_get "$fetch_profile_file" URL_B64)")
  fetch_timeout=$(state_get "$fetch_profile_file" TIMEOUT_SECONDS 30)
  fetch_insecure=$(state_get "$fetch_profile_file" INSECURE_TLS 0)
  case "$fetch_url" in http://*|https://*) ;; *) FETCH_ERROR='Subscription URL is not configured'; return 1 ;; esac
  fetch_tmp=$RUNTIME_DIR/$fetch_id.download.$$.json
  fetch_log=$RUNTIME_DIR/$fetch_id.download.$$.log
  set -- -S -T "$fetch_timeout" -O "$fetch_tmp"
  fetch_sent_headers=
  while IFS= read -r header; do
    [ -n "$header" ] || continue
    fetch_sent_headers="${fetch_sent_headers:+$fetch_sent_headers; }$(loggable_header "$header")"
    header_name=${header%%:*}
    header_value=${header#*:}
    header_value=$(printf '%s' "$header_value" | sed 's/^[[:space:]]*//')
    case "$(printf '%s' "$header_name" | tr '[:upper:]' '[:lower:]')" in
      user-agent) set -- "$@" --user-agent="$header_value" ;;
      *) set -- "$@" --header="$header" ;;
    esac
  done <<EOF
$(effective_headers "$fetch_profile_file")
EOF
  [ "$fetch_insecure" = 1 ] && set -- "$@" --no-check-certificate
  # Ответ Remnawave зависит от заголовков, и без этой строки «почему пришло не
  # то» не разобрать.
  event_log INFO "$fetch_id" "request headers: ${fetch_sent_headers:-(none)}"
  fetch_policy_status=
  fetch_denied_file=$STATUS_DIR/$fetch_id.denied
  if ! (ulimit -f 32770; exec wget "$@" "$fetch_url") 2> "$fetch_log"; then
    fetch_policy_status=$(response_status "$fetch_log")
    FETCH_HTTP_STATUS=$fetch_policy_status
    FETCH_HTTP_LINE=$(response_status_line "$fetch_log")
    [ ! -f "$fetch_tmp" ] || FETCH_BYTES=$(wc -c < "$fetch_tmp")
    case "$fetch_policy_status" in
      401|403|404|410|451)
        # Один отказ ещё не значит, что подписку отозвали: так же выглядят
        # разовый 403 от защиты перед панелью и её короткий сбой. Работающую
        # конфигурацию снимаем только после третьего отказа подряд; повторы
        # при этом идут раз в пять минут, а не по интервалу обновления.
        # Другой адрес или заголовки начинают серию заново.
        fetch_denied=$(cat "$fetch_denied_file" 2>/dev/null || true)
        case "$fetch_denied" in *" $FETCH_SIGNATURE") fetch_denied=${fetch_denied%% *} ;; *) fetch_denied=0 ;; esac
        valid_number "$fetch_denied" || fetch_denied=0
        fetch_denied=$((fetch_denied + 1))
        printf '%s %s\n' "$fetch_denied" "$FETCH_SIGNATURE" > "$fetch_denied_file" 2>/dev/null || true
        if [ "$fetch_denied" -lt 3 ] && profile_runtime_dir "$fetch_id" >/dev/null 2>&1; then
          FETCH_ERROR="Subscription access denied (HTTP $fetch_policy_status), refusal $fetch_denied of 3 in a row; the working configuration is kept until the third one"
          rm -f "$fetch_tmp" "$fetch_log"
          return 1
        fi
        printf '[]\n' > "$fetch_tmp"
        ;;
      *)
        rm -f "$fetch_denied_file"
        if [ "${FETCH_BYTES:-0}" -ge 16777216 ]; then FETCH_ERROR='Subscription is larger than 16 MiB'; else FETCH_ERROR=$(tail -n 2 "$fetch_log" | tr '\n' ' ' | head -c 2048); fi
        rm -f "$fetch_tmp" "$fetch_log"
        return 1
        ;;
      esac
  fi
  [ -n "$fetch_policy_status" ] || rm -f "$fetch_denied_file"
  [ -n "$FETCH_HTTP_STATUS" ] || FETCH_HTTP_STATUS=$(response_status "$fetch_log")
  [ -n "$FETCH_HTTP_STATUS" ] || FETCH_HTTP_STATUS=200
  [ -n "$FETCH_HTTP_LINE" ] || FETCH_HTTP_LINE=$(response_status_line "$fetch_log")
  fetch_size=$(wc -c < "$fetch_tmp")
  FETCH_BYTES=$fetch_size
  FETCH_SHA256=$(sha256sum "$fetch_tmp" 2>/dev/null | cut -c1-16)
  if [ "$fetch_size" -gt 16777216 ]; then
    FETCH_ERROR='Subscription is larger than 16 MiB'
    rm -f "$fetch_tmp" "$fetch_log"
    return 1
  fi
  title=$(response_header "$fetch_log" profile-title)
  interval=$(response_header "$fetch_log" profile-update-interval)
  userinfo=$(response_header "$fetch_log" subscription-userinfo)
  announce=$(response_header "$fetch_log" announce)
  support_url=$(response_header "$fetch_log" support-url)
  web_page_url=$(response_header "$fetch_log" profile-web-page-url)
  refill=$(response_header "$fetch_log" subscription-refill-date)
  hwid_active=$(response_header "$fetch_log" x-hwid-active)
  hwid_unsupported=$(response_header "$fetch_log" x-hwid-not-supported)
  hwid_max=$(response_header "$fetch_log" x-hwid-max-devices-reached)
  hwid_limit=$(response_header "$fetch_log" x-hwid-limit)
  restriction=$(jq -r '
    def sentinel:
      ((.protocol? // "") | ascii_downcase) == "vless" and
      ([.settings.vnext[0]? | {address, port, id: .users[0].id?}] + [.settings? | {address, port, id}?] |
        any(.[]; .address == "0.0.0.0" and .port == 1 and .id == "00000000-0000-0000-0000-000000000000"));
    [.[] as $config |
      $config.outbounds[]? |
      select(sentinel) as $outbound |
      [$config.remarks?, $config.meta.serverDescription?, $config.name?,
       $outbound.remarks?, $outbound.remark?, $outbound.name?, $outbound.ps?][] |
      select(type == "string" and length > 0)] |
    reduce .[] as $message ([]; if any(.[]; . == $message) then . else . + [$message] end) |
    if length == 0 then empty else join("\n") end
  ' "$fetch_tmp" 2>/dev/null || true)
  fetch_usable=$(jq -r '
    def service:
      ((.protocol? // "") | ascii_downcase) as $protocol |
      $protocol == "freedom" or $protocol == "blackhole" or $protocol == "dns" or $protocol == "loopback";
    def sentinel:
      ((.protocol? // "") | ascii_downcase) == "vless" and
      ([.settings.vnext[0]? | {address, port, id: .users[0].id?}] + [.settings? | {address, port, id}?] |
        any(.[]; .address == "0.0.0.0" and .port == 1 and .id == "00000000-0000-0000-0000-000000000000"));
    any(.[]; any(.outbounds[]?; (service | not) and (sentinel | not)))
  ' "$fetch_tmp" 2>/dev/null || printf false)
  fetch_force_empty=0
  if [ -n "$fetch_policy_status" ]; then
    restriction="Subscription access denied (HTTP $fetch_policy_status)"
    fetch_force_empty=1
  elif [ -n "$hwid_unsupported$hwid_max$hwid_limit" ]; then
    [ -n "$restriction" ] || restriction='Subscription access is restricted by HWID policy'
    fetch_force_empty=1
  elif [ -n "$restriction" ] && [ "$fetch_usable" != true ]; then
    fetch_force_empty=1
  fi
  [ "$fetch_force_empty" = 0 ] || printf '[]\n' > "$fetch_tmp"
  if ! jq -e 'type == "array" and all(.[]; type == "object" and (.outbounds | type == "array" and length > 0))' "$fetch_tmp" >/dev/null 2>&1; then
    FETCH_ERROR='Response is not a valid array of Xray configurations'
    rm -f "$fetch_tmp" "$fetch_log"
    return 1
  fi
  fetch_meta_tmp=$RUNTIME_DIR/$fetch_id.meta.$$
  cat > "$fetch_meta_tmp" <<EOF
FETCHED_EPOCH=$(date +%s)
BYTES=$fetch_size
TITLE_B64=$(b64_encode "$title")
INTERVAL_B64=$(b64_encode "$interval")
USERINFO_B64=$(b64_encode "$userinfo")
ANNOUNCE_B64=$(b64_encode "$announce")
SUPPORT_URL_B64=$(b64_encode "$support_url")
WEB_PAGE_URL_B64=$(b64_encode "$web_page_url")
REFILL_B64=$(b64_encode "$refill")
HWID_ACTIVE_B64=$(b64_encode "$hwid_active")
HWID_UNSUPPORTED_B64=$(b64_encode "$hwid_unsupported")
HWID_MAX_B64=$(b64_encode "$hwid_max")
HWID_LIMIT_B64=$(b64_encode "$hwid_limit")
RESTRICTION_B64=$(b64_encode "$restriction")
POLICY_STATUS=$fetch_policy_status
HTTP_STATUS=$FETCH_HTTP_STATUS
HTTP_STATUS_LINE_B64=$(b64_encode "$FETCH_HTTP_LINE")
EOF
  rm -f "$fetch_log"
  FETCH_CANDIDATE=$fetch_tmp
  FETCH_META_CANDIDATE=$fetch_meta_tmp
  FETCH_ERROR=
}

# Проверка оверрайдов без сохранения: та же сборка и тот же `xray -test`, что и
# для рабочей конфигурации, но результат никуда не устанавливается. Очередь своя,
# не профильная: работа, числящаяся за профилем, заставила бы supervisor снять
# правила перехвата на время проверки.
process_checks() {
  adopt_self_pid
  while :; do
    for request in "$CHECKS_DIR"/c-*.request; do
      [ -f "$request" ] || continue
      token=${request##*/}; token=${token%.request}
      check_id=$(state_get "$request" PROFILE_ID)
      result=$CHECKS_DIR/$token.result
      if ! valid_profile_id "$check_id" || [ ! -f "$(profile_path "$check_id" 2>/dev/null)" ]; then
        printf 'STATE=error\nMESSAGE_B64=%s\n' "$(b64_encode 'Подписка не найдена')" > "$result"
        rm -f "$request"
        continue
      fi
      printf 'STATE=running\n' > "$result"
      (
        BUILD_OVERRIDE_ACTIVE=1
        BUILD_OVERRIDE_DNS_ENABLED=$(state_get "$request" DNS_OVERRIDE_ENABLED 0)
        BUILD_OVERRIDE_DNS_B64=$(state_get "$request" DNS_OVERRIDE_B64)
        BUILD_OVERRIDE_RULES_ENABLED=$(state_get "$request" ROUTING_RULES_ENABLED 0)
        BUILD_OVERRIDE_RULES_POSITION=$(state_get "$request" ROUTING_RULES_POSITION before)
        BUILD_OVERRIDE_RULES_B64=$(state_get "$request" ROUTING_RULES_B64)
        BUILD_OVERRIDE_OUTBOUNDS_ENABLED=$(state_get "$request" EXTRA_OUTBOUNDS_ENABLED 0)
        BUILD_OVERRIDE_OUTBOUNDS_B64=$(state_get "$request" EXTRA_OUTBOUNDS_B64)
        BUILD_QUIET=1
        BUILD_DEFER_INSTALL=1
        export BUILD_QUIET BUILD_DEFER_INSTALL BUILD_OVERRIDE_ACTIVE           BUILD_OVERRIDE_DNS_ENABLED BUILD_OVERRIDE_DNS_B64           BUILD_OVERRIDE_RULES_ENABLED BUILD_OVERRIDE_RULES_POSITION BUILD_OVERRIDE_RULES_B64 \
          BUILD_OVERRIDE_OUTBOUNDS_ENABLED BUILD_OVERRIDE_OUTBOUNDS_B64
        if build_xray_config "$check_id"; then
          check_message='Конфигурация собрана и принята ядром'
          check_state=ok
        else
          check_message=${BUILD_ERROR:-'Ядро отклонило конфигурацию'}
          check_state=error
        fi
        discard_build_candidate
        printf 'STATE=%s\nMESSAGE_B64=%s\nVALIDATION_B64=%s\nAT=%s\n' \
          "$check_state" "$(b64_encode "$check_message")" \
          "$(b64_encode "$(tail -c 4096 "$RUNTIME_DIR/$check_id.check-validation.log" 2>/dev/null || true)")" \
          "$(date +%s)" > "$result.tmp" && mv "$result.tmp" "$result" || rm -f "$result.tmp"
        rm -f "$RUNTIME_DIR/$check_id.check-validation.log"
      )
      rm -f "$request"
    done
    # Результаты живут в RAM и нужны только до опроса панелью: всё, чему больше
    # десяти минут, убираем, чтобы каталог не рос.
    checks_now=$(date +%s)
    for stale in "$CHECKS_DIR"/c-*.result; do
      [ -f "$stale" ] || continue
      stale_at=$(file_mtime "$stale" 2>/dev/null || printf 0)
      valid_number "$stale_at" || stale_at=0
      [ $((checks_now - stale_at)) -gt 600 ] && rm -f "$stale"
    done
    sleep 1
  done
}

# Прежний исходник хранится, пока жива собранная из него версия: при откате он
# возвращается на место, иначе после перезапуска контейнера снова собиралась бы
# версия подписки, на которой ядро падало.
keep_previous_source() {
  keep_id=$1 keep_file=$2
  [ -s "$keep_file" ] || return 0
  keep_sha=$(source_sha256 "$keep_file")
  keep_versions=$(profile_versions_dir "$keep_id") || return 0
  for keep_pointer in "$(profile_previous_pointer "$keep_id")" "$(profile_active_pointer "$keep_id")"; do
    keep_version=$(cat "$keep_pointer" 2>/dev/null || true)
    case "$keep_version" in ''|NONE|*[!0-9A-Za-z._-]*) continue ;; esac
    [ "$(cat "$keep_versions/$keep_version/.metadata/source.sha256" 2>/dev/null || true)" = "$keep_sha" ] || continue
    keep_target=$(profile_previous_source "$keep_id") || return 0
    gzip -c "$keep_file" > "$keep_target.tmp" && mv "$keep_target.tmp" "$keep_target" || rm -f "$keep_target.tmp"
    return 0
  done
}

# Неудачное скачивание или негодный новый ответ не отменяют выбор: он ещё может
# собраться из прежнего исходника.
settle_failed_job() {
  if [ "$2" = fetch ] && [ -s "$(profile_pending_selection "$1")" ] && [ -s "$(profile_source "$1")" ]; then
    queue_job "$1" build || true
  else
    drop_failed_selection "$1" || true
  fi
}

process_jobs() {
  adopt_self_pid
  while :; do
    for job in "$JOBS_DIR"/p-*.job; do
      [ -f "$job" ] || continue
      id=${job##*/}; id=${id%.job}
      lock_job "$id" || continue
      work=$job.work.$$
      if ! mv "$job" "$work" 2>/dev/null; then
        unlock_job "$id"
        continue
      fi
      action=$(state_get "$work" ACTION)
      BUILD_PROFILES_REV=$(profiles_revision)
      FETCH_HTTP_STATUS=
      FETCH_HTTP_LINE=
      FETCH_BYTES=0
      job_started=$(date +%s)
      if [ "$action" = fetch ]; then
        job_stage=download
      else
        job_stage=build
      fi
      set_status "$id" working "$( [ "$action" = fetch ] && printf 'Скачивание подписки' || printf 'Сборка конфигурации' )" "$job_stage" "$action" "$job_started" 0
      unlock_job "$id"
      rm -f "$work"
      event_log INFO "$id" "$action started"
      if [ "$action" != fetch ] || fetch_profile "$id"; then
        if [ "$action" = fetch ]; then
          event_log INFO "$id" "subscription downloaded: HTTP ${FETCH_HTTP_STATUS:-?}, ${FETCH_BYTES:-0} bytes, sha256 ${FETCH_SHA256:-?}"
          set_status "$id" working 'Проверка подписки' validation "$action" "$job_started" 0 \
            "$FETCH_HTTP_STATUS" "$FETCH_HTTP_LINE" "$FETCH_BYTES"
          BUILD_SOURCE_OVERRIDE=$FETCH_CANDIDATE
          export BUILD_SOURCE_OVERRIDE
        fi
        BUILD_DEFER_INSTALL=1
        export BUILD_DEFER_INSTALL
        if build_xray_config "$id"; then
          job_empty=${BUILD_EMPTY:-0}
          install_ok=1
          install_superseded=0
          install_unchanged=0
          install_retry=build
          if [ "$action" = fetch ]; then
            if lock_job "$id-selection"; then
              if [ "$(profiles_revision)" != "$BUILD_PROFILES_REV" ]; then
                install_superseded=1
                install_retry=fetch
              elif [ ! -f "$(profile_path "$id" 2>/dev/null)" ]; then
                BUILD_ERROR='Profile disappeared during installation'
                install_ok=0
              elif [ "$(request_signature "$(profile_path "$id")")" != "$FETCH_SIGNATURE" ]; then
                # Пока шёл запрос, сменили адрес или заголовки: ответ уже чужой.
                install_superseded=1
                install_retry=fetch
              else
                install_source=$(profile_source "$id")
                install_meta=$(profile_meta "$id")
                install_source_backup=$RUNTIME_DIR/$id.source.previous.$$
                install_meta_backup=$RUNTIME_DIR/$id.meta.previous.$$
                install_source_had=0
                install_meta_had=0
                if [ -f "$install_source" ]; then
                  cp "$install_source" "$install_source_backup" || install_ok=0
                  install_source_had=1
                fi
                if [ -f "$install_meta" ]; then
                  cp "$install_meta" "$install_meta_backup" || install_ok=0
                  install_meta_had=1
                fi
                if [ "$install_ok" = 1 ]; then
                  atomic_replace "$FETCH_CANDIDATE" "$install_source" || install_ok=0
                fi
                if [ "$install_ok" = 1 ]; then
                  atomic_replace "$FETCH_META_CANDIDATE" "$install_meta" || install_ok=0
                fi
                if [ "$install_ok" = 1 ]; then
                  install_build_candidates_locked "$id"
                  install_result=$?
                  case "$install_result" in
                    0) ;;
                    2) install_superseded=1 ;;
                    3) install_unchanged=1 ;;
                    *) install_ok=0 ;;
                  esac
                fi
                if [ "$install_ok" = 0 ]; then
                  if [ "$install_source_had" = 1 ]; then
                    mv "$install_source_backup" "$install_source" 2>/dev/null || true
                  else
                    rm -f "$install_source" "$install_source_backup"
                  fi
                  if [ "$install_meta_had" = 1 ]; then
                    mv "$install_meta_backup" "$install_meta" 2>/dev/null || true
                  else
                    rm -f "$install_meta" "$install_meta_backup"
                  fi
                else
                  cmp -s "$install_source_backup" "$install_source" || keep_previous_source "$id" "$install_source_backup"
                  rm -f "$install_source_backup" "$install_meta_backup"
                fi
              fi
              unlock_job "$id-selection"
            else
              BUILD_ERROR='Could not lock profile configuration'
              install_ok=0
            fi
          else
            install_build_candidates "$id"
            install_result=$?
            case "$install_result" in
              0) ;;
              2) install_superseded=1 ;;
              3) install_unchanged=1 ;;
              *) install_ok=0 ;;
            esac
          fi
          unset BUILD_SOURCE_OVERRIDE BUILD_DEFER_INSTALL
          if [ "$install_superseded" = 1 ]; then
            discard_build_candidate
            rm -f "${FETCH_CANDIDATE:-}" "${FETCH_META_CANDIDATE:-}"
            event_log INFO "$id" 'obsolete configuration build discarded'
            [ -f "$JOBS_DIR/$id.job" ] || [ ! -f "$(profile_path "$id")" ] || queue_job "$id" "$install_retry" || true
            continue
          elif [ "$install_ok" = 1 ]; then
            job_http=$(state_get "$(profile_meta "$id")" HTTP_STATUS)
            job_http_line=$(b64_decode "$(state_get "$(profile_meta "$id")" HTTP_STATUS_LINE_B64)")
            job_bytes=$(state_get "$(profile_meta "$id")" BYTES 0)
            job_validation=$(cat "$RUNTIME_DIR/$id.validation.log" 2>/dev/null || true)
            if [ "$job_empty" = 1 ]; then
              job_message='Подписка не содержит доступных конфигураций; трафик заблокирован'
            elif [ "$install_unchanged" = 1 ]; then
              job_message='Подписка не изменилась; работающая конфигурация сохранена'
            else
              job_message='Выбранная конфигурация проверена Xray'
            fi
            set_final_status "$id" ready "$job_message" ready "$action" "$job_started" "$(date +%s)" "$job_http" "$job_http_line" "$job_bytes" "$job_validation"
            rm -f "$ERRORS_DIR/$id.txt"
            # HUP рвёт клиентские соединения, поэтому только при изменениях.
            if [ "$install_unchanged" = 1 ]; then
              event_log INFO "$id" 'configuration unchanged; Xray was left running'
            else
              event_log INFO "$id" 'configuration validated'
              load_settings
              [ "$RUN_ENABLED" = 1 ] && [ "$ACTIVE_PROFILE_ID" = "$id" ] && kill -HUP 1 2>/dev/null || true
            fi
          else
            [ -n "${BUILD_ERROR:-}" ] || BUILD_ERROR='Could not install validated subscription'
            discard_build_candidate
            rm -f "${FETCH_CANDIDATE:-}" "${FETCH_META_CANDIDATE:-}"
            printf '%s\n' "$BUILD_ERROR" > "$ERRORS_DIR/$id.txt"
            job_http=${FETCH_HTTP_STATUS:-$(state_get "$(profile_meta "$id")" HTTP_STATUS)}
            job_http_line=${FETCH_HTTP_LINE:-$(b64_decode "$(state_get "$(profile_meta "$id")" HTTP_STATUS_LINE_B64)")}
            job_bytes=$FETCH_BYTES; [ "$action" = fetch ] || job_bytes=$(state_get "$(profile_meta "$id")" BYTES 0)
            set_final_status "$id" error "$BUILD_ERROR" install "$action" "$job_started" "$(date +%s)" "$job_http" "$job_http_line" "$job_bytes"
            event_log ERROR "$id" "$BUILD_ERROR"
            settle_failed_job "$id" "$action"
          fi
        else
          unset BUILD_SOURCE_OVERRIDE BUILD_DEFER_INSTALL
          discard_build_candidate
          rm -f "${FETCH_CANDIDATE:-}" "${FETCH_META_CANDIDATE:-}"
          printf '%s\n' "$BUILD_ERROR" > "$ERRORS_DIR/$id.txt"
          job_validation=$(cat "$RUNTIME_DIR/$id.validation.log" 2>/dev/null || true)
          job_http=$FETCH_HTTP_STATUS; [ -n "$job_http" ] || job_http=$(state_get "$(profile_meta "$id")" HTTP_STATUS)
          job_http_line=$FETCH_HTTP_LINE; [ -n "$job_http_line" ] || job_http_line=$(b64_decode "$(state_get "$(profile_meta "$id")" HTTP_STATUS_LINE_B64)")
          job_bytes=$FETCH_BYTES; [ "$action" = fetch ] || job_bytes=$(state_get "$(profile_meta "$id")" BYTES 0)
          set_final_status "$id" error "$BUILD_ERROR" validation "$action" "$job_started" "$(date +%s)" "$job_http" "$job_http_line" "$job_bytes" "$job_validation"
          event_log ERROR "$id" "$BUILD_ERROR"
          settle_failed_job "$id" "$action"
        fi
      else
        printf '%s\n' "$FETCH_ERROR" > "$ERRORS_DIR/$id.txt"
        set_final_status "$id" error "$FETCH_ERROR" download "$action" "$job_started" "$(date +%s)" "${FETCH_HTTP_STATUS:-}" "${FETCH_HTTP_LINE:-}" "${FETCH_BYTES:-0}"
        event_log ERROR "$id" "$FETCH_ERROR"
        settle_failed_job "$id" "$action"
      fi
    done
    sleep 0.2
  done
}

# Наборы geodata, на которые не ссылается ни одна собранная конфигурация.
# После перезапуска контейнера каталоги версий пусты, а наборы на накопителе
# целы, поэтому пока собраны не все профили, ничего не удаляется.
prune_geodata() {
  for prune_profile in "$PROFILES_DIR"/p-*.conf; do
    [ -f "$prune_profile" ] || continue
    prune_id=${prune_profile##*/}; prune_id=${prune_id%.conf}
    [ ! -s "$(profile_source "$prune_id")" ] || [ -s "$(profile_active_pointer "$prune_id")" ] || return 0
  done
  prune_keep=$RUNTIME_DIR/geodata-keep.$SELF_PID
  : > "$prune_keep" || return 0
  for prune_metadata in "$RUNTIME_DIR"/p-*.versions/v-*/.metadata/geodata.json \
                        "$RUNTIME_DIR"/p-*.candidate.*/.metadata/geodata.json; do
    [ -f "$prune_metadata" ] || continue
    if ! jq -er '.asset_dir | strings' "$prune_metadata" >> "$prune_keep" 2>/dev/null; then
      rm -f "$prune_keep"
      return 0
    fi
  done
  /scripts/geodata.sh prune "$prune_keep" || event_log ERROR system 'could not remove unused geodata assets'
  rm -f "$prune_keep"
}

refresh_worker() {
  adopt_self_pid
  prune_after=$(($(date +%s) + 3600))
  while :; do
    now=$(date +%s)
    if [ "$now" -ge "$prune_after" ]; then
      prune_after=$((now + 3600))
      prune_geodata
    fi
    for profile in "$PROFILES_DIR"/p-*.conf; do
      [ -f "$profile" ] || continue
      id=${profile##*/}; id=${id%.conf}
      { read -r refresh_url_b64
        read -r interval
        read -r use_provider_interval
      } <<EOF
$(state_load "$profile" URL_B64 REFRESH_SECONDS USE_PROVIDER_INTERVAL)
EOF
      [ -n "$refresh_url_b64" ] || continue
      { read -r provider_interval_b64
        read -r fetched
      } <<EOF
$(state_load "$(profile_meta "$id")" INTERVAL_B64 FETCHED_EPOCH)
EOF
      if [ "${use_provider_interval:-1}" != 0 ]; then
        provider_interval=$(b64_decode "$provider_interval_b64")
        valid_number "$provider_interval" && [ "$provider_interval" -ge 1 ] && [ "$provider_interval" -le 168 ] && interval=$((provider_interval * 3600))
      fi
      valid_number "$interval" || interval=3600
      valid_number "$fetched" || fetched=0
      # Провайдер отказал, но рабочая конфигурация пока оставлена: перепроверяем
      # быстро, чтобы отозванная подписка не жила ещё несколько интервалов.
      case "$(cat "$STATUS_DIR/$id.denied" 2>/dev/null || true)" in
        '1 '*|'2 '*) [ "$interval" -le 300 ] || interval=300 ;;
      esac
      { read -r refresh_state
        read -r refresh_action
        read -r refresh_finished
      } <<EOF
$(state_load "$STATUS_DIR/$id.conf" STATE ACTION FINISHED_EPOCH)
EOF
      case "$refresh_state" in queued|working) continue ;; esac
      valid_number "$refresh_finished" || refresh_finished=0
      [ "$refresh_action" != fetch ] || [ "$refresh_finished" -le "$fetched" ] || fetched=$refresh_finished
      [ -f "$JOBS_DIR/$id.job" ] || [ $((fetched + interval)) -gt "$now" ] || queue_job "$id" fetch
    done
    sleep 15
  done
}

# Пауза supervisor, которую прерывают HUP и TERM: обычный sleep досыпает до
# конца, и ловушка сигнала выполняется только после него.
pause() {
  sleep "$1" &
  PAUSE_PID=$!
  if [ "$STOPPING" = 0 ] && [ "$RESTART_REQUESTED" = 0 ]; then
    wait "$PAUSE_PID" 2>/dev/null || true
  fi
  kill "$PAUSE_PID" 2>/dev/null || true
  wait "$PAUSE_PID" 2>/dev/null || true
  PAUSE_PID=
  # Прервали новой конфигурацией — падения прежней к ней не относятся.
  [ "$RESTART_REQUESTED" = 0 ] || CORE_FAST_FAILS=0
}

reload() {
  RESTART_REQUESTED=1
  [ -z "$PAUSE_PID" ] || kill "$PAUSE_PID" 2>/dev/null || true
  [ -n "$XRAY_PID" ] && terminate_xray "$XRAY_PID" || true
}

terminate_xray() {
  terminate_pid=$1
  kill -TERM "$terminate_pid" 2>/dev/null || return 0
  terminate_attempt=0
  while [ "$terminate_attempt" -lt 50 ]; do
    kill -0 "$terminate_pid" 2>/dev/null || return 0
    terminate_attempt=$((terminate_attempt + 1))
    sleep 0.1
  done
  kill -KILL "$terminate_pid" 2>/dev/null || true
}

acquire_geodata_lease() {
  acquire_dir=$1
  if [ -n "$GEODATA_LEASE_DIR" ]; then
    release_geodata_lease || return 1
  fi
  /scripts/geodata.sh lease-acquire "$acquire_dir" "$$" || return 1
  GEODATA_LEASE_DIR=$acquire_dir
}

release_geodata_lease() {
  [ -n "$GEODATA_LEASE_DIR" ] || return 0
  release_dir=$GEODATA_LEASE_DIR
  /scripts/geodata.sh lease-release "$release_dir" "$$" || return 1
  GEODATA_LEASE_DIR=
}

discard_geodata_preflight() {
  case "$GEODATA_PREFLIGHT_DIR" in
    "$RUNTIME_DIR"/geodata-start.*) rm -rf "$GEODATA_PREFLIGHT_DIR" 2>/dev/null || true ;;
  esac
  GEODATA_PREFLIGHT_DIR=
  GEODATA_PREFLIGHT_METADATA=
}

prepare_runtime_geodata() {
  preflight_runtime=$1
  GEODATA_PREFLIGHT_ERROR=
  discard_geodata_preflight
  GEODATA_PREFLIGHT_DIR=$RUNTIME_DIR/geodata-start.$$.$(date +%s)
  mkdir -m 700 "$GEODATA_PREFLIGHT_DIR" || { GEODATA_PREFLIGHT_ERROR='could not create geodata preflight directory'; discard_geodata_preflight; return 1; }
  preflight_storage=$(jq -r '.storage // empty' "$preflight_runtime/.metadata/geodata.json" 2>/dev/null || true)
  case "$preflight_storage" in memory|persistent) ;; *) GEODATA_PREFLIGHT_ERROR='runtime geodata storage is invalid'; discard_geodata_preflight; return 2 ;; esac
  if [ "$preflight_storage" != "$GEODATA_STORAGE" ]; then
    GEODATA_PREFLIGHT_ERROR='runtime geodata storage is outdated'
    discard_geodata_preflight
    return 2
  fi
  preflight_overlay=$GEODATA_PREFLIGHT_DIR/overlay.json
  GEODATA_PREFLIGHT_METADATA=$GEODATA_PREFLIGHT_DIR/metadata.json
  preflight_log=$GEODATA_PREFLIGHT_DIR/prepare.log
  /scripts/geodata.sh prepare-start "$preflight_runtime/10-subscription.json" "$preflight_overlay" "$GEODATA_PREFLIGHT_METADATA" "$preflight_storage" 2> "$preflight_log"
  preflight_result=$?
  if [ "$preflight_result" -ne 0 ]; then
    GEODATA_PREFLIGHT_ERROR=$(tail -n 10 "$preflight_log" 2>/dev/null | tr '\r\n' '  ' | head -c 2048)
    [ -n "$GEODATA_PREFLIGHT_ERROR" ] || GEODATA_PREFLIGHT_ERROR='geodata preflight failed'
    discard_geodata_preflight
    return "$preflight_result"
  fi
  preflight_asset_dir=$(jq -r '.asset_dir // empty' "$GEODATA_PREFLIGHT_METADATA" 2>/dev/null || true)
  preflight_runtime_asset_dir=$(jq -r '.asset_dir // empty' "$preflight_runtime/.metadata/geodata.json" 2>/dev/null || true)
  if [ -z "$preflight_asset_dir" ] || [ "$preflight_asset_dir" != "$preflight_runtime_asset_dir" ]; then
    GEODATA_PREFLIGHT_ERROR='runtime geodata asset set is outdated'
    discard_geodata_preflight
    return 2
  fi
  jq -cS . "$preflight_overlay" > "$GEODATA_PREFLIGHT_DIR/overlay.new" 2>/dev/null &&
    jq -cS . "$preflight_runtime/70-container-geodata-tail.json" > "$GEODATA_PREFLIGHT_DIR/overlay.current" 2>/dev/null &&
    cmp -s "$GEODATA_PREFLIGHT_DIR/overlay.new" "$GEODATA_PREFLIGHT_DIR/overlay.current" || {
      GEODATA_PREFLIGHT_ERROR='runtime geodata overlay is outdated'
      discard_geodata_preflight
      return 2
    }
}

runtime_geodata_ready() {
  runtime_geodata_dir=$1
  runtime_geodata_asset_dir=$2
  runtime_geodata_metadata=$runtime_geodata_dir/.metadata/geodata.json
  jq -e '
    def safe_path_char:
      (. >= 48 and . <= 57) or (. >= 65 and . <= 90) or (. >= 97 and . <= 122) or
      . == 45 or . == 46 or . == 95;
    def safe_path_segment:
      type == "string" and length > 0 and (explode | all(.[]; safe_path_char));
    def safe_path:
      type == "string" and length > 0 and length <= 512 and
      (startswith("/") | not) and (contains("\\") | not) and
      (split("/") | all(.[]; . != "" and . != "." and . != ".." and safe_path_segment));
    (.assets | type) == "array" and all(.assets[]; type == "object" and (.file | safe_path))
  ' "$runtime_geodata_metadata" >/dev/null 2>&1 || return 1
  while IFS= read -r runtime_geodata_file; do
    [ -n "$runtime_geodata_file" ] || continue
    runtime_geodata_asset=$runtime_geodata_asset_dir/$runtime_geodata_file
    [ -f "$runtime_geodata_asset" ] && [ -s "$runtime_geodata_asset" ] && [ ! -L "$runtime_geodata_asset" ] || return 1
  done <<EOF
$(jq -r '.assets[].file' "$runtime_geodata_metadata")
EOF
}

stop() {
  STOPPING=1
  [ -z "$PAUSE_PID" ] || kill "$PAUSE_PID" 2>/dev/null || true
  [ -n "$XRAY_PID" ] && terminate_xray "$XRAY_PID" || true
  LISTENER_MODE=${LISTENER_MODE:-auto} REDIR_PORT=${REDIR_PORT:-12345} TPROXY_PORT=${TPROXY_PORT:-12346} /scripts/network.sh shutdown || true
}

cleanup_routing() {
  [ "$ROUTING_ACTIVE" = 1 ] || return 0
  LISTENER_MODE=${LISTENER_MODE:-auto} REDIR_PORT=${REDIR_PORT:-12345} TPROXY_PORT=${TPROXY_PORT:-12346} /scripts/network.sh cleanup >/dev/null 2>&1 || true
  ROUTING_ACTIVE=0
}

# Пока Xray не обслуживает трафик, ICMP echo-request с интерфейса RouterOS
# отбрасывается: на этом держатся netwatch и check-gateway=ping. Отказ
# установки правила логируется — иначе RouterOS считает шлюз живым.
block_probe() {
  [ "$PROBE_BLOCKED" = 0 ] || return 0
  if ! /scripts/network.sh probe-block > "$RUNTIME_DIR/probe.log" 2>&1; then
    probe_error=$(tail -n 5 "$RUNTIME_DIR/probe.log" 2>/dev/null | tr '\r\n' '  ' | head -c 512)
    [ "$PROBE_BLOCK_REPORTED" = 1 ] || event_log ERROR system "ICMP gateway probe could not be blocked: ${probe_error:-unknown error}"
    PROBE_BLOCK_REPORTED=1
    return 1
  fi
  PROBE_BLOCKED=1
  PROBE_BLOCK_REPORTED=0
  event_log INFO system 'ICMP gateway probe blocked until Xray is running'
}

allow_probe() {
  [ "$PROBE_BLOCKED" = 1 ] || return 0
  if ! /scripts/network.sh probe-allow > "$RUNTIME_DIR/probe.log" 2>&1; then
    probe_error=$(tail -n 5 "$RUNTIME_DIR/probe.log" 2>/dev/null | tr '\r\n' '  ' | head -c 512)
    event_log ERROR system "ICMP gateway probe could not be restored: ${probe_error:-unknown error}"
    return 1
  fi
  PROBE_BLOCKED=0
  event_log INFO system 'ICMP gateway probe restored: Xray is running'
}

# Лог ядра держим отдельно от журнала контейнера: xray пишет в свой stderr, а
# из RouterOS его не прочитать. Вывод дублируется в stdout, чтобы журнал
# контейнера не обеднел, и в файл с ограничением по размеру.
CORE_LOG_PID=
start_xray_core() {
  start_core_runtime=$1 start_core_assets=$2
  if [ -f "$CORE_LOG" ]; then
    core_log_size=$(wc -c < "$CORE_LOG" 2>/dev/null || printf 0)
    valid_number "$core_log_size" || core_log_size=0
    [ "$core_log_size" -le 262144 ] || mv -f "$CORE_LOG" "$CORE_LOG.1"
  fi
  printf '===== %s · %s · %s =====\n' \
    "$(date +'%Y-%m-%d %H:%M:%S')" "$ACTIVE_PROFILE_ID" "$(xray version 2>/dev/null | head -n1)" >> "$CORE_LOG"
  CORE_LOG_PID=
  rm -f "$CORE_FIFO"
  if mkfifo "$CORE_FIFO" 2>/dev/null; then
    awk -v f="$CORE_LOG" '{
      print; fflush()
      print >> f; fflush(f)
      if (++n >= 1500) { close(f); system("mv -f \"" f "\" \"" f ".1\""); n = 0 }
    }' < "$CORE_FIFO" &
    CORE_LOG_PID=$!
    XRAY_LOCATION_ASSET="$start_core_assets" xray run -confdir "$start_core_runtime" > "$CORE_FIFO" 2>&1 &
  else
    XRAY_LOCATION_ASSET="$start_core_assets" xray run -confdir "$start_core_runtime" &
  fi
  XRAY_PID=$!
}

# Причина падения — последняя значимая строка текущего запуска.
core_exit_reason() {
  awk '
    /^===== / { line = "" ; next }
    /\[Error\]|^panic:|^fatal error:|Failed to / { line = $0 }
    END {
      if (line == "") exit
      sub(/^[0-9\/]+ [0-9:.]+ /, "", line)
      print substr(line, 1, 400)
    }
  ' "$CORE_LOG" 2>/dev/null
}

# Состояние ядра для панели: она иначе видит только «не запущен» и не может
# отличить остановку от падения по кругу.
write_core_status() {
  core_status_tmp=$CORE_STATUS.$$
  {
    printf 'STATE=%s\n' "$1"
    printf 'PROFILE_ID=%s\n' "${2:-}"
    printf 'EXIT_CODE=%s\n' "${3:-}"
    printf 'FAST_FAILS=%s\n' "${4:-0}"
    printf 'RETRY_IN=%s\n' "${5:-0}"
    printf 'UPDATED=%s\n' "$(date +%s)"
    printf 'REASON_B64=%s\n' "$(b64_encode "${6:-}")"
  } > "$core_status_tmp" && mv "$core_status_tmp" "$CORE_STATUS" || rm -f "$core_status_tmp"
}

# Новая конфигурация прошла `xray -test`, но ядро с ней не живёт: возвращаем
# предыдущий каталог версии, а отпечаток упавшей запоминаем, чтобы плановое
# обновление не поставило её снова.
rollback_runtime_version() {
  rollback_reason=$1
  rollback_pointer=$(profile_active_pointer "$ACTIVE_PROFILE_ID") || return 1
  rollback_previous_pointer=$(profile_previous_pointer "$ACTIVE_PROFILE_ID") || return 1
  rollback_versions=$(profile_versions_dir "$ACTIVE_PROFILE_ID") || return 1
  rollback_previous=$(cat "$rollback_previous_pointer" 2>/dev/null || true)
  case "$rollback_previous" in ''|NONE|*[!0-9A-Za-z._-]*) return 1 ;; esac
  [ -d "$rollback_versions/$rollback_previous" ] || return 1
  rollback_current=$(cat "$rollback_pointer" 2>/dev/null || true)
  [ "$rollback_current" != "$rollback_previous" ] || return 1
  rollback_lock=$ACTIVE_PROFILE_ID-selection
  lock_job "$rollback_lock" || return 1
  if [ -d "$rollback_versions/$rollback_current" ]; then
    rollback_fingerprint=$(candidate_fingerprint "$rollback_versions/$rollback_current" 2>/dev/null || true)
    rollback_failed_file=$(failed_runtime_file "$ACTIVE_PROFILE_ID") || rollback_failed_file=
    if [ -n "$rollback_fingerprint" ] && [ -n "$rollback_failed_file" ]; then
      {
        printf 'FINGERPRINT=%s\n' "$rollback_fingerprint"
        printf 'SOURCE_SHA256=%s\n' "$(cat "$rollback_versions/$rollback_current/.metadata/source.sha256" 2>/dev/null || true)"
        jq -r 'first(.[] | select(.selected == true)) | "SELECTED_INDEX=\(.index)\nSELECTED_FINGERPRINT=\(.fingerprint)"' \
          "$rollback_versions/$rollback_current/.metadata/configs.json" 2>/dev/null || true
      } > "$rollback_failed_file.tmp.$$" &&
        mv "$rollback_failed_file.tmp.$$" "$rollback_failed_file" || rm -f "$rollback_failed_file.tmp.$$"
    fi
  fi
  if ! printf '%s\n' "$rollback_previous" > "$rollback_pointer.tmp.$$" ||
     ! mv "$rollback_pointer.tmp.$$" "$rollback_pointer"; then
    rm -f "$rollback_pointer.tmp.$$"
    unlock_job "$rollback_lock"
    return 1
  fi
  rm -f "$rollback_previous_pointer"
  # Профиль должен описывать то, что работает: после перезапуска контейнера
  # конфигурация собирается по нему заново.
  rollback_metadata=$rollback_versions/$rollback_previous/.metadata
  rollback_selection=$(jq -r 'first(.[] | select(.selected == true)) | "\(.index) \(.fingerprint)"' "$rollback_metadata/configs.json" 2>/dev/null || true)
  if [ -n "$rollback_selection" ]; then
    set_profile_selection "$(profile_path "$ACTIVE_PROFILE_ID")" "${rollback_selection%% *}" "${rollback_selection#* }" ||
      event_log ERROR "$ACTIVE_PROFILE_ID" 'could not restore the selected configuration after the rollback'
  fi
  rollback_source=$(profile_source "$ACTIVE_PROFILE_ID")
  rollback_source_sha=$(cat "$rollback_metadata/source.sha256" 2>/dev/null || true)
  if [ -n "$rollback_source_sha" ] && [ "$(source_sha256 "$rollback_source")" != "$rollback_source_sha" ]; then
    rollback_source_tmp=$RUNTIME_DIR/$ACTIVE_PROFILE_ID.source.rollback.$$
    if gunzip -c "$(profile_previous_source "$ACTIVE_PROFILE_ID")" > "$rollback_source_tmp" 2>/dev/null &&
       [ "$(source_sha256 "$rollback_source_tmp")" = "$rollback_source_sha" ] &&
       atomic_replace "$rollback_source_tmp" "$rollback_source"; then :; else
      rm -f "$rollback_source_tmp"
      event_log ERROR "$ACTIVE_PROFILE_ID" 'could not restore the subscription source after the rollback'
    fi
  fi
  rollback_version_file=$STATUS_DIR/$ACTIVE_PROFILE_ID.version
  rollback_version=$(cat "$rollback_version_file" 2>/dev/null || printf 0)
  valid_number "$rollback_version" || rollback_version=0
  printf '%s\n' "$((rollback_version + 1))" > "$rollback_version_file" 2>/dev/null || true
  unlock_job "$rollback_lock"
  rollback_message='Xray does not run with the new configuration; the previous working one is back'
  printf '%s\n' "$rollback_message${rollback_reason:+: $rollback_reason}" > "$ERRORS_DIR/$ACTIVE_PROFILE_ID.txt" 2>/dev/null || true
  event_log ERROR "$ACTIVE_PROFILE_ID" "$rollback_message${rollback_reason:+: $rollback_reason}"
  return 0
}

# Причина ожидания пишется один раз при смене: цикл идёт пять раз в секунду.
SUPERVISOR_HOLD_REASON=
supervisor_hold() {
  [ "$SUPERVISOR_HOLD_REASON" != "$1" ] || return 0
  SUPERVISOR_HOLD_REASON=$1
  event_log INFO system "interception on hold: $1"
}
supervisor_release() {
  [ -n "$SUPERVISOR_HOLD_REASON" ] || return 0
  SUPERVISOR_HOLD_REASON=
}

supervisor() {
  CORE_FAST_FAILS=0
  CORE_PROFILE=
  while [ "$STOPPING" = 0 ]; do
    RESTART_REQUESTED=0
    load_settings
    if [ "$RUN_ENABLED" != 1 ]; then
      supervisor_hold "proxy is switched off"
      GEODATA_BLOCKED_RUNTIME=
      LISTENER_BLOCKED_SIGNATURE=
      cleanup_routing
      block_probe || true
      if [ "$CORE_PROFILE" != stopped ]; then
        write_core_status stopped
        CORE_PROFILE=stopped
        CORE_FAST_FAILS=0
      fi
      sleep 1
      continue
    fi
    # Счётчик падений принадлежит профилю: после переключения он ни о чём.
    [ "$CORE_PROFILE" = "$ACTIVE_PROFILE_ID" ] || CORE_FAST_FAILS=0
    CORE_PROFILE=$ACTIVE_PROFILE_ID
    runtime_state=$(state_get "$STATUS_DIR/$ACTIVE_PROFILE_ID.conf" STATE idle)
    if [ -f "$JOBS_DIR/$ACTIVE_PROFILE_ID.job" ] || [ "$runtime_state" = queued ] || [ "$runtime_state" = working ]; then
      supervisor_hold "a configuration job is still running (state=$runtime_state)"
      cleanup_routing
      block_probe || true
      sleep 0.2
      continue
    fi
    runtime=$(profile_runtime_dir "$ACTIVE_PROFILE_ID")
    if [ -z "$runtime" ] || [ ! -d "$runtime" ]; then
      supervisor_hold "no validated configuration is installed yet"
      cleanup_routing
      block_probe || true
      runtime_source=$(profile_source "$ACTIVE_PROFILE_ID")
      runtime_empty=0
      if [ -s "$runtime_source" ] && jq -e 'type == "array" and length == 0' "$runtime_source" >/dev/null 2>&1; then runtime_empty=1; fi
      if [ "$runtime_empty" = 0 ] && [ ! -f "$JOBS_DIR/$ACTIVE_PROFILE_ID.job" ]; then
        case "$runtime_state" in
          queued|working|error) ;;
          *) [ -s "$runtime_source" ] && queue_job "$ACTIVE_PROFILE_ID" build || queue_job "$ACTIVE_PROFILE_ID" fetch ;;
        esac
      fi
      sleep 1
      continue
    fi
    if [ "$GEODATA_BLOCKED_RUNTIME" = "$runtime" ]; then
      supervisor_hold "geodata assets for this configuration are busy"
      cleanup_routing
      block_probe || true
      sleep 1
      continue
    fi
    runtime_listener_metadata=$runtime/.metadata/listener.json
    runtime_listener_valid=1
    if ! jq -e '
      type == "object" and
      (.mode == "tproxy" or .mode == "redir-tproxy" or .mode == "redir-tun") and
      (.redir_port | type) == "number" and (.redir_port | floor) == .redir_port and .redir_port >= 1 and .redir_port <= 65535 and
      (.tproxy_port | type) == "number" and (.tproxy_port | floor) == .tproxy_port and .tproxy_port >= 1 and .tproxy_port <= 65535
    ' "$runtime_listener_metadata" >/dev/null 2>&1; then
      runtime_listener_valid=0
      runtime_listener_mode=
      runtime_redir_port=
      runtime_tproxy_port=
    else
      runtime_listener_mode=$(jq -r '.mode' "$runtime_listener_metadata")
      runtime_redir_port=$(jq -r '.redir_port' "$runtime_listener_metadata")
      runtime_tproxy_port=$(jq -r '.tproxy_port' "$runtime_listener_metadata")
    fi
    if ! desired_listener_mode=$(LISTENER_MODE="$LISTENER_MODE" REDIR_PORT="$REDIR_PORT" TPROXY_PORT="$TPROXY_PORT" /scripts/network.sh resolve 2>/dev/null); then
      cleanup_routing
      block_probe || true
      event_log ERROR "$ACTIVE_PROFILE_ID" 'could not resolve current RouterOS listener mode'
      sleep 1
      continue
    fi
    listener_signature=$runtime:$desired_listener_mode:$REDIR_PORT:$TPROXY_PORT
    if [ "$runtime_listener_valid" != 1 ] ||
       [ "$runtime_listener_mode" != "$desired_listener_mode" ] ||
       [ "$runtime_redir_port" != "$REDIR_PORT" ] ||
       [ "$runtime_tproxy_port" != "$TPROXY_PORT" ]; then
      supervisor_hold "runtime was built for '$runtime_listener_mode' on ports $runtime_redir_port/$runtime_tproxy_port, kernel now offers '$desired_listener_mode' on $REDIR_PORT/$TPROXY_PORT"
      cleanup_routing
      block_probe || true
      if [ "$LISTENER_BLOCKED_SIGNATURE" != "$listener_signature" ]; then
        event_log INFO "$ACTIVE_PROFILE_ID" 'RouterOS listener runtime requires rebuild'
        if queue_job "$ACTIVE_PROFILE_ID" build; then
          LISTENER_BLOCKED_SIGNATURE=$listener_signature
        else
          event_log ERROR "$ACTIVE_PROFILE_ID" 'could not queue RouterOS listener rebuild'
        fi
      fi
      sleep 0.2
      continue
    fi
    LISTENER_BLOCKED_SIGNATURE=
    runtime_asset_dir=$(jq -r '.asset_dir // empty' "$runtime/.metadata/geodata.json" 2>/dev/null || true)
    case "$runtime_asset_dir" in
      "$RUNTIME_DIR"/geodata/*|"$APP_DIR"/geodata/*) ;;
      *) event_log ERROR "$ACTIVE_PROFILE_ID" 'invalid geodata asset directory'; sleep 3; continue ;;
    esac
    if [ -n "$GEODATA_LEASE_DIR" ] && ! release_geodata_lease; then
      event_log ERROR "$ACTIVE_PROFILE_ID" 'could not release stale geodata lease'
      sleep 1
      continue
    fi
    if ! /scripts/geodata.sh lease-release "$runtime_asset_dir" "$$" >/dev/null 2>&1; then
      event_log ERROR "$ACTIVE_PROFILE_ID" 'could not clear an untracked geodata lease'
      sleep 1
      continue
    fi
    prepare_runtime_geodata "$runtime"
    preflight_result=$?
    case "$preflight_result" in
      0) ;;
      2)
        event_log INFO "$ACTIVE_PROFILE_ID" "${GEODATA_PREFLIGHT_ERROR:-geodata runtime requires rebuild}"
        if queue_job "$ACTIVE_PROFILE_ID" build; then
          GEODATA_BLOCKED_RUNTIME=$runtime
        else
          event_log ERROR "$ACTIVE_PROFILE_ID" 'could not queue geodata runtime rebuild'
        fi
        sleep 0.2
        continue
        ;;
      75)
        sleep 0.2
        continue
        ;;
      *)
        event_log ERROR "$ACTIVE_PROFILE_ID" "${GEODATA_PREFLIGHT_ERROR:-geodata preflight failed}"
        GEODATA_BLOCKED_RUNTIME=$runtime
        cleanup_routing
        block_probe || true
        sleep 1
        continue
        ;;
    esac
    current_runtime=$(profile_runtime_dir "$ACTIVE_PROFILE_ID" 2>/dev/null || true)
    current_runtime_state=$(state_get "$STATUS_DIR/$ACTIVE_PROFILE_ID.conf" STATE idle)
    if [ "$STOPPING" = 1 ] || [ "$RESTART_REQUESTED" = 1 ] || [ "$current_runtime" != "$runtime" ] ||
       [ -f "$JOBS_DIR/$ACTIVE_PROFILE_ID.job" ] || [ "$current_runtime_state" = queued ] || [ "$current_runtime_state" = working ]; then
      discard_geodata_preflight
      [ "$STOPPING" = 0 ] || break
      continue
    fi
    if ! atomic_replace "$GEODATA_PREFLIGHT_METADATA" "$runtime/.metadata/geodata.json"; then
      GEODATA_PREFLIGHT_ERROR='could not update geodata runtime metadata'
      discard_geodata_preflight
      event_log ERROR "$ACTIVE_PROFILE_ID" "$GEODATA_PREFLIGHT_ERROR"
      GEODATA_BLOCKED_RUNTIME=$runtime
      sleep 1
      continue
    fi
    discard_geodata_preflight
    GEODATA_BLOCKED_RUNTIME=
    if ! runtime_geodata_ready "$runtime" "$runtime_asset_dir"; then
      event_log ERROR "$ACTIVE_PROFILE_ID" 'geodata assets are not ready'
      GEODATA_BLOCKED_RUNTIME=$runtime
      sleep 1
      continue
    fi
    apply_kernel_settings
    cleanup_routing
    block_probe || true
    [ "$STOPPING" = 0 ] || break
    [ "$RESTART_REQUESTED" = 0 ] || continue
    if ! acquire_geodata_lease "$runtime_asset_dir"; then
      event_log ERROR "$ACTIVE_PROFILE_ID" 'could not reserve geodata assets for Xray'
      sleep 1
      continue
    fi
    if [ "$STOPPING" = 1 ] || [ "$RESTART_REQUESTED" = 1 ]; then
      release_geodata_lease || event_log ERROR "$ACTIVE_PROFILE_ID" 'could not release geodata assets'
      [ "$STOPPING" = 0 ] || break
      continue
    fi
    event_log INFO "$ACTIVE_PROFILE_ID" "starting $(xray version 2>/dev/null | head -n1)"
    start_xray_core "$runtime" "$runtime_asset_dir"
    core_started=$(date +%s)
    printf '%s\n' "$XRAY_PID" > "$RUNTIME_DIR/xray.pid"
    if [ "$STOPPING" = 1 ] || [ "$RESTART_REQUESTED" = 1 ]; then
      terminate_xray "$XRAY_PID"
      wait "$XRAY_PID" 2>/dev/null || true
      XRAY_PID=
      rm -f "$RUNTIME_DIR/xray.pid"
      release_geodata_lease || event_log ERROR "$ACTIVE_PROFILE_ID" 'could not release geodata assets'
      [ "$STOPPING" = 0 ] || break
      continue
    fi
    # Готовность ядра проверяется по перехватывающему входу: он есть в любом
    # режиме, а локальные SOCKS и HTTP необязательны и по умолчанию выключены.
    if [ "$runtime_listener_mode" = tproxy ]; then
      xray_ready_port=$runtime_tproxy_port
    else
      xray_ready_port=$runtime_redir_port
    fi
    xray_ready=0
    startup_attempt=0
    while [ "$startup_attempt" -lt 300 ] && kill -0 "$XRAY_PID" 2>/dev/null; do
      if nc -z -w 1 127.0.0.1 "$xray_ready_port" >/dev/null 2>&1; then
        xray_ready=1
        break
      fi
      startup_attempt=$((startup_attempt + 1))
      sleep 0.1
    done
    if [ "$xray_ready" != 1 ]; then
      ready_reason=$(core_exit_reason)
      # Ядро мог остановить сам контейнер: новая конфигурация пришла, пока
      # прежняя ещё поднималась. Это не отказ ядра, и в журнале ему не место.
      if [ "$STOPPING" = 1 ] || [ "$RESTART_REQUESTED" = 1 ]; then
        event_log INFO "$ACTIVE_PROFILE_ID" 'Xray start interrupted by a newer configuration'
      else
        event_log ERROR "$ACTIVE_PROFILE_ID" \
          "Xray did not start listening on port $xray_ready_port${ready_reason:+: $ready_reason}"
      fi
      kill -0 "$XRAY_PID" 2>/dev/null && terminate_xray "$XRAY_PID"
      wait "$XRAY_PID" || true
      XRAY_PID=
      rm -f "$RUNTIME_DIR/xray.pid"
      [ -z "$CORE_LOG_PID" ] || wait "$CORE_LOG_PID" 2>/dev/null || true
      CORE_LOG_PID=
      release_geodata_lease || event_log ERROR "$ACTIVE_PROFILE_ID" 'could not release geodata assets'
      [ "$STOPPING" = 0 ] || break
      if [ "$RESTART_REQUESTED" = 1 ]; then
        CORE_FAST_FAILS=0
        continue
      fi
      # Ядро, не открывшее перехватывающий вход, ничем не лучше упавшего:
      # конфигурация прошла проверку, но работать с ней нельзя.
      CORE_FAST_FAILS=$((CORE_FAST_FAILS + 1))
      if [ "$CORE_FAST_FAILS" -ge 3 ] && rollback_runtime_version "$ready_reason"; then
        CORE_FAST_FAILS=0
        write_core_status rolled-back "$ACTIVE_PROFILE_ID" '' 0 0 "$ready_reason"
        continue
      fi
      write_core_status crashed "$ACTIVE_PROFILE_ID" '' "$CORE_FAST_FAILS" 3 \
        "${ready_reason:-did not start listening on port $xray_ready_port}"
      pause 3
      continue
    fi
    if [ "$STOPPING" = 1 ] || [ "$RESTART_REQUESTED" = 1 ]; then
      terminate_xray "$XRAY_PID"
      wait "$XRAY_PID" 2>/dev/null || true
      XRAY_PID=
      rm -f "$RUNTIME_DIR/xray.pid"
      release_geodata_lease || event_log ERROR "$ACTIVE_PROFILE_ID" 'could not release geodata assets'
      [ "$STOPPING" = 0 ] || break
      continue
    fi
    supervisor_release
    event_log INFO system "applying $runtime_listener_mode interception rules"
    core_killed_by_rules=0
    if ! LISTENER_MODE="$runtime_listener_mode" LISTENER_MODE_STRICT=1 REDIR_PORT="$runtime_redir_port" TPROXY_PORT="$runtime_tproxy_port" /scripts/network.sh apply > "$RUNTIME_DIR/network.log" 2>&1; then
      # Вывод apply уходит в отдельный файл, и раньше отказ ядра оставался
      # только там — в журнале роутера было пусто. Тащим его сюда целиком.
      network_error=$(tail -n 20 "$RUNTIME_DIR/network.log" 2>/dev/null | tr '\r\n' '  ' | head -c 2048)
      event_log ERROR system "network rules failed: ${network_error:-unknown error}"
      LISTENER_MODE="$LISTENER_MODE" REDIR_PORT="$REDIR_PORT" TPROXY_PORT="$TPROXY_PORT" /scripts/network.sh cleanup >/dev/null 2>&1 || true
      core_killed_by_rules=1
      terminate_xray "$XRAY_PID"
    else
      ROUTING_ACTIVE=1
      event_log INFO system "interception rules applied in $runtime_listener_mode mode"
      if [ "$STOPPING" = 1 ] || [ "$RESTART_REQUESTED" = 1 ] || ! kill -0 "$XRAY_PID" 2>/dev/null; then
        cleanup_routing
        block_probe || true
        terminate_xray "$XRAY_PID"
      else
        write_core_status running "$ACTIVE_PROFILE_ID" '' "$CORE_FAST_FAILS"
        allow_probe || true
      fi
    fi
    # wait прерывается пойманным сигналом раньше, чем ядро завершится, и
    # следующий запуск упёрся бы в ещё занятые порты прошлого.
    wait "$XRAY_PID"
    rc=$?
    while kill -0 "$XRAY_PID" 2>/dev/null; do
      wait "$XRAY_PID"
      rc=$?
    done
    XRAY_PID=
    rm -f "$RUNTIME_DIR/xray.pid"
    [ -z "$CORE_LOG_PID" ] || wait "$CORE_LOG_PID" 2>/dev/null || true
    CORE_LOG_PID=
    release_geodata_lease || event_log ERROR "$ACTIVE_PROFILE_ID" 'could not release geodata assets'
    cleanup_routing
    block_probe || true
    [ "$STOPPING" = 1 ] && break
    if [ "$RESTART_REQUESTED" = 1 ]; then
      CORE_FAST_FAILS=0
      continue
    fi
    # Падением подряд считается выход раньше тридцати секунд: ядро, прожившее
    # дольше, с конфигурацией совместимо, и виновата не она.
    core_runtime_seconds=$(( $(date +%s) - core_started ))
    core_reason=$(core_exit_reason)
    if [ "$core_killed_by_rules" = 1 ]; then
      # Ядро остановил сам контейнер, потому что не встали правила перехвата.
      # Конфигурация тут ни при чём, и откатывать её значило бы лечить не то.
      core_reason=${core_reason:-interception rules could not be applied}
      event_log ERROR "$ACTIVE_PROFILE_ID" "Xray stopped because interception rules failed"
      write_core_status crashed "$ACTIVE_PROFILE_ID" "$rc" 0 5 "$core_reason"
      pause 5
      continue
    fi
    if [ "$core_runtime_seconds" -lt 30 ]; then
      CORE_FAST_FAILS=$((CORE_FAST_FAILS + 1))
    else
      CORE_FAST_FAILS=1
    fi
    event_log ERROR "$ACTIVE_PROFILE_ID" "Xray exited with code $rc${core_reason:+: $core_reason}"
    if [ "$CORE_FAST_FAILS" -ge 3 ] && rollback_runtime_version "$core_reason"; then
      CORE_FAST_FAILS=0
      write_core_status rolled-back "$ACTIVE_PROFILE_ID" "$rc" 0 0 "$core_reason"
      continue
    fi
    # Повторы реже с каждым быстрым падением подряд: 3, 6, 12, 24, 48, 60.
    core_delay=3
    core_step=1
    while [ "$core_step" -lt "$CORE_FAST_FAILS" ] && [ "$core_delay" -lt 60 ]; do
      core_delay=$((core_delay * 2))
      core_step=$((core_step + 1))
    done
    [ "$core_delay" -le 60 ] || core_delay=60
    write_core_status crashed "$ACTIVE_PROFILE_ID" "$rc" "$CORE_FAST_FAILS" "$core_delay" "$core_reason"
    pause "$core_delay"
  done
}

initialize_storage
apply_kernel_settings 1
trap reload HUP USR1
trap stop TERM INT
LISTENER_MODE=${LISTENER_MODE:-auto} REDIR_PORT=${REDIR_PORT:-12345} TPROXY_PORT=${TPROXY_PORT:-12346} /scripts/network.sh shutdown >/dev/null 2>&1 || true
block_probe || true

# Версия ядра и доступность nftables в рантайме не меняются — считаем один раз,
# а не на каждый опрос статуса.
xray version 2>/dev/null | head -n1 > "$RUNTIME_DIR/xray.version" || : > "$RUNTIME_DIR/xray.version"
# Backend спрашиваем у network.sh: проверка там одна на весь контейнер, и она
# видит nf_tables, вкомпилированный в ядро без отдельного модуля. Своя проверка
# по lsmod отвечала иначе, из-за чего контейнер зря доставлял iptables, а панель
# показывала backend, которым перехват на самом деле не пользовался.
# В образе arm64 и amd64 только nftables; на armv7 и armv5 iptables уже внутри.
if [ "$(/scripts/network.sh backend 2>/dev/null || printf iptables)" != nftables ]; then
  if command -v apk >/dev/null 2>&1 && ! apk info -e iptables iptables-legacy >/dev/null 2>&1; then
    echo 'kernel has no nf_tables, installing iptables'
    if apk add --no-cache iptables iptables-legacy >/dev/null 2>&1; then
      rm -f /usr/sbin/iptables /usr/sbin/iptables-save /usr/sbin/iptables-restore
      ln -s /usr/sbin/iptables-legacy /usr/sbin/iptables
      ln -s /usr/sbin/iptables-legacy-save /usr/sbin/iptables-save
      ln -s /usr/sbin/iptables-legacy-restore /usr/sbin/iptables-restore
    else
      echo 'could not install iptables; interception will not work without network access on first start' >&2
    fi
  fi
  printf 'iptables\n' > "$RUNTIME_DIR/firewall.backend"
else
  if command -v apk >/dev/null 2>&1 && ! command -v nft >/dev/null 2>&1; then
    echo 'kernel has nf_tables, installing nftables'
    apk add --no-cache nftables >/dev/null 2>&1 || true
  fi
  # Удаляем iptables только убедившись, что nft на месте: иначе на armv7,
  # где nftables в образе нет вовсе, контейнер остался бы вообще без файрвола.
  if command -v apk >/dev/null 2>&1 && command -v nft >/dev/null 2>&1 &&
     apk info -e iptables iptables-legacy >/dev/null 2>&1; then
    echo 'nftables is in use, removing iptables'
    apk del iptables iptables-legacy >/dev/null 2>&1 || true
  fi
  printf 'nftables\n' > "$RUNTIME_DIR/firewall.backend"
fi
# Разворачиваем auto один раз, чтобы панель показывала режим, а не «auto».
if LISTENER_MODE=auto /scripts/network.sh resolve > "$RUNTIME_DIR/listener.auto" 2>> "$RUNTIME_DIR/network.log"; then
  :
else
  printf 'redir-tun\n' > "$RUNTIME_DIR/listener.auto"
fi

# md5crypt от admin, задокументирован в README.
BASIC_AUTH_HASH_DEFAULT='$1$xrayremn$Gr4qGSm.dBD8OHZ43KD2a.'

start_httpd() {
  auth=${BASIC_AUTH:-on}
  if [ "$auth" = off ]; then
    httpd -f -p 80 -h /www &
  else
    auth_user=${BASIC_AUTH_USER:-admin}
    auth_hash=${BASIC_AUTH_HASH:-$BASIC_AUTH_HASH_DEFAULT}
    printf '/:%s:%s\n' "$auth_user" "$auth_hash" > "$RUNTIME_DIR/httpd.conf"
    chmod 600 "$RUNTIME_DIR/httpd.conf" 2>/dev/null || true
    httpd -f -p 80 -h /www -c "$RUNTIME_DIR/httpd.conf" &
  fi
  HTTPD_PID=$!
}

start_process_jobs() {
  # Задания, переименованные в .work умершим воркером, возвращаем в очередь.
  for orphan in "$JOBS_DIR"/p-*.job.work.*; do
    [ -f "$orphan" ] || continue
    orphan_job=${orphan%%.job.work.*}.job
    if [ -f "$orphan_job" ]; then
      rm -f "$orphan"
    else
      mv "$orphan" "$orphan_job" 2>/dev/null || rm -f "$orphan"
    fi
  done
  # Воркер снимает файл задания сразу после записи статуса working. Если он
  # умер посреди скачивания или сборки (на роутере это обычно OOM), статус так
  # и остался бы working: плановое обновление такую подписку пропускает, а
  # supervisor держит перехват снятым. Возвращаем такие задания в очередь.
  for stalled in "$STATUS_DIR"/p-*.conf; do
    [ -f "$stalled" ] || continue
    stalled_id=${stalled##*/}; stalled_id=${stalled_id%.conf}
    case "$(state_get "$stalled" STATE)" in queued|working) ;; *) continue ;; esac
    [ ! -f "$JOBS_DIR/$stalled_id.job" ] || continue
    stalled_action=$(state_get "$stalled" ACTION)
    case "$stalled_action" in fetch|build) ;; *) stalled_action=build ;; esac
    [ "$stalled_action" = fetch ] || [ -s "$(profile_source "$stalled_id")" ] || stalled_action=fetch
    if queue_job "$stalled_id" "$stalled_action"; then
      event_log INFO "$stalled_id" "interrupted $stalled_action job queued again"
    else
      set_status "$stalled_id" error 'Задание было прервано' "$stalled_action" "$stalled_action" || true
    fi
  done
  process_jobs &
  JOBS_PID=$!
}

start_refresh_worker() {
  refresh_worker &
  REFRESH_PID=$!
}

# Автопереключение конфигурации. Проверка и выбор делаются теми же
# endpoint'ами, что и по кнопке в панели: CGI-скрипт — обычная программа, и
# вызвать его напрямую дешевле и честнее, чем держать вторую копию логики
# проб на 400 строк.
api_call() {
  api_action=$1 api_body=${2:-}
  REQUEST_METHOD=POST   QUERY_STRING="action=$api_action"   HTTP_HOST=localhost   HTTP_ORIGIN=http://localhost   CONTENT_LENGTH=${#api_body}   GATEWAY_INTERFACE=CGI/1.1     /www/cgi-bin/api <<API_REQUEST_BODY | awk 'body { print } /^\r?$/ { body = 1 }'
$api_body
API_REQUEST_BODY
}

# Чем кончилось переключение: switched, rejected, changed (выбрали другое) или
# timeout. Сборка может ждать скачивания geodata, поэтому срок большой.
failover_outcome() {
  outcome_id=$1 outcome_active=$2 outcome_target=$3 outcome_since=$4
  outcome_deadline=$(($(date +%s) + 300))
  while [ "$(date +%s)" -lt "$outcome_deadline" ]; do
    sleep 1
    [ ! -s "$(profile_pending_selection "$outcome_id")" ] && [ ! -f "$JOBS_DIR/$outcome_id.job" ] || continue
    case "$(state_get "$STATUS_DIR/$outcome_id.conf" STATE)" in queued|working) continue ;; esac
    load_settings
    [ "$ACTIVE_PROFILE_ID" = "$outcome_id" ] && [ "$RUN_ENABLED" = 1 ] || { printf changed; return; }
    # Прежний выбор вернулся: либо сборка не прошла, либо ядро с новой
    # конфигурацией не поднялось и сработал откат.
    case "$(state_get "$(profile_path "$outcome_id")" SELECTED_FINGERPRINT)" in
      "$outcome_target") ;;
      "$outcome_active") printf rejected; return ;;
      *) printf changed; return ;;
    esac
    outcome_updated=$(state_get "$CORE_STATUS" UPDATED 0)
    valid_number "$outcome_updated" || outcome_updated=0
    if [ "$(state_get "$CORE_STATUS" STATE)" = running ] && [ "$outcome_updated" -ge "$outcome_since" ]; then
      printf switched
      return
    fi
  done
  printf timeout
}

failover_worker() {
  adopt_self_pid
  failover_failures=0
  failover_profile=
  failover_series=
  failover_broken=0
  failover_rejected=
  failover_rejected_key=
  while :; do
    sleep 15
    load_settings
    if [ "$FAILOVER_ENABLED" != 1 ] || [ "$RUN_ENABLED" != 1 ]; then
      failover_failures=0
      continue
    fi
    failover_profile=$ACTIVE_PROFILE_ID
    failover_pid=$(cat "$RUNTIME_DIR/xray.pid" 2>/dev/null || true)
    valid_number "$failover_pid" && kill -0 "$failover_pid" 2>/dev/null || continue
    [ ! -f "$JOBS_DIR/$failover_profile.job" ] && [ ! -s "$(profile_pending_selection "$failover_profile")" ] || continue
    failover_last=$(cat "$RUNTIME_DIR/failover.at" 2>/dev/null || printf 0)
    valid_number "$failover_last" || failover_last=0
    failover_now=$(date +%s)
    [ $((failover_now - failover_last)) -ge "$FAILOVER_INTERVAL_SECONDS" ] || continue
    printf '%s\n' "$failover_now" > "$RUNTIME_DIR/failover.at"
    failover_index=$(state_get "$(profile_path "$failover_profile")" SELECTED_INDEX 0)
    valid_number "$failover_index" || failover_index=0
    failover_active=$(state_get "$(profile_path "$failover_profile")" SELECTED_FINGERPRINT)
    # Серия неудач относится к одной конфигурации одной подписки.
    [ "$failover_series" = "$failover_profile $failover_active" ] || failover_failures=0
    failover_series="$failover_profile $failover_active"
    # Пока выбранная отвечает, проверяется только она. Остальные нужны, когда
    # подошло время выбирать замену.
    failover_request="profile_id=$failover_profile"
    [ "$failover_failures" -ge 1 ] || failover_request="$failover_request&config_index=$failover_index"
    failover_results=$(api_call probe-all "$failover_request" 2>/dev/null || true)
    # Замер, который не состоялся, ничего не говорит о сервере.
    if ! printf '%s' "$failover_results" | jq -e --arg active "$failover_active" '
         .ok == true and ([.results[]? | select(.fingerprint == $active)] | length == 0 or any(.[]; .error == null))' >/dev/null 2>&1; then
      failover_error=$(printf '%s' "$failover_results" | jq -r --arg active "$failover_active" '
        .error // ([.results[]? | select(.fingerprint == $active) | .error | strings] | first) // empty' 2>/dev/null || true)
      [ "$failover_broken" = 1 ] ||
        event_log ERROR "$failover_profile" "automatic failover could not run its health check: ${failover_error:-no answer}"
      failover_broken=1
      continue
    fi
    failover_broken=0
    # Номер строки мог достаться другому серверу, если подписка обновилась во
    # время проверки, поэтому всё сверяется по отпечатку.
    failover_state=$(printf '%s' "$failover_results" | jq -r --arg active "$failover_active" '
      [.results[]? | select(.fingerprint == $active)] |
      if length == 0 then "unknown" elif any(.[]; .delay_ms != null) then "alive" else "dead" end' 2>/dev/null || true)
    case "$failover_state" in
      alive)
        [ "$failover_failures" = 0 ] || event_log INFO "$failover_profile" 'active configuration answers again'
        failover_failures=0
        continue
        ;;
      dead) ;;
      *) continue ;;
    esac
    failover_failures=$((failover_failures + 1))
    event_log INFO "$failover_profile" "active configuration did not answer the health check ($failover_failures in a row)"
    [ "$failover_failures" -ge 2 ] || continue
    failover_failures=0
    # Отвергнутые ядром не пробуются снова, пока не сменились подписка или
    # настройки: сборка на роутере дорогая, а падение ядра рвёт соединения.
    failover_key=$(cat "$(profile_source "$failover_profile")" "$STATE" 2>/dev/null | sha256sum | cut -c1-16)
    [ "$failover_key" = "$failover_rejected_key" ] || failover_rejected=
    failover_rejected_key=$failover_key
    # Сначала самая быстрая из живых: порядок в подписке ничего не обещает.
    failover_candidates=$(printf '%s' "$failover_results" | jq -r --arg active "$failover_active" '
      [.results[]? | select(.fingerprint != $active and .fingerprint != null and .delay_ms != null)] |
      sort_by(.delay_ms) | .[] | "\(.index) \(.fingerprint)"' 2>/dev/null || true)
    failover_skipped=$(printf '%s' "$failover_results" | jq -r '[.results[]? | select(.skipped == true)] | length' 2>/dev/null || true)
    if [ -z "$failover_candidates" ] && valid_number "$failover_skipped" && [ "$failover_skipped" -gt 0 ]; then
      # Следующая проверка начнёт с тех, до кого очередь не дошла.
      failover_failures=1
      event_log WARN "$failover_profile" "no checked configuration answers, $failover_skipped not checked yet; continuing on the next check"
      continue
    fi
    if [ -z "$failover_candidates" ]; then
      event_log ERROR "$failover_profile" 'no other configuration answers either; staying on the current one'
      continue
    fi
    failover_done=0
    while read -r failover_target failover_fingerprint; do
      case " $failover_rejected " in *" $failover_fingerprint "*) continue ;; esac
      failover_since=$(date +%s)
      failover_reply=$(api_call select-config "profile_id=$failover_profile&config_index=$failover_target&config_fingerprint=$failover_fingerprint&active_fingerprint=$failover_active")
      if ! printf '%s' "$failover_reply" | jq -e '.ok == true' >/dev/null 2>&1; then
        failover_error=$(printf '%s' "$failover_reply" | jq -r '.error // empty' 2>/dev/null || true)
        event_log WARN "$failover_profile" "could not switch the configuration automatically: ${failover_error:-no answer}"
        failover_done=1
        break
      fi
      # После перестановки в подписке номер строки уже другой.
      failover_index=$(printf '%s' "$failover_reply" | jq -r '.index // empty' 2>/dev/null || true)
      ! valid_number "$failover_index" || failover_target=$failover_index
      event_log INFO "$failover_profile" "switching to configuration $((failover_target + 1)) automatically"
      case "$(failover_outcome "$failover_profile" "$failover_active" "$failover_fingerprint" "$failover_since")" in
        switched)
          failover_index=$(state_get "$(profile_path "$failover_profile")" SELECTED_INDEX)
          ! valid_number "$failover_index" || failover_target=$failover_index
          event_log INFO "$failover_profile" "switched to configuration $((failover_target + 1)) automatically"
          failover_done=1
          ;;
        rejected)
          event_log WARN "$failover_profile" "Xray does not run with configuration $((failover_target + 1)); it is skipped until the subscription or the settings change"
          failover_rejected="$failover_rejected $failover_fingerprint"
          ;;
        changed)
          event_log INFO "$failover_profile" 'automatic switching stopped: the selection was changed'
          failover_done=1
          ;;
        *)
          event_log ERROR "$failover_profile" "configuration $((failover_target + 1)) is still not running; automatic switching stopped"
          failover_done=1
          ;;
      esac
      [ "$failover_done" = 0 ] || break
    done <<EOF
$failover_candidates
EOF
    [ "$failover_done" = 1 ] ||
      event_log ERROR "$failover_profile" 'other configurations answer, but Xray does not run with them; staying on the current one'
  done
}

start_process_checks() {
  process_checks &
  CHECKS_PID=$!
}

start_failover_worker() {
  failover_worker &
  FAILOVER_PID=$!
}

# Сторож httpd и воркеров. Живёт в подшелле, куда STOPPING не доходит, поэтому
# цикл бесконечный: с завершением PID 1 его снимет ядро.
watchdog() {
  adopt_self_pid
  while :; do
    sleep 5
    if ! kill -0 "$HTTPD_PID" 2>/dev/null; then
      event_log ERROR system 'web server stopped; restarting it'
      start_httpd
    fi
    if ! kill -0 "$JOBS_PID" 2>/dev/null; then
      event_log ERROR system 'job worker stopped; restarting it'
      start_process_jobs
    fi
    if ! kill -0 "$REFRESH_PID" 2>/dev/null; then
      event_log ERROR system 'refresh worker stopped; restarting it'
      start_refresh_worker
    fi
    if ! kill -0 "$CHECKS_PID" 2>/dev/null; then
      event_log ERROR system 'override check worker stopped; restarting it'
      start_process_checks
    fi
    if ! kill -0 "$FAILOVER_PID" 2>/dev/null; then
      event_log ERROR system 'failover worker stopped; restarting it'
      start_failover_worker
    fi
  done
}

start_httpd
event_log INFO system 'Web UI started on port 80'
start_process_jobs
start_refresh_worker
start_process_checks
start_failover_worker
watchdog &
supervisor
stop
