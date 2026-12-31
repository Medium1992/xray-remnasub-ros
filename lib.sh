#!/bin/sh

XRAY_DIR=${XRAY_DIR:-/etc/xray}
APP_DIR=$XRAY_DIR/remnasub
PROFILES_DIR=$APP_DIR/profiles
STATE=$APP_DIR/state.conf
RUNTIME_DIR=/dev/shm/xray-remnasub
JOBS_DIR=$RUNTIME_DIR/jobs
STATUS_DIR=$RUNTIME_DIR/status
ERRORS_DIR=$RUNTIME_DIR/errors
EVENT_LOG=$RUNTIME_DIR/events.log
CHECKS_DIR=$RUNTIME_DIR/checks
CORE_LOG=$RUNTIME_DIR/xray-core.log
CORE_FIFO=$RUNTIME_DIR/xray-core.fifo
CORE_STATUS=$RUNTIME_DIR/core.status
NETWORK_INFO_FILE=$RUNTIME_DIR/network.info
NETWORK_SYSCTL_ORIGINAL_FILE=$RUNTIME_DIR/sysctl.original

# Каталог профилей создаёт entrypoint.sh. Здесь его создавать нельзя: опрос
# панели посреди восстановления занял бы имя, которое ждёт новый набор.
mkdir -p "$JOBS_DIR" "$STATUS_DIR" "$ERRORS_DIR" "$CHECKS_DIR"

# Воркеры entrypoint — подшеллы PID 1, и $$ у них остаётся равным 1. Блокировка,
# подписанная таким номером, выглядела занятой живым процессом всегда, и после
# гибели воркера её уже никто не снимал. Поэтому владелец блокировок — отдельная
# переменная: воркер при старте записывает в неё свой настоящий PID.
SELF_PID=$$
adopt_self_pid() {
  self_pid_value=
  if [ -r /proc/self/stat ]; then
    read -r self_pid_value self_pid_rest < /proc/self/stat 2>/dev/null || self_pid_value=
  fi
  case "$self_pid_value" in ''|*[!0-9]*) SELF_PID=$$ ;; *) SELF_PID=$self_pid_value ;; esac
}

valid_number() { case "${1:-}" in ''|*[!0-9]*) return 1 ;; esac; }

# Адрес прослушивания входа: IPv4 или IPv6 литералом. Имена не принимаются —
# Xray разрешал бы их при каждом старте.
valid_listen_address() {
  case "${1:-}" in
    *:*)
      case "$1" in *[!0-9A-Fa-f:.]*) return 1 ;; esac
      [ "${#1}" -le 45 ] || return 1
      ;;
    *.*.*.*)
      printf '%s\n' "$1" | awk -F. 'NF == 4 {
          for (i = 1; i <= 4; i++) if ($i !~ /^[0-9]+$/ || length($i) > 3 || $i + 0 > 255) exit 1
          exit 0
        } { exit 1 }' || return 1
      ;;
    *) return 1 ;;
  esac
}
# Значение sysctl: число в диапазоне либо слово system. Остальное заменяется
# значением по умолчанию из последнего аргумента.
valid_sysctl_number() {
  eval "valid_sysctl_value=\${$1:-}"
  case "$valid_sysctl_value" in system) return 0 ;; esac
  if valid_number "$valid_sysctl_value" &&
     [ "$valid_sysctl_value" -ge "$2" ] && [ "$valid_sysctl_value" -le "$3" ]; then
    return 0
  fi
  eval "$1=\$4"
}
file_mtime() {
  if command -v stat >/dev/null 2>&1; then
    stat -c %Y "$1"
  elif command -v date >/dev/null 2>&1; then
    date -r "$1" +%s
  else
    busybox stat -c %Y "$1"
  fi
}
valid_header_block() {
  [ "${#1}" -le 16384 ] || return 1
  case "$1" in *"$(printf '\r')"*) return 1 ;; esac
  printf '%s\n' "$1" | awk '
    function trim(value) {gsub(/^[[:space:]]+|[[:space:]]+$/, "", value); return value}
    /^[[:space:]]*$/ {next}
    {
      # Ведущая решётка — выключенный заголовок: строка сохраняется, чтобы
      # значение не потерялось, но в запрос не попадает.
      line=$0
      sub(/^[[:space:]]*#/, "", line)
      separator=index(line, ":")
      if (separator < 2) exit 1
      key=trim(substr(line, 1, separator - 1))
      if (key !~ /^[A-Za-z0-9-]+$/) exit 1
      key=tolower(key)
      if (seen[key]++) exit 1
    }
  '
}
# Пустой акцент означает родной цвет темы.
# Приёмник лога: /dev/stdout, /dev/stderr, none или абсолютный путь без
# пробелов и обхода каталогов. Негодное значение заменяется умолчанием.
valid_log_sink() {
  eval "log_sink_value=\${$1:-}"
  case "$log_sink_value" in
    /dev/stdout|/dev/stderr|none) return 0 ;;
    /*[!\ ]*) case "$log_sink_value" in *..*|*' '*) ;; *) return 0 ;; esac ;;
  esac
  eval "$1=\$2"
}
valid_theme() {
  case "${1:-}" in auto|dark|light|graphite|midnight|forest|sepia) return 0 ;; *) return 1 ;; esac
}
valid_accent() {
  case "${1:-}" in
    '#'[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]) return 0 ;;
    *) return 1 ;;
  esac
}
valid_profile_id() {
  case "${1:-}" in p-*) ;; *) return 1 ;; esac
  case "${1#p-}" in ''|*[!0-9A-Za-z_-]*) return 1 ;; *) return 0 ;; esac
}
b64_encode() { printf '%s' "${1:-}" | openssl base64 -A 2>/dev/null; }
b64_decode() { [ -n "${1:-}" ] && printf '%s' "$1" | openssl base64 -d -A 2>/dev/null || true; }
json_string() { jq -Rn --arg value "${1:-}" '$value'; }

state_get() {
  state_file=$1 state_key=$2 state_fallback=${3:-}
  state_value=$(awk -F= -v key="$state_key" '$1 == key {sub(/^[^=]*=/, ""); print; exit}' "$state_file" 2>/dev/null || true)
  printf '%s' "${state_value:-$state_fallback}"
}

# Читает несколько ключей за один запуск awk и печатает значения по строке на
# ключ в порядке перечисления. Значение отделяется по первому '=', поэтому
# base64 не теряет padding. Замыкающая точка защищает последнее пустое
# значение от срезания подстановкой команд.
state_load() {
  state_load_file=$1
  shift
  [ -f "$state_load_file" ] || state_load_file=/dev/null
  awk -v keys="$*" '
    BEGIN {count = split(keys, wanted, " ")}
    {
      separator = index($0, "=")
      if (separator < 2) next
      key = substr($0, 1, separator - 1)
      if (key in value) next
      for (i = 1; i <= count; i++) {
        if (wanted[i] != key) continue
        value[key] = substr($0, separator + 1)
        break
      }
    }
    END {
      for (i = 1; i <= count; i++) print value[wanted[i]]
      print "."
    }
  ' "$state_load_file" 2>/dev/null
}

atomic_replace() {
  replace_source=$1 replace_target=$2
  if [ -f "$replace_target" ] && cmp -s "$replace_source" "$replace_target"; then
    rm -f "$replace_source"
    return 0
  fi
  replace_tmp=$replace_target.tmp.$$
  cp "$replace_source" "$replace_tmp" && chmod 600 "$replace_tmp" 2>/dev/null && mv "$replace_tmp" "$replace_target"
  replace_rc=$?
  rm -f "$replace_source" "$replace_tmp"
  return "$replace_rc"
}

event_log() {
  event_level=$1 event_scope=$2
  shift 2
  event_text=$(printf '%s' "$*" | tr '\r\n' '  ' | head -c 2048)
  event_line=$(printf '[%s] [%s] [%s] %s' "$(date '+%Y-%m-%d %H:%M:%S')" "$event_level" "$event_scope" "$event_text")
  printf '%s\n' "$event_line" >> "$EVENT_LOG"
  # Дублируем в stdout контейнера — RouterOS показывает его в /log. Кроме CGI:
  # там stdout это тело HTTP-ответа.
  [ -n "${GATEWAY_INTERFACE:-}" ] || [ -n "${REQUEST_METHOD:-}" ] || printf '%s\n' "$event_line"
  event_size=$(wc -c < "$EVENT_LOG" 2>/dev/null || printf 0)
  if valid_number "$event_size" && [ "$event_size" -gt 262144 ]; then
    tail -c 131072 "$EVENT_LOG" > "$EVENT_LOG.tmp.$SELF_PID" && mv "$EVENT_LOG.tmp.$SELF_PID" "$EVENT_LOG"
  fi
}

profile_path() { valid_profile_id "$1" && printf '%s/%s.conf' "$PROFILES_DIR" "$1"; }
profile_source() { printf '%s/%s.source.json' "$PROFILES_DIR" "$1"; }
profile_meta() { printf '%s/%s.meta' "$PROFILES_DIR" "$1"; }
profile_active_pointer() { valid_profile_id "$1" && printf '%s/%s.active' "$RUNTIME_DIR" "$1"; }
profile_versions_dir() { valid_profile_id "$1" && printf '%s/%s.versions' "$RUNTIME_DIR" "$1"; }
profile_previous_pointer() { valid_profile_id "$1" && printf '%s/%s.previous' "$RUNTIME_DIR" "$1"; }
profile_runtime_dir() {
  runtime_id=$1
  runtime_pointer=$(profile_active_pointer "$runtime_id") || return 1
  runtime_version=$(cat "$runtime_pointer" 2>/dev/null || true)
  case "$runtime_version" in ''|NONE|*[!0-9A-Za-z._-]*) return 1 ;; esac
  runtime_versions=$(profile_versions_dir "$runtime_id") || return 1
  [ -d "$runtime_versions/$runtime_version" ] || return 1
  printf '%s/%s' "$runtime_versions" "$runtime_version"
}
profile_runtime() {
  runtime_metadata_dir=$(profile_runtime_dir "$1") || return 1
  printf '%s/.metadata/runtime.json' "$runtime_metadata_dir"
}
profile_configs() {
  if configs_metadata_dir=$(profile_runtime_dir "$1"); then
    printf '%s/.metadata/configs.json' "$configs_metadata_dir"
    return 0
  fi
  # Ни одна сборка ещё не прошла: список с последней попытки нужен, чтобы в
  # панели можно было выбрать другую конфигурацию.
  configs_attempt_dir=$(profile_attempt_dir "$1") && [ -s "$configs_attempt_dir/configs.json" ] || return 1
  printf '%s/configs.json' "$configs_attempt_dir"
}
profile_attempt_dir() { valid_profile_id "$1" && printf '%s/%s.attempt' "$RUNTIME_DIR" "$1"; }
# Исходник, из которого собрана предыдущая версия: нужен откату.
profile_previous_source() { valid_profile_id "$1" && printf '%s/%s.source.previous.gz' "$RUNTIME_DIR" "$1"; }
# Выбор, который ещё не прошёл сборку. В профиль он попадает только вместе с
# установленной версией, иначе после перезапуска контейнера собиралась бы
# конфигурация, которую ядро уже отклонило.
profile_pending_selection() { valid_profile_id "$1" && printf '%s/%s.selection' "$STATUS_DIR" "$1"; }

source_sha256() { openssl dgst -sha256 "$1" 2>/dev/null | awk '{print $NF}'; }

# Что должно быть выбрано: ожидающий выбор, а без него сохранённый в профиле.
load_requested_selection() {
  REQUESTED_PENDING=0
  requested_file=$(profile_pending_selection "$1") || return 1
  if [ -s "$requested_file" ]; then
    REQUESTED_PENDING=1
  else
    requested_file=$(profile_path "$1") || return 1
  fi
  REQUESTED_INDEX=$(state_get "$requested_file" SELECTED_INDEX 0)
  valid_number "$REQUESTED_INDEX" || REQUESTED_INDEX=0
  REQUESTED_FINGERPRINT=$(state_get "$requested_file" SELECTED_FINGERPRINT)
}

save_pending_selection() {
  pending_file=$(profile_pending_selection "$1") || return 1
  printf 'SELECTED_INDEX=%s\nSELECTED_FINGERPRINT=%s\n' "$2" "$3" > "$pending_file.tmp.$$" &&
    mv "$pending_file.tmp.$$" "$pending_file" || { rm -f "$pending_file.tmp.$$"; return 1; }
}

# Сборка не удалась: выбор, ради которого она шла, снимается. Если тем временем
# выбрали что-то ещё, на тот выбор стоит своё задание.
drop_failed_selection() {
  lock_job "$1-selection" || return 1
  if load_requested_selection "$1" && [ "$REQUESTED_PENDING" = 1 ] &&
     [ "$REQUESTED_INDEX" = "${BUILD_REQUESTED_INDEX:-}" ] &&
     [ "$REQUESTED_FINGERPRINT" = "${BUILD_REQUESTED_FINGERPRINT:-}" ]; then
    rm -f "$(profile_pending_selection "$1")"
  fi
  unlock_job "$1-selection"
}

# Параметры, от которых зависит ответ провайдера. Серия отказов и скачанный
# ответ относятся только к тем, с которыми ушёл запрос.
request_signature() {
  {
    state_load "$1" URL_B64 HEADERS_B64 USE_PROFILE_HEADERS INSECURE_TLS
    state_get "$STATE" GLOBAL_HEADERS_B64
  } | sha256sum | cut -c1-16
}

# Меняется при восстановлении из копии: задание, начатое до него, не должно
# ставить старую подписку под тем же идентификатором.
profiles_revision() { cat "$RUNTIME_DIR/profiles.rev" 2>/dev/null || true; }

# Восстановление меняет каталог профилей целиком: нынешний становится
# profiles.old, на его место встаёт готовый profiles.new, затем state.conf.
# Оборванная замена до появления нового каталога отменяется, после —
# доводится до конца.
RESTORE_PROFILES=$PROFILES_DIR.new
RESTORE_PREVIOUS=$PROFILES_DIR.old
RESTORE_STATE=$STATE.restore
finish_interrupted_restore() {
  RESTORE_FINISHED=
  if [ -d "$RESTORE_PREVIOUS" ]; then
    if [ -d "$PROFILES_DIR" ]; then
      [ ! -f "$RESTORE_STATE" ] || mv "$RESTORE_STATE" "$STATE" || return 1
      RESTORE_FINISHED='completed'
    else
      mv "$RESTORE_PREVIOUS" "$PROFILES_DIR" || return 1
      RESTORE_FINISHED='undone, the previous subscriptions are back'
    fi
  fi
  rm -rf "$RESTORE_PREVIOUS" "$RESTORE_PROFILES" && rm -f "$RESTORE_STATE"
}

discard_build_candidate() {
  case "${BUILD_CANDIDATE_DIR:-}" in
    "$RUNTIME_DIR"/p-*.candidate.*) [ ! -e "$BUILD_CANDIDATE_DIR" ] || rm -rf "$BUILD_CANDIDATE_DIR" ;;
  esac
  BUILD_CANDIDATE_DIR=
}

clear_profile_runtime() {
  clear_id=$1
  clear_pointer=$(profile_active_pointer "$clear_id") || return 1
  clear_versions=$(profile_versions_dir "$clear_id") || return 1
  clear_previous=$(profile_previous_pointer "$clear_id") && rm -f "$clear_previous"
  forget_failed_runtime "$clear_id"
  rm -f "$(profile_pending_selection "$clear_id")" "$(profile_previous_source "$clear_id")"
  rm -rf "$(profile_attempt_dir "$clear_id")"
  clear_pointer_tmp=$clear_pointer.tmp.$$
  printf 'NONE\n' > "$clear_pointer_tmp" || return 1
  chmod 600 "$clear_pointer_tmp" 2>/dev/null || true
  mv "$clear_pointer_tmp" "$clear_pointer" || { rm -f "$clear_pointer_tmp"; return 1; }
  for clear_version in "$clear_versions"/v-*; do
    [ ! -d "$clear_version" ] || rm -rf "$clear_version" || return 1
  done
  return 0
}

lock_job() {
  lock_path=$JOBS_DIR/$1.lock lock_attempt=0
  while ! mkdir "$lock_path" 2>/dev/null; do
    lock_attempt=$((lock_attempt + 1))
    if [ "$lock_attempt" -ge 50 ]; then
      lock_owner=$(cat "$lock_path/pid" 2>/dev/null || true)
      if valid_number "$lock_owner" && kill -0 "$lock_owner" 2>/dev/null; then
        return 1
      fi
      rm -f "$lock_path/pid"
      rmdir "$lock_path" 2>/dev/null || return 1
      lock_attempt=0
    fi
    sleep 0.05
  done
  printf '%s\n' "$SELF_PID" > "$lock_path/pid" || { rm -f "$lock_path/pid"; rmdir "$lock_path" 2>/dev/null; return 1; }
}

unlock_job() {
  unlock_path=$JOBS_DIR/$1.lock
  rm -f "$unlock_path/pid"
  rmdir "$unlock_path" 2>/dev/null || true
}

queue_job_locked() {
  queue_id=$1 queue_action=$2
  valid_profile_id "$queue_id" || return 1
  case "$queue_action" in fetch|build) ;; *) return 1 ;; esac
  lock_job "$queue_id" || return 1
  queue_file=$JOBS_DIR/$queue_id.job
  [ "$(state_get "$queue_file" ACTION)" != fetch ] || queue_action=fetch
  queue_tmp=$JOBS_DIR/$queue_id.job.tmp.$$
  if ! printf 'ACTION=%s\nREQUESTED=%s\n' "$queue_action" "$(date +%s)" > "$queue_tmp"; then
    unlock_job "$queue_id"
    return 1
  fi
  chmod 600 "$queue_tmp" 2>/dev/null || true
  if ! mv "$queue_tmp" "$queue_file"; then
    rm -f "$queue_tmp"
    unlock_job "$queue_id"
    return 1
  fi
  set_status "$queue_id" queued 'Задание поставлено в очередь' queued "$queue_action" 0 0 || true
  unlock_job "$queue_id"
}

queue_job() {
  queue_lock_id=$1-selection
  if ! lock_job "$queue_lock_id"; then
    return 1
  fi
  if ! valid_profile_id "$1" || [ ! -f "$(profile_path "$1" 2>/dev/null)" ]; then
    unlock_job "$queue_lock_id"
    return 1
  fi
  queue_job_locked "$1" "$2"
  queue_result=$?
  unlock_job "$queue_lock_id"
  return "$queue_result"
}

set_final_status() {
  final_id=$1
  shift
  lock_job "$final_id" || return 1
  if [ ! -f "$JOBS_DIR/$final_id.job" ]; then
    set_status "$final_id" "$@"
    final_result=$?
  else
    final_result=0
  fi
  unlock_job "$final_id"
  return "$final_result"
}

set_status() {
  status_id=$1 status_state=$2 status_message=$3
  status_file=$STATUS_DIR/$status_id.conf
  status_stage=${4:-$status_state}
  status_action=${5:-$(state_get "$status_file" ACTION)}
  status_started=${6:-$(state_get "$status_file" STARTED_EPOCH 0)}
  status_finished=${7:-$(state_get "$status_file" FINISHED_EPOCH 0)}
  status_http=${8:-$(state_get "$status_file" HTTP_STATUS)}
  status_http_line=${9:-$(b64_decode "$(state_get "$status_file" HTTP_STATUS_LINE_B64)")}
  status_bytes=${10:-$(state_get "$status_file" BYTES 0)}
  status_validation=${11:-$(b64_decode "$(state_get "$status_file" VALIDATION_B64)")}
  status_tmp=$STATUS_DIR/$status_id.conf.tmp.$$
  cat > "$status_tmp" <<EOF
STATE=$status_state
STAGE=$status_stage
ACTION=$status_action
STARTED_EPOCH=$status_started
FINISHED_EPOCH=$status_finished
UPDATED=$(date +%s)
HTTP_STATUS=$status_http
HTTP_STATUS_LINE_B64=$(b64_encode "$status_http_line")
BYTES=$status_bytes
MESSAGE_B64=$(b64_encode "$status_message")
VALIDATION_B64=$(b64_encode "$status_validation")
EOF
  chmod 600 "$status_tmp" 2>/dev/null || true
  mv "$status_tmp" "$status_file"
}

set_file_value() {
  value_file=$1 value_key=$2 value_data=$3
  value_tmp=$RUNTIME_DIR/value.$$
  awk -F= -v key="$value_key" -v value="$value_data" '
    BEGIN{found=0}
    $1==key{print key "=" value; found=1; next}
    {print}
    END{if(!found) print key "=" value}
  ' "$value_file" > "$value_tmp" && atomic_replace "$value_tmp" "$value_file"
}

set_profile_selection() {
  selection_file=$1 selection_index=$2 selection_fingerprint=$3
  selection_tmp=$RUNTIME_DIR/selection.$$
  awk -F= -v selected_index="$selection_index" -v fingerprint="$selection_fingerprint" '
    BEGIN{have_index=0; have_fingerprint=0}
    $1=="MODE"{next}
    $1=="SELECTED_INDEX"{print "SELECTED_INDEX=" selected_index; have_index=1; next}
    $1=="SELECTED_FINGERPRINT"{print "SELECTED_FINGERPRINT=" fingerprint; have_fingerprint=1; next}
    {print}
    END{if(!have_index) print "SELECTED_INDEX=" selected_index; if(!have_fingerprint) print "SELECTED_FINGERPRINT=" fingerprint}
  ' "$selection_file" > "$selection_tmp" && atomic_replace "$selection_tmp" "$selection_file"
}

# Сравнивает кандидата с работающим runtime: совпал — Xray не перезапускается.
# Сравниваются фрагменты confdir, отпечаток исходника, выбранная позиция и
# ключ набора geodata. Содержимое файлов geodata не сравнивается: их обновляет
# сам Xray, и это выглядело бы как изменение конфигурации.
runtime_matches_candidate() {
  matches_id=$1
  matches_runtime=$(profile_runtime_dir "$matches_id" 2>/dev/null) || return 1
  [ -d "$matches_runtime" ] || return 1
  case "${BUILD_CANDIDATE_DIR:-}" in "$RUNTIME_DIR"/p-*.candidate.*) ;; *) return 1 ;; esac
  [ -d "$BUILD_CANDIDATE_DIR" ] || return 1
  for matches_file in \
    10-subscription.json 70-container-geodata-tail.json 80-container-log.json 90-container-inbounds.json \
    .metadata/configs.json .metadata/listener.json .metadata/source.sha256; do
    cmp -s "$BUILD_CANDIDATE_DIR/$matches_file" "$matches_runtime/$matches_file" || return 1
  done
  matches_new=$(jq -r '.asset_key // empty' "$BUILD_CANDIDATE_DIR/.metadata/geodata.json" 2>/dev/null) || return 1
  matches_old=$(jq -r '.asset_key // empty' "$matches_runtime/.metadata/geodata.json" 2>/dev/null) || return 1
  [ -n "$matches_new" ] && [ "$matches_new" = "$matches_old" ]
}

# Отпечаток собранного каталога по тем же файлам, что сравнивает
# runtime_matches_candidate. Нужен, чтобы узнать конфигурацию, на которой ядро
# уже падало, и не ставить её снова каждым плановым обновлением.
candidate_fingerprint() {
  fingerprint_dir=$1
  # Из geodata.json берётся только ключ набора: время подготовки и даты файлов
  # там новые у каждой сборки, и отпечаток с ними не совпал бы никогда.
  fingerprint_assets=$(jq -er '.asset_key | strings' "$fingerprint_dir/.metadata/geodata.json" 2>/dev/null) || return 1
  {
    printf '%s\n' "$fingerprint_assets"
    for fingerprint_file in \
      10-subscription.json 70-container-geodata-tail.json 80-container-log.json 90-container-inbounds.json \
      .metadata/configs.json .metadata/listener.json .metadata/source.sha256; do
      [ -f "$fingerprint_dir/$fingerprint_file" ] || return 1
      cat "$fingerprint_dir/$fingerprint_file" || return 1
    done
  } | sha256sum | cut -d' ' -f1
}

failed_runtime_file() { valid_profile_id "$1" && printf '%s/%s.failed' "$STATUS_DIR" "$1"; }

forget_failed_runtime() {
  forget_failed=$(failed_runtime_file "$1") || return 0
  rm -f "$forget_failed"
}

# Ручной повтор после отката: профиль уже описывает прежнюю конфигурацию,
# поэтому упавшая снова ставится в ожидающий выбор. Печатает нужное задание:
# если откатили и исходник подписки, его надо скачать заново.
retry_failed_runtime() {
  retry_file=$(failed_runtime_file "$1") || return 1
  retry_job=build
  if [ -s "$retry_file" ] && lock_job "$1-selection"; then
    retry_index=$(state_get "$retry_file" SELECTED_INDEX)
    retry_fingerprint=$(state_get "$retry_file" SELECTED_FINGERPRINT)
    if valid_number "$retry_index" && [ -n "$retry_fingerprint" ]; then
      save_pending_selection "$1" "$retry_index" "$retry_fingerprint" || true
    fi
    [ "$(state_get "$retry_file" SOURCE_SHA256)" = "$(source_sha256 "$(profile_source "$1")")" ] || retry_job=fetch
    unlock_job "$1-selection"
  fi
  forget_failed_runtime "$1"
  printf '%s' "$retry_job"
}

install_build_candidates_locked() {
  install_id=$1
  install_profile=$(profile_path "$install_id") || { BUILD_ERROR='Profile disappeared during installation'; return 1; }
  [ -f "$install_profile" ] || { BUILD_ERROR='Profile disappeared during installation'; return 1; }
  if [ "$(profiles_revision)" != "${BUILD_PROFILES_REV:-}" ]; then
    BUILD_SUPERSEDED=1
    discard_build_candidate
    return 2
  fi
  install_pointer=$(profile_active_pointer "$install_id") || { BUILD_ERROR='Profile runtime path is invalid'; return 1; }
  install_versions=$(profile_versions_dir "$install_id") || { BUILD_ERROR='Profile runtime path is invalid'; return 1; }
  install_version_file=$STATUS_DIR/$install_id.version
  install_version=$(cat "$install_version_file" 2>/dev/null || printf 0)
  valid_number "$install_version" || install_version=0
  install_version=$((install_version + 1))
  install_profile_next=$install_profile.next.$$
  install_profile_previous=$install_profile.previous.$$
  install_version_next=$install_version_file.next.$$
  install_version_previous=$install_version_file.previous.$$
  install_pointer_next=$install_pointer.next.$$
  install_had_version=0
  load_requested_selection "$install_id" || { BUILD_ERROR='Profile disappeared during installation'; return 1; }
  install_current_index=$REQUESTED_INDEX
  install_current_fingerprint=$REQUESTED_FINGERPRINT
  install_pending=$REQUESTED_PENDING
  if [ "$install_current_index" != "${BUILD_REQUESTED_INDEX:-$install_current_index}" ] ||
     [ "$install_current_fingerprint" != "${BUILD_REQUESTED_FINGERPRINT:-$install_current_fingerprint}" ]; then
    BUILD_SUPERSEDED=1
    discard_build_candidate
    return 2
  fi
  install_selected_index=$BUILD_SELECTED_INDEX
  install_selected_fingerprint=$BUILD_SELECTED_FINGERPRINT
  if [ "$install_current_index" = "$install_selected_index" ] &&
     [ "$install_current_fingerprint" = "$install_selected_fingerprint" ]; then
    if [ "${BUILD_EMPTY:-0}" = 1 ]; then
      if [ "$(cat "$install_pointer" 2>/dev/null || true)" = NONE ]; then
        BUILD_UNCHANGED=1
        return 3
      fi
    elif runtime_matches_candidate "$install_id"; then
      if [ "$install_pending" = 1 ]; then
        set_profile_selection "$install_profile" "$install_selected_index" "$install_selected_fingerprint" || {
          BUILD_ERROR='Could not save selection'
          return 1
        }
        rm -f "$(profile_pending_selection "$install_id")"
      fi
      BUILD_UNCHANGED=1
      discard_build_candidate
      return 3
    fi
  fi
  if [ "${BUILD_EMPTY:-0}" != 1 ] && [ "${BUILD_FORCED:-0}" != 1 ]; then
    install_failed_file=$(failed_runtime_file "$install_id") || install_failed_file=
    if [ -n "$install_failed_file" ] && [ -s "$install_failed_file" ]; then
      install_candidate_fingerprint=$(candidate_fingerprint "$BUILD_CANDIDATE_DIR" 2>/dev/null || true)
      if [ -n "$install_candidate_fingerprint" ] &&
         [ "$install_candidate_fingerprint" = "$(state_get "$install_failed_file" FINGERPRINT)" ]; then
        discard_build_candidate
        BUILD_ERROR='This configuration already crashed Xray; apply it again by hand to retry'
        return 1
      fi
    fi
  fi
  # Предыдущая версия каталога остаётся жить: на неё откатывается supervisor,
  # если ядро с новой не поднимается.
  install_previous_version=$(cat "$install_pointer" 2>/dev/null || true)
  case "$install_previous_version" in ''|NONE|*[!0-9A-Za-z._-]*) install_previous_version= ;; esac
  if [ -f "$install_version_file" ]; then
    cp "$install_version_file" "$install_version_previous" || { BUILD_ERROR='Could not stage current runtime version'; return 1; }
    install_had_version=1
  fi
  if ! cp "$install_profile" "$install_profile_previous" ||
     ! cp "$install_profile" "$install_profile_next" ||
     ! printf '%s\n' "$install_version" > "$install_version_next" ||
     ! set_profile_selection "$install_profile_next" "$install_selected_index" "$install_selected_fingerprint"; then
    rm -f "$install_profile_next" "$install_profile_previous" "$install_version_next" "$install_version_previous" "$install_pointer_next"
    discard_build_candidate
    BUILD_ERROR='Could not stage validated Xray configuration'
    return 1
  fi
  chmod 600 "$install_profile_next" "$install_profile_previous" "$install_version_next" "$install_pointer_next" 2>/dev/null || true
  install_target=
  if [ "${BUILD_EMPTY:-0}" = 1 ]; then
    printf 'NONE\n' > "$install_pointer_next" || {
      rm -f "$install_profile_next" "$install_profile_previous" "$install_version_next" "$install_version_previous" "$install_pointer_next"
      BUILD_ERROR='Could not stage empty subscription state'
      return 1
    }
  else
    case "${BUILD_CANDIDATE_DIR:-}" in
      "$RUNTIME_DIR"/p-*.candidate.*) ;;
      *) BUILD_ERROR='Validated configuration directory is missing'; return 1 ;;
    esac
    [ -d "$BUILD_CANDIDATE_DIR" ] &&
      [ -s "$BUILD_CANDIDATE_DIR/10-subscription.json" ] &&
      [ -s "$BUILD_CANDIDATE_DIR/70-container-geodata-tail.json" ] &&
      [ -s "$BUILD_CANDIDATE_DIR/80-container-log.json" ] &&
      [ -s "$BUILD_CANDIDATE_DIR/90-container-inbounds.json" ] &&
      [ -s "$BUILD_CANDIDATE_DIR/.metadata/runtime.json" ] &&
      [ -s "$BUILD_CANDIDATE_DIR/.metadata/configs.json" ] &&
      [ -s "$BUILD_CANDIDATE_DIR/.metadata/geodata.json" ] &&
      [ -s "$BUILD_CANDIDATE_DIR/.metadata/listener.json" ] &&
      [ -s "$BUILD_CANDIDATE_DIR/.metadata/source.sha256" ] || {
        rm -f "$install_profile_next" "$install_profile_previous" "$install_version_next" "$install_version_previous" "$install_pointer_next"
        discard_build_candidate
        BUILD_ERROR='Validated configuration directory is incomplete'
        return 1
      }
    mkdir -p "$install_versions" || {
      rm -f "$install_profile_next" "$install_profile_previous" "$install_version_next" "$install_version_previous" "$install_pointer_next"
      discard_build_candidate
      BUILD_ERROR='Could not create profile runtime directory'
      return 1
    }
    install_target=$install_versions/v-$install_version-$$
    [ ! -e "$install_target" ] || {
      rm -f "$install_profile_next" "$install_profile_previous" "$install_version_next" "$install_version_previous" "$install_pointer_next"
      discard_build_candidate
      BUILD_ERROR='Runtime version already exists'
      return 1
    }
    if ! mv "$BUILD_CANDIDATE_DIR" "$install_target"; then
      rm -f "$install_profile_next" "$install_profile_previous" "$install_version_next" "$install_version_previous" "$install_pointer_next"
      discard_build_candidate
      BUILD_ERROR='Could not stage validated configuration directory'
      return 1
    fi
    BUILD_CANDIDATE_DIR=
    printf '%s\n' "${install_target##*/}" > "$install_pointer_next" || {
      rm -rf "$install_target"
      rm -f "$install_profile_next" "$install_profile_previous" "$install_version_next" "$install_version_previous" "$install_pointer_next"
      BUILD_ERROR='Could not stage active runtime pointer'
      return 1
    }
  fi
  chmod 600 "$install_profile_next" "$install_version_next" "$install_pointer_next" 2>/dev/null || true
  if ! mv "$install_profile_next" "$install_profile"; then
    [ -z "$install_target" ] || rm -rf "$install_target"
    rm -f "$install_profile_next" "$install_profile_previous" "$install_version_next" "$install_version_previous" "$install_pointer_next"
    BUILD_ERROR='Could not publish validated Xray configuration'
    return 1
  fi
  if ! mv "$install_version_next" "$install_version_file"; then
    mv "$install_profile_previous" "$install_profile" 2>/dev/null || true
    [ -z "$install_target" ] || rm -rf "$install_target"
    rm -f "$install_profile_next" "$install_version_next" "$install_version_previous" "$install_pointer_next"
    BUILD_ERROR='Could not publish Xray runtime metadata'
    return 1
  fi
  if ! mv "$install_pointer_next" "$install_pointer"; then
    mv "$install_profile_previous" "$install_profile" 2>/dev/null || true
    if [ "$install_had_version" = 1 ]; then
      mv "$install_version_previous" "$install_version_file" 2>/dev/null || true
    else
      rm -f "$install_version_file"
    fi
    [ -z "$install_target" ] || rm -rf "$install_target"
    rm -f "$install_profile_next" "$install_version_next" "$install_pointer_next"
    BUILD_ERROR='Could not activate validated Xray configuration'
    return 1
  fi
  rm -f "$install_profile_previous" "$install_version_previous" "$(profile_pending_selection "$install_id")"
  rm -rf "$(profile_attempt_dir "$install_id")"
  install_previous_pointer=$(profile_previous_pointer "$install_id") || install_previous_pointer=
  if [ -n "$install_previous_pointer" ]; then
    if [ -n "$install_target" ] && [ -n "$install_previous_version" ] &&
       [ -d "$install_versions/$install_previous_version" ]; then
      printf '%s\n' "$install_previous_version" > "$install_previous_pointer.tmp.$$" &&
        mv "$install_previous_pointer.tmp.$$" "$install_previous_pointer" ||
        rm -f "$install_previous_pointer.tmp.$$"
    else
      rm -f "$install_previous_pointer"
    fi
  fi
  for install_old in "$install_versions"/v-*; do
    [ -d "$install_old" ] || continue
    [ -n "$install_target" ] && [ "$install_old" = "$install_target" ] && continue
    [ -n "$install_previous_version" ] && [ "$install_old" = "$install_versions/$install_previous_version" ] && continue
    rm -rf "$install_old" 2>/dev/null || true
  done
  return 0
}

install_build_candidates() {
  install_lock_id=$1-selection
  if ! lock_job "$install_lock_id"; then
    BUILD_ERROR='Could not lock profile selection'
    return 1
  fi
  install_build_candidates_locked "$1"
  install_result=$?
  unlock_job "$install_lock_id"
  return "$install_result"
}

# state_load отдаёт пустую строку и для отсутствующего ключа, и для пустого;
# валидация ниже приводит каждое поле к допустимому диапазону.
load_settings() {
  { read -r ACTIVE_PROFILE_ID
    read -r RUN_ENABLED
    read -r GLOBAL_HEADERS_B64
    read -r LISTENER_MODE
    read -r REDIR_PORT
    read -r TPROXY_PORT
    read -r LOG_LEVEL
    read -r XRAY_LOG_ERROR
    read -r XRAY_LOG_ACCESS
    read -r XRAY_LOG_DNS
    read -r XRAY_LOG_MASK_ADDRESS
    read -r NETWORK_DISABLE_IPV6
    read -r NETWORK_DISABLE_MULTICAST
    read -r NETWORK_QDISC
    read -r NETWORK_CT_ESTABLISHED
    read -r NETWORK_CT_SYN_SENT
    read -r NETWORK_CT_SYN_RECV
    read -r NETWORK_CT_FIN_WAIT
    read -r NETWORK_CT_CLOSE_WAIT
    read -r NETWORK_CT_LAST_ACK
    read -r NETWORK_CT_TIME_WAIT
    read -r NETWORK_CT_CLOSE
    read -r NETWORK_CT_UNACKNOWLEDGED
    read -r NETWORK_CT_UDP_STREAM
    read -r NETWORK_TCP_NOTSENT_LOWAT
    read -r NETWORK_TCP_SLOW_START_AFTER_IDLE
    read -r NETWORK_TCP_MTU_PROBING
    read -r NETWORK_TCP_FIN_TIMEOUT
    read -r NETWORK_TCP_CONGESTION
    read -r NETWORK_TCP_BUFFER_MAX
    read -r XRAY_SNIFFING_ENABLED
    read -r XRAY_SNIFFING_ROUTE_ONLY
    read -r XRAY_PROBE_URL_B64
    read -r XRAY_PROBE_TIMEOUT_SECONDS
    read -r XRAY_PROBE_HTTP_METHOD
    read -r GEODATA_STORAGE
    read -r FAILOVER_ENABLED
    read -r FAILOVER_INTERVAL_SECONDS
    read -r DNS_OVERRIDE_ENABLED
    read -r DNS_OVERRIDE_B64
    read -r ROUTING_RULES_ENABLED
    read -r ROUTING_RULES_POSITION
    read -r ROUTING_RULES_B64
    read -r EXTRA_OUTBOUNDS_ENABLED
    read -r EXTRA_OUTBOUNDS_B64
    read -r INBOUND_STRIP_SOCKS
    read -r INBOUND_STRIP_HTTP
    read -r LOCAL_SOCKS_ENABLED
    read -r LOCAL_SOCKS_PORT
    read -r LOCAL_SOCKS_USER_B64
    read -r LOCAL_SOCKS_PASS_B64
    read -r LOCAL_HTTP_ENABLED
    read -r LOCAL_HTTP_PORT
    read -r LOCAL_HTTP_USER_B64
    read -r LOCAL_HTTP_PASS_B64
    read -r UI_THEME
    read -r UI_ACCENT
    read -r XRAY_SNIFFING_INHERIT
    read -r XRAY_SNIFFING_EXCLUDE_B64
    read -r DEFAULT_HWID
    read -r DNS_INBOUND_ENABLED
    read -r DNS_INBOUND_PORT
    read -r FAKEDNS_GUARD_ENABLED
    read -r XRAY_SNIFFING_DEST
    read -r XRAY_SNIFFING_METADATA_ONLY
    read -r XRAY_SNIFFING_EXCLUDE_IPS_B64
    read -r TUN_MTU
    read -r DNS_INBOUND_LISTEN
    read -r LOCAL_SOCKS_LISTEN
    read -r LOCAL_HTTP_LISTEN
  } <<EOF
$(state_load "$STATE" \
  ACTIVE_PROFILE_ID RUN_ENABLED GLOBAL_HEADERS_B64 LISTENER_MODE REDIR_PORT TPROXY_PORT LOG_LEVEL \
  XRAY_LOG_ERROR XRAY_LOG_ACCESS XRAY_LOG_DNS XRAY_LOG_MASK_ADDRESS \
  NETWORK_DISABLE_IPV6 NETWORK_DISABLE_MULTICAST NETWORK_QDISC \
  NETWORK_CT_ESTABLISHED NETWORK_CT_SYN_SENT NETWORK_CT_SYN_RECV NETWORK_CT_FIN_WAIT \
  NETWORK_CT_CLOSE_WAIT NETWORK_CT_LAST_ACK NETWORK_CT_TIME_WAIT NETWORK_CT_CLOSE \
  NETWORK_CT_UNACKNOWLEDGED NETWORK_CT_UDP_STREAM \
  NETWORK_TCP_NOTSENT_LOWAT NETWORK_TCP_SLOW_START_AFTER_IDLE NETWORK_TCP_MTU_PROBING \
  NETWORK_TCP_FIN_TIMEOUT NETWORK_TCP_CONGESTION NETWORK_TCP_BUFFER_MAX \
  XRAY_SNIFFING_ENABLED XRAY_SNIFFING_ROUTE_ONLY \
  XRAY_PROBE_URL_B64 XRAY_PROBE_TIMEOUT_SECONDS XRAY_PROBE_HTTP_METHOD \
  GEODATA_STORAGE FAILOVER_ENABLED FAILOVER_INTERVAL_SECONDS DNS_OVERRIDE_ENABLED DNS_OVERRIDE_B64 \
  ROUTING_RULES_ENABLED ROUTING_RULES_POSITION ROUTING_RULES_B64 \
  EXTRA_OUTBOUNDS_ENABLED EXTRA_OUTBOUNDS_B64 \
  INBOUND_STRIP_SOCKS INBOUND_STRIP_HTTP \
  LOCAL_SOCKS_ENABLED LOCAL_SOCKS_PORT LOCAL_SOCKS_USER_B64 LOCAL_SOCKS_PASS_B64 \
  LOCAL_HTTP_ENABLED LOCAL_HTTP_PORT LOCAL_HTTP_USER_B64 LOCAL_HTTP_PASS_B64 \
  UI_THEME UI_ACCENT \
  XRAY_SNIFFING_INHERIT XRAY_SNIFFING_EXCLUDE_B64 DEFAULT_HWID \
  DNS_INBOUND_ENABLED DNS_INBOUND_PORT FAKEDNS_GUARD_ENABLED \
  XRAY_SNIFFING_DEST XRAY_SNIFFING_METADATA_ONLY XRAY_SNIFFING_EXCLUDE_IPS_B64 \
  TUN_MTU DNS_INBOUND_LISTEN LOCAL_SOCKS_LISTEN LOCAL_HTTP_LISTEN)
EOF

  case "$RUN_ENABLED" in 0|1) ;; *) RUN_ENABLED=0 ;; esac
  case "$LISTENER_MODE" in auto|tproxy|redir-tproxy|redir-tun) ;; *) LISTENER_MODE=auto ;; esac
  valid_number "$REDIR_PORT" && [ "$REDIR_PORT" -ge 1 ] && [ "$REDIR_PORT" -le 65535 ] || REDIR_PORT=12345
  valid_number "$TPROXY_PORT" && [ "$TPROXY_PORT" -ge 1 ] && [ "$TPROXY_PORT" -le 65535 ] || TPROXY_PORT=12346
  [ "$REDIR_PORT" != "$TPROXY_PORT" ] || TPROXY_PORT=12346
  case "$LOG_LEVEL" in none|debug|info|warning|error) ;; *) LOG_LEVEL=warning ;; esac
  # Пустое значение убирает ключ из конфигурации.
  valid_log_sink XRAY_LOG_ERROR /dev/stderr
  valid_log_sink XRAY_LOG_ACCESS /dev/stdout
  case "$XRAY_LOG_DNS" in 1) ;; *) XRAY_LOG_DNS=0 ;; esac
  case "$XRAY_LOG_MASK_ADDRESS" in 1) ;; *) XRAY_LOG_MASK_ADDRESS=0 ;; esac
  case "$NETWORK_DISABLE_IPV6" in 0|1) ;; *) NETWORK_DISABLE_IPV6=1 ;; esac
  case "$NETWORK_DISABLE_MULTICAST" in 0|1) ;; *) NETWORK_DISABLE_MULTICAST=1 ;; esac
  case "$NETWORK_QDISC" in system|fq_codel|cake|codel|sfq|pfifo|bfifo) ;; *) NETWORK_QDISC=fq_codel ;; esac
  valid_number "$NETWORK_CT_ESTABLISHED" && [ "$NETWORK_CT_ESTABLISHED" -ge 1 ] && [ "$NETWORK_CT_ESTABLISHED" -le 604800 ] || NETWORK_CT_ESTABLISHED=86400
  valid_number "$NETWORK_CT_SYN_SENT" && [ "$NETWORK_CT_SYN_SENT" -ge 1 ] && [ "$NETWORK_CT_SYN_SENT" -le 604800 ] || NETWORK_CT_SYN_SENT=5
  valid_number "$NETWORK_CT_SYN_RECV" && [ "$NETWORK_CT_SYN_RECV" -ge 1 ] && [ "$NETWORK_CT_SYN_RECV" -le 604800 ] || NETWORK_CT_SYN_RECV=5
  valid_number "$NETWORK_CT_FIN_WAIT" && [ "$NETWORK_CT_FIN_WAIT" -ge 1 ] && [ "$NETWORK_CT_FIN_WAIT" -le 604800 ] || NETWORK_CT_FIN_WAIT=10
  valid_number "$NETWORK_CT_CLOSE_WAIT" && [ "$NETWORK_CT_CLOSE_WAIT" -ge 1 ] && [ "$NETWORK_CT_CLOSE_WAIT" -le 604800 ] || NETWORK_CT_CLOSE_WAIT=10
  valid_number "$NETWORK_CT_LAST_ACK" && [ "$NETWORK_CT_LAST_ACK" -ge 1 ] && [ "$NETWORK_CT_LAST_ACK" -le 604800 ] || NETWORK_CT_LAST_ACK=10
  valid_number "$NETWORK_CT_TIME_WAIT" && [ "$NETWORK_CT_TIME_WAIT" -ge 1 ] && [ "$NETWORK_CT_TIME_WAIT" -le 604800 ] || NETWORK_CT_TIME_WAIT=10
  valid_number "$NETWORK_CT_CLOSE" && [ "$NETWORK_CT_CLOSE" -ge 1 ] && [ "$NETWORK_CT_CLOSE" -le 604800 ] || NETWORK_CT_CLOSE=10
  valid_number "$NETWORK_CT_UNACKNOWLEDGED" && [ "$NETWORK_CT_UNACKNOWLEDGED" -ge 1 ] && [ "$NETWORK_CT_UNACKNOWLEDGED" -le 604800 ] || NETWORK_CT_UNACKNOWLEDGED=300
  valid_number "$NETWORK_CT_UDP_STREAM" && [ "$NETWORK_CT_UDP_STREAM" -ge 1 ] && [ "$NETWORK_CT_UDP_STREAM" -le 604800 ] || NETWORK_CT_UDP_STREAM=180
  # TCP-тюнинг: system значит «вернуть значение ядра на момент старта», поэтому
  # это допустимое значение наравне с числом.
  valid_sysctl_number NETWORK_TCP_NOTSENT_LOWAT 0 268435456 131072
  case "$NETWORK_TCP_SLOW_START_AFTER_IDLE" in system|0|1) ;; *) NETWORK_TCP_SLOW_START_AFTER_IDLE=0 ;; esac
  case "$NETWORK_TCP_MTU_PROBING" in system|0|1|2) ;; *) NETWORK_TCP_MTU_PROBING=1 ;; esac
  valid_sysctl_number NETWORK_TCP_FIN_TIMEOUT 1 600 30
  case "$NETWORK_TCP_CONGESTION" in ''|*[!a-z0-9_]*) NETWORK_TCP_CONGESTION=system ;; esac
  valid_sysctl_number NETWORK_TCP_BUFFER_MAX 65536 536870912 system
  case "$XRAY_SNIFFING_ENABLED" in 0|1) ;; *) XRAY_SNIFFING_ENABLED=1 ;; esac
  case "$XRAY_SNIFFING_ROUTE_ONLY" in 0|1) ;; *) XRAY_SNIFFING_ROUTE_ONLY=1 ;; esac
  # Ключа нет в настройках, сохранённых до появления наследования. Тот, кто
  # менял sniffing руками, свои значения и сохраняет; нетронутые умолчания
  # уступают настройкам из подписки.
  case "$XRAY_SNIFFING_INHERIT" in
    0|1) ;;
    *) if [ "$XRAY_SNIFFING_ENABLED:$XRAY_SNIFFING_ROUTE_ONLY" = 1:1 ]; then XRAY_SNIFFING_INHERIT=1; else XRAY_SNIFFING_INHERIT=0; fi ;;
  esac
  # Установки, сделанные до появления своего идентификатора, остаются на общем:
  # смена x-hwid заняла бы у провайдера ещё одно место в лимите устройств.
  case "$DEFAULT_HWID" in ''|*[!A-Za-z0-9._-]*) DEFAULT_HWID=RouterOS-Solomon ;; esac
  [ "${#DEFAULT_HWID}" -le 64 ] || DEFAULT_HWID=RouterOS-Solomon
  probe_url=$(b64_decode "$XRAY_PROBE_URL_B64")
  case "$probe_url" in http://*|https://*) ;; *) XRAY_PROBE_URL_B64=aHR0cHM6Ly93d3cuZ3N0YXRpYy5jb20vZ2VuZXJhdGVfMjA0 ;; esac
  valid_number "$XRAY_PROBE_TIMEOUT_SECONDS" && [ "$XRAY_PROBE_TIMEOUT_SECONDS" -ge 1 ] && [ "$XRAY_PROBE_TIMEOUT_SECONDS" -le 30 ] || XRAY_PROBE_TIMEOUT_SECONDS=5
  case "$XRAY_PROBE_HTTP_METHOD" in GET|HEAD) ;; *) XRAY_PROBE_HTTP_METHOD=HEAD ;; esac
  case "$GEODATA_STORAGE" in memory|persistent) ;; *) GEODATA_STORAGE=memory ;; esac
  case "$FAILOVER_ENABLED" in 1) ;; *) FAILOVER_ENABLED=0 ;; esac
  valid_number "$FAILOVER_INTERVAL_SECONDS" && [ "$FAILOVER_INTERVAL_SECONDS" -ge 60 ] &&
    [ "$FAILOVER_INTERVAL_SECONDS" -le 86400 ] || FAILOVER_INTERVAL_SECONDS=300
  case "$DNS_OVERRIDE_ENABLED" in 1) ;; *) DNS_OVERRIDE_ENABLED=0 ;; esac
  case "$ROUTING_RULES_ENABLED" in 1) ;; *) ROUTING_RULES_ENABLED=0 ;; esac
  case "$EXTRA_OUTBOUNDS_ENABLED" in 1) ;; *) EXTRA_OUTBOUNDS_ENABLED=0 ;; esac
  case "$ROUTING_RULES_POSITION" in before|after) ;; *) ROUTING_RULES_POSITION=before ;; esac
  # Локальные входы из подписки по умолчанию вырезаются: перехват здесь свой,
  # а чужой socks на неизвестном порту — это открытый прокси на роутере.
  case "$INBOUND_STRIP_SOCKS" in 0) ;; *) INBOUND_STRIP_SOCKS=1 ;; esac
  case "$INBOUND_STRIP_HTTP" in 0) ;; *) INBOUND_STRIP_HTTP=1 ;; esac
  # В Xray `mixed` — алиас SocksServerConfig, поэтому пишем протокол `socks`.
  case "$LOCAL_SOCKS_ENABLED" in 1) ;; *) LOCAL_SOCKS_ENABLED=0 ;; esac
  case "$LOCAL_HTTP_ENABLED" in 1) ;; *) LOCAL_HTTP_ENABLED=0 ;; esac
  valid_number "$LOCAL_SOCKS_PORT" && [ "$LOCAL_SOCKS_PORT" -ge 1 ] && [ "$LOCAL_SOCKS_PORT" -le 65535 ] || LOCAL_SOCKS_PORT=1080
  valid_number "$LOCAL_HTTP_PORT" && [ "$LOCAL_HTTP_PORT" -ge 1 ] && [ "$LOCAL_HTTP_PORT" -le 65535 ] || LOCAL_HTTP_PORT=1081
  # Два входа на одном порту Xray не поднимет, а конфигурация упадёт уже после
  # сборки — проще не дать им совпасть здесь.
  [ "$LOCAL_HTTP_ENABLED" = 0 ] || [ "$LOCAL_SOCKS_ENABLED" = 0 ] ||
    [ "$LOCAL_HTTP_PORT" != "$LOCAL_SOCKS_PORT" ] || LOCAL_HTTP_ENABLED=0
  # DNS-вход включён и там, где ключа ещё нет: без него запросы к адресу
  # контейнера уходили в никуда, а это и есть то, что чинится.
  case "$DNS_INBOUND_ENABLED" in 0) ;; *) DNS_INBOUND_ENABLED=1 ;; esac
  valid_number "$DNS_INBOUND_PORT" && [ "$DNS_INBOUND_PORT" -ge 1 ] && [ "$DNS_INBOUND_PORT" -le 65535 ] || DNS_INBOUND_PORT=53
  case "$FAKEDNS_GUARD_ENABLED" in 0) ;; *) FAKEDNS_GUARD_ENABLED=1 ;; esac
  # destOverride своих входов: подмножество http, tls, quic через двоеточие —
  # запятую не пропустило бы восстановление из резервной копии.
  # Пустое значение допустимо (только fakedns, если он есть); отсутствие ключа
  # — прежнее умолчание. fakedns сюда не входит: он добавляется сам.
  case "$XRAY_SNIFFING_DEST" in
    none) ;;
    *) XRAY_SNIFFING_DEST=$(printf '%s' "${XRAY_SNIFFING_DEST:-http:tls:quic}" | tr ',:' '\n\n' |
         awk '$0 == "http" || $0 == "tls" || $0 == "quic" { if (!seen[$0]++) out = out (out == "" ? "" : ":") $0 }
              END { print (out == "" ? "none" : out) }') ;;
  esac
  case "$XRAY_SNIFFING_METADATA_ONLY" in 1) ;; *) XRAY_SNIFFING_METADATA_ONLY=0 ;; esac
  valid_number "$TUN_MTU" && [ "$TUN_MTU" -ge 576 ] && [ "$TUN_MTU" -le 9000 ] || TUN_MTU=1500
  valid_listen_address "$DNS_INBOUND_LISTEN" || DNS_INBOUND_LISTEN=0.0.0.0
  valid_listen_address "$LOCAL_SOCKS_LISTEN" || LOCAL_SOCKS_LISTEN=0.0.0.0
  valid_listen_address "$LOCAL_HTTP_LISTEN" || LOCAL_HTTP_LISTEN=0.0.0.0
  valid_theme "$UI_THEME" || UI_THEME=auto
  valid_accent "$UI_ACCENT" || UI_ACCENT=
}

write_state() {
  state_tmp=$RUNTIME_DIR/state.$$
  cat > "$state_tmp" <<EOF
STATE_VERSION=1
ACTIVE_PROFILE_ID=$ACTIVE_PROFILE_ID
RUN_ENABLED=$RUN_ENABLED
GLOBAL_HEADERS_B64=$GLOBAL_HEADERS_B64
LISTENER_MODE=$LISTENER_MODE
REDIR_PORT=$REDIR_PORT
TPROXY_PORT=$TPROXY_PORT
LOG_LEVEL=$LOG_LEVEL
XRAY_LOG_ERROR=$XRAY_LOG_ERROR
XRAY_LOG_ACCESS=$XRAY_LOG_ACCESS
XRAY_LOG_DNS=$XRAY_LOG_DNS
XRAY_LOG_MASK_ADDRESS=$XRAY_LOG_MASK_ADDRESS
NETWORK_DISABLE_IPV6=$NETWORK_DISABLE_IPV6
NETWORK_DISABLE_MULTICAST=$NETWORK_DISABLE_MULTICAST
NETWORK_QDISC=$NETWORK_QDISC
NETWORK_CT_ESTABLISHED=$NETWORK_CT_ESTABLISHED
NETWORK_CT_SYN_SENT=$NETWORK_CT_SYN_SENT
NETWORK_CT_SYN_RECV=$NETWORK_CT_SYN_RECV
NETWORK_CT_FIN_WAIT=$NETWORK_CT_FIN_WAIT
NETWORK_CT_CLOSE_WAIT=$NETWORK_CT_CLOSE_WAIT
NETWORK_CT_LAST_ACK=$NETWORK_CT_LAST_ACK
NETWORK_CT_TIME_WAIT=$NETWORK_CT_TIME_WAIT
NETWORK_CT_CLOSE=$NETWORK_CT_CLOSE
NETWORK_CT_UNACKNOWLEDGED=$NETWORK_CT_UNACKNOWLEDGED
NETWORK_CT_UDP_STREAM=$NETWORK_CT_UDP_STREAM
NETWORK_TCP_NOTSENT_LOWAT=$NETWORK_TCP_NOTSENT_LOWAT
NETWORK_TCP_SLOW_START_AFTER_IDLE=$NETWORK_TCP_SLOW_START_AFTER_IDLE
NETWORK_TCP_MTU_PROBING=$NETWORK_TCP_MTU_PROBING
NETWORK_TCP_FIN_TIMEOUT=$NETWORK_TCP_FIN_TIMEOUT
NETWORK_TCP_CONGESTION=$NETWORK_TCP_CONGESTION
NETWORK_TCP_BUFFER_MAX=$NETWORK_TCP_BUFFER_MAX
XRAY_SNIFFING_ENABLED=$XRAY_SNIFFING_ENABLED
XRAY_SNIFFING_ROUTE_ONLY=$XRAY_SNIFFING_ROUTE_ONLY
XRAY_PROBE_URL_B64=$XRAY_PROBE_URL_B64
XRAY_PROBE_TIMEOUT_SECONDS=$XRAY_PROBE_TIMEOUT_SECONDS
XRAY_PROBE_HTTP_METHOD=$XRAY_PROBE_HTTP_METHOD
GEODATA_STORAGE=$GEODATA_STORAGE
FAILOVER_ENABLED=$FAILOVER_ENABLED
FAILOVER_INTERVAL_SECONDS=$FAILOVER_INTERVAL_SECONDS
DNS_OVERRIDE_ENABLED=$DNS_OVERRIDE_ENABLED
DNS_OVERRIDE_B64=$DNS_OVERRIDE_B64
ROUTING_RULES_ENABLED=$ROUTING_RULES_ENABLED
ROUTING_RULES_POSITION=$ROUTING_RULES_POSITION
ROUTING_RULES_B64=$ROUTING_RULES_B64
EXTRA_OUTBOUNDS_ENABLED=$EXTRA_OUTBOUNDS_ENABLED
EXTRA_OUTBOUNDS_B64=$EXTRA_OUTBOUNDS_B64
INBOUND_STRIP_SOCKS=$INBOUND_STRIP_SOCKS
INBOUND_STRIP_HTTP=$INBOUND_STRIP_HTTP
LOCAL_SOCKS_ENABLED=$LOCAL_SOCKS_ENABLED
LOCAL_SOCKS_PORT=$LOCAL_SOCKS_PORT
LOCAL_SOCKS_USER_B64=$LOCAL_SOCKS_USER_B64
LOCAL_SOCKS_PASS_B64=$LOCAL_SOCKS_PASS_B64
LOCAL_HTTP_ENABLED=$LOCAL_HTTP_ENABLED
LOCAL_HTTP_PORT=$LOCAL_HTTP_PORT
LOCAL_HTTP_USER_B64=$LOCAL_HTTP_USER_B64
LOCAL_HTTP_PASS_B64=$LOCAL_HTTP_PASS_B64
UI_THEME=$UI_THEME
UI_ACCENT=$UI_ACCENT
XRAY_SNIFFING_INHERIT=${XRAY_SNIFFING_INHERIT:-1}
XRAY_SNIFFING_EXCLUDE_B64=${XRAY_SNIFFING_EXCLUDE_B64:-}
DEFAULT_HWID=${DEFAULT_HWID:-RouterOS-Solomon}
DNS_INBOUND_ENABLED=${DNS_INBOUND_ENABLED:-1}
DNS_INBOUND_PORT=${DNS_INBOUND_PORT:-53}
FAKEDNS_GUARD_ENABLED=${FAKEDNS_GUARD_ENABLED:-1}
XRAY_SNIFFING_DEST=${XRAY_SNIFFING_DEST:-http:tls:quic}
XRAY_SNIFFING_METADATA_ONLY=${XRAY_SNIFFING_METADATA_ONLY:-0}
XRAY_SNIFFING_EXCLUDE_IPS_B64=${XRAY_SNIFFING_EXCLUDE_IPS_B64:-}
TUN_MTU=${TUN_MTU:-1500}
DNS_INBOUND_LISTEN=${DNS_INBOUND_LISTEN:-0.0.0.0}
LOCAL_SOCKS_LISTEN=${LOCAL_SOCKS_LISTEN:-0.0.0.0}
LOCAL_HTTP_LISTEN=${LOCAL_HTTP_LISTEN:-0.0.0.0}
EOF
  atomic_replace "$state_tmp" "$STATE"
}

apply_kernel_settings() {
  network_reset_ipv4_forwarding=${1:-0}
  load_settings
  NETWORK_RESET_IPV4_FORWARDING="$network_reset_ipv4_forwarding" \
  NETWORK_DISABLE_IPV6="$NETWORK_DISABLE_IPV6" \
  NETWORK_DISABLE_MULTICAST="$NETWORK_DISABLE_MULTICAST" \
  NETWORK_QDISC="$NETWORK_QDISC" \
  NETWORK_CT_ESTABLISHED="$NETWORK_CT_ESTABLISHED" \
  NETWORK_CT_SYN_SENT="$NETWORK_CT_SYN_SENT" \
  NETWORK_CT_SYN_RECV="$NETWORK_CT_SYN_RECV" \
  NETWORK_CT_FIN_WAIT="$NETWORK_CT_FIN_WAIT" \
  NETWORK_CT_CLOSE_WAIT="$NETWORK_CT_CLOSE_WAIT" \
  NETWORK_CT_LAST_ACK="$NETWORK_CT_LAST_ACK" \
  NETWORK_CT_TIME_WAIT="$NETWORK_CT_TIME_WAIT" \
  NETWORK_CT_CLOSE="$NETWORK_CT_CLOSE" \
  NETWORK_CT_UNACKNOWLEDGED="$NETWORK_CT_UNACKNOWLEDGED" \
  NETWORK_CT_UDP_STREAM="$NETWORK_CT_UDP_STREAM" \
  NETWORK_TCP_NOTSENT_LOWAT="$NETWORK_TCP_NOTSENT_LOWAT" \
  NETWORK_TCP_SLOW_START_AFTER_IDLE="$NETWORK_TCP_SLOW_START_AFTER_IDLE" \
  NETWORK_TCP_MTU_PROBING="$NETWORK_TCP_MTU_PROBING" \
  NETWORK_TCP_FIN_TIMEOUT="$NETWORK_TCP_FIN_TIMEOUT" \
  NETWORK_TCP_CONGESTION="$NETWORK_TCP_CONGESTION" \
  NETWORK_TCP_BUFFER_MAX="$NETWORK_TCP_BUFFER_MAX" \
  NETWORK_INFO_FILE="$NETWORK_INFO_FILE" \
  NETWORK_SYSCTL_ORIGINAL_FILE="$NETWORK_SYSCTL_ORIGINAL_FILE" \
    /scripts/network-alpine.sh
}

# Проверка оверрайдов идёт тем же конвейером, что и рабочая сборка, но её
# прогресс не должен попадать в статус профиля: supervisor снимает перехват,
# пока по профилю числится работа.
build_status() { [ "${BUILD_QUIET:-0}" = 1 ] || set_status "$@"; }
build_event() { [ "${BUILD_QUIET:-0}" = 1 ] || event_log "$@"; }

build_xray_config() {
  build_id=$1
  discard_build_candidate
  BUILD_SELECTED_INDEX=
  BUILD_SELECTED_FINGERPRINT=
  BUILD_EMPTY=0
  BUILD_SUPERSEDED=0
  BUILD_UNCHANGED=0
  BUILD_ERROR=
  build_profile=$(profile_path "$build_id") || return 1
  build_source=${BUILD_SOURCE_OVERRIDE:-$(profile_source "$build_id")}
  load_requested_selection "$build_id" || return 1
  BUILD_REQUESTED_INDEX=$REQUESTED_INDEX
  BUILD_REQUESTED_FINGERPRINT=$REQUESTED_FINGERPRINT
  build_requested_pending=$REQUESTED_PENDING
  # Воркер заданий и воркер проверки оверрайдов — подшеллы PID 1, и $$ у них
  # общий. Без своей метки они собирали кандидата в одном каталоге, и проверка,
  # закончившись, удаляла его из-под рабочей сборки.
  build_tag=$$
  build_validation=$RUNTIME_DIR/$build_id.validation.log
  if [ "${BUILD_QUIET:-0}" = 1 ]; then
    build_tag=$$.check
    build_validation=$RUNTIME_DIR/$build_id.check-validation.log
  fi
  : > "$build_validation"
  [ -s "$build_source" ] || { BUILD_ERROR='Subscription has not been downloaded'; return 1; }
  if ! jq -e 'type == "array" and all(.[]; type == "object" and (.outbounds | type == "array" and length > 0))' "$build_source" >/dev/null 2>&1; then
    BUILD_ERROR='Subscription must be an array of Xray configurations'
    return 1
  fi
  build_count=$(jq -r 'length' "$build_source" 2>/dev/null || printf 0)
  valid_number "$build_count" || { BUILD_ERROR='Could not count subscription configurations'; return 1; }
  if [ "$build_count" -eq 0 ]; then
    BUILD_SELECTED_INDEX=0
    BUILD_SELECTED_FINGERPRINT=
    BUILD_EMPTY=1
    printf '%s\n' 'Subscription contains no configurations; active runtime will be cleared.' > "$build_validation"
    if [ "${BUILD_DEFER_INSTALL:-0}" != 1 ]; then
      install_build_candidates "$build_id"
      case $? in 0|2|3) ;; *) return 1 ;; esac
    fi
    BUILD_ERROR=
    return 0
  fi

  load_settings
  # Проверка оверрайдов собирает конфигурацию с ещё не сохранёнными значениями,
  # а load_settings выше вернул бы сохранённые.
  if [ "${BUILD_OVERRIDE_ACTIVE:-0}" = 1 ]; then
    DNS_OVERRIDE_ENABLED=${BUILD_OVERRIDE_DNS_ENABLED:-0}
    DNS_OVERRIDE_B64=${BUILD_OVERRIDE_DNS_B64:-}
    ROUTING_RULES_ENABLED=${BUILD_OVERRIDE_RULES_ENABLED:-0}
    ROUTING_RULES_POSITION=${BUILD_OVERRIDE_RULES_POSITION:-before}
    ROUTING_RULES_B64=${BUILD_OVERRIDE_RULES_B64:-}
    EXTRA_OUTBOUNDS_ENABLED=${BUILD_OVERRIDE_OUTBOUNDS_ENABLED:-0}
    EXTRA_OUTBOUNDS_B64=${BUILD_OVERRIDE_OUTBOUNDS_B64:-}
  fi
  if ! build_listener_mode=$(LISTENER_MODE="$LISTENER_MODE" REDIR_PORT="$REDIR_PORT" TPROXY_PORT="$TPROXY_PORT" /scripts/network.sh resolve 2>/dev/null); then
    BUILD_ERROR='Could not resolve RouterOS listener mode'
    return 1
  fi
  case "$build_listener_mode" in tproxy|redir-tproxy|redir-tun) ;; *) BUILD_ERROR='RouterOS listener mode is invalid'; return 1 ;; esac

  BUILD_CANDIDATE_DIR=$RUNTIME_DIR/$build_id.candidate.$build_tag
  build_metadata=$BUILD_CANDIDATE_DIR/.metadata
  if ! mkdir -p "$build_metadata"; then
    BUILD_ERROR='Could not create candidate configuration directory'
    discard_build_candidate
    return 1
  fi
  if ! jq -n \
       --arg mode "$build_listener_mode" \
       --argjson redir_port "$REDIR_PORT" \
       --argjson tproxy_port "$TPROXY_PORT" \
       '{mode:$mode,redir_port:$redir_port,tproxy_port:$tproxy_port}' > "$build_metadata/listener.json"; then
    BUILD_ERROR='Could not record RouterOS listener settings'
    discard_build_candidate
    return 1
  fi
  build_source_sha256=$(openssl dgst -sha256 "$build_source" 2>/dev/null | awk '{print $NF}')
  case "$build_source_sha256" in ''|*[!0-9a-f]*) BUILD_ERROR='Could not fingerprint subscription source'; discard_build_candidate; return 1 ;; esac
  [ "${#build_source_sha256}" -eq 64 ] || { BUILD_ERROR='Could not fingerprint subscription source'; discard_build_candidate; return 1; }
  printf '%s\n' "$build_source_sha256" > "$build_metadata/source.sha256" || {
    BUILD_ERROR='Could not store subscription fingerprint'
    discard_build_candidate
    return 1
  }
  build_cached_configs=$(profile_configs "$build_id" 2>/dev/null || true)
  build_cached_sha=
  [ -z "$build_cached_configs" ] || build_cached_sha=$(cat "${build_cached_configs%/configs.json}/source.sha256" 2>/dev/null || true)
  if [ "$build_cached_sha" = "$build_source_sha256" ] &&
     jq -e --argjson count "$build_count" 'type == "array" and length == $count and all(.[]; (.index | type == "number") and (.fingerprint | type == "string" and length == 64) and has("port"))' "$build_cached_configs" >/dev/null 2>&1; then
    if ! jq 'map(.selected = false)' "$build_cached_configs" > "$build_metadata/configs.unselected.json"; then
      BUILD_ERROR='Could not reuse subscription metadata'
      discard_build_candidate
      return 1
    fi
  else
    build_entries=$build_metadata/configs.entries.jsonl
    build_configs_raw=$build_metadata/configs.raw.jsonl
    if ! jq -c 'to_entries[] | {index:.key,config:.value}' "$build_source" > "$build_entries"; then
      BUILD_ERROR='Could not read subscription configurations'
      discard_build_candidate
      return 1
    fi
    : > "$build_configs_raw"
    while IFS= read -r build_entry; do
      if ! build_canonical=$(printf '%s' "$build_entry" | jq -cS '.config'); then
        BUILD_ERROR='Could not canonicalize a subscription configuration'
        discard_build_candidate
        return 1
      fi
      build_fingerprint=$(printf '%s' "$build_canonical" | openssl dgst -sha256 2>/dev/null | awk '{print $NF}')
      case "$build_fingerprint" in ''|*[!0-9a-f]*) BUILD_ERROR='Could not fingerprint a subscription configuration'; discard_build_candidate; return 1 ;; esac
      [ "${#build_fingerprint}" -eq 64 ] || { BUILD_ERROR='Could not fingerprint a subscription configuration'; discard_build_candidate; return 1; }
      if ! printf '%s' "$build_entry" | jq -c --arg fingerprint "$build_fingerprint" '
      def ascii_digit:
        . >= 48 and . <= 57;
      def numeric_text:
        type == "string" and length > 0 and (explode | all(.[]; ascii_digit));
      def endpoint_parts:
        if type != "string" then {}
        elif startswith("[") then
          (.[1:] | split("]:")) as $parts |
          if ($parts | length) == 2 and ($parts[0] | length) > 0 and
             (($parts[0] | contains("]")) | not) and ($parts[1] | numeric_text)
          then {bracket:$parts[0],endpoint_port:$parts[1]}
          else {} end
        else
          (split(":")) as $parts |
          if ($parts | length) == 2 and ($parts[0] | length) > 0 and ($parts[1] | numeric_text)
          then {plain:$parts[0],endpoint_port:$parts[1]}
          else {} end
        end;
      .index as $index |
      .config as $config |
      (($config.outbounds? // []) | if type == "array" then . else [] end |
        map(select(((.protocol? // "") | tostring | ascii_downcase) as $protocol |
          ($protocol != "freedom" and $protocol != "blackhole" and $protocol != "dns" and $protocol != "loopback"))) | .[0]) as $outbound |
      ([$config.remarks?, $config.name?, $config.meta.serverDescription?, $config.ps?, $outbound.tag?] |
        map(select(type == "string" and length > 0)) | .[0]) as $name |
      ([$config.meta.serverDescription?, $config.description?] |
        map(select(type == "string" and length > 0)) | .[0]) as $description |
      (($outbound.settings.peers[0].endpoint? // $outbound.settings.endpoint? // "") | tostring) as $endpoint |
      ($endpoint | endpoint_parts) as $endpoint_parts |
      ([$outbound.settings.vnext[0].address?, $outbound.settings.servers[0].address?,
        $outbound.settings.address?, $outbound.settings.server?, ($endpoint_parts.bracket // $endpoint_parts.plain),
        $outbound.streamSettings.realitySettings.serverName?,
        $outbound.streamSettings.tlsSettings.serverName?, $outbound.streamSettings.wsSettings.headers.Host?] |
        map(if type == "number" then tostring else . end | select(type == "string" and length > 0)) | .[0]) as $address |
      ([$outbound.settings.vnext[0].port?, $outbound.settings.servers[0].port?,
        $outbound.settings.port?, $outbound.settings.peers[0].port?, $endpoint_parts.endpoint_port?] |
        map(if type == "number" then . elif numeric_text then tonumber else empty end | select(. >= 1 and . <= 65535)) | .[0]) as $port |
      {index:$index,name:($name // ("\u041a\u043e\u043d\u0444\u0438\u0433\u0443\u0440\u0430\u0446\u0438\u044f " + (($index + 1) | tostring))),description:($description // ""),protocol:(($outbound.protocol? // "") | tostring),address:($address // ""),port:($port // 0),fingerprint:$fingerprint,selected:false}
      ' >> "$build_configs_raw"; then
        BUILD_ERROR='Could not describe a subscription configuration'
        discard_build_candidate
        return 1
      fi
    done < "$build_entries"
    if ! jq -s . "$build_configs_raw" > "$build_metadata/configs.unselected.json"; then
      BUILD_ERROR='Could not assemble subscription metadata'
      discard_build_candidate
      return 1
    fi
    rm -f "$build_entries" "$build_configs_raw"
  fi

  build_requested_index=$BUILD_REQUESTED_INDEX
  build_requested_fingerprint=$BUILD_REQUESTED_FINGERPRINT
  build_selected=0
  build_matched=
  if [ -n "$build_requested_fingerprint" ]; then
    build_matched=$(jq -r --arg fingerprint "$build_requested_fingerprint" '.[] | select(.fingerprint == $fingerprint) | .index' "$build_metadata/configs.unselected.json" | head -n1)
  fi
  # Выбранной только что конфигурации в новой версии подписки уже нет. Под её
  # номером теперь может стоять другой сервер, поэтому остаётся прежняя.
  if [ -z "$build_matched" ] && [ "$build_requested_pending" = 1 ]; then
    build_requested_index=$(state_get "$build_profile" SELECTED_INDEX 0)
    build_requested_fingerprint=$(state_get "$build_profile" SELECTED_FINGERPRINT)
    [ -z "$build_requested_fingerprint" ] ||
      build_matched=$(jq -r --arg fingerprint "$build_requested_fingerprint" '.[] | select(.fingerprint == $fingerprint) | .index' "$build_metadata/configs.unselected.json" | head -n1)
    build_event WARN "$build_id" 'the chosen configuration is no longer in the subscription; the previous choice is kept'
  fi
  if valid_number "$build_matched" && [ "$build_matched" -lt "$build_count" ]; then
    build_selected=$build_matched
  elif valid_number "$build_requested_index" && [ "$build_requested_index" -lt "$build_count" ]; then
    build_selected=$build_requested_index
  fi
  build_selected_fingerprint=$(jq -r --argjson selected "$build_selected" '.[] | select(.index == $selected) | .fingerprint' "$build_metadata/configs.unselected.json" | head -n1)
  if ! jq --argjson selected "$build_selected" 'map(.selected = (.index == $selected))' "$build_metadata/configs.unselected.json" > "$build_metadata/configs.json" ||
     ! jq --argjson selected "$build_selected" '.[$selected]' "$build_source" > "$BUILD_CANDIDATE_DIR/10-subscription.json"; then
    BUILD_ERROR='Could not select a subscription configuration'
    discard_build_candidate
    return 1
  fi
  rm -f "$build_metadata/configs.unselected.json"
  if [ "${BUILD_QUIET:-0}" != 1 ] && [ -z "${BUILD_SOURCE_OVERRIDE:-}" ] &&
     ! profile_runtime_dir "$build_id" >/dev/null 2>&1; then
    build_attempt_dir=$(profile_attempt_dir "$build_id")
    mkdir -p "$build_attempt_dir" &&
      cp "$build_metadata/configs.json" "$build_metadata/source.sha256" "$build_attempt_dir/" ||
      rm -rf "$build_attempt_dir"
  fi

  # Входы контейнер ставит свои, но настройки sniffing у них по умолчанию те,
  # что автор подписки задал своим: destOverride, исключения доменов, routeOnly.
  # Снимаем их до вырезания. Сначала смотрим перехватывающие входы, затем
  # локальные; из равных берётся тот, где sniffing включён.
  build_source_sniffing=null
  build_source_sniffing_from=
  if [ "$XRAY_SNIFFING_INHERIT" = 1 ]; then
    build_sniffing_found=$(jq -c '
        def kind: ((.protocol? // "") | tostring | ascii_downcase);
        def rank: kind | if . == "dokodemo-door" or . == "tunnel" or . == "tun" then 0
                         elif . == "socks" or . == "mixed" then 1
                         elif . == "http" then 2 else 3 end;
        [(.inbounds // [])[]? | select(type == "object" and (.sniffing | type) == "object")] |
        map({rank: (rank + (if .sniffing.enabled == true then 0 else 10 end)),
             from: ((((.tag? // "") | tostring) | if length > 0 then . else "(untagged)" end) + "/" + kind),
             sniffing: .sniffing}) |
        sort_by(.rank) | .[0] // empty
      ' "$BUILD_CANDIDATE_DIR/10-subscription.json" 2>/dev/null) || build_sniffing_found=
    if [ -n "$build_sniffing_found" ]; then
      build_source_sniffing=$(printf '%s' "$build_sniffing_found" | jq -c '.sniffing' 2>/dev/null) || build_source_sniffing=null
      [ -n "$build_source_sniffing" ] || build_source_sniffing=null
      build_source_sniffing_from=$(printf '%s' "$build_sniffing_found" | jq -r '.from' 2>/dev/null | tr -d '\r\n' | head -c 160)
    fi
  fi

  # dokodemo-door и tun из подписки вырезаются всегда, socks/mixed и http — по
  # флажкам.
  build_stripped_inbounds=$(jq -r \
       --argjson strip_socks "$INBOUND_STRIP_SOCKS" \
       --argjson strip_http "$INBOUND_STRIP_HTTP" '
       def kind: ((.protocol? // "") | tostring | ascii_downcase);
       [.inbounds[]? |
         select((kind | . == "dokodemo-door" or . == "tunnel" or . == "tun") or
                ($strip_socks == 1 and (kind | . == "socks" or . == "mixed")) or
                ($strip_http == 1 and kind == "http")) |
         ((.tag? // "") | tostring) as $tag |
         (if ($tag | length) > 0 then $tag else "(untagged)" end) + "/" + kind]
       | join(", ")
     ' "$BUILD_CANDIDATE_DIR/10-subscription.json" 2>/dev/null) || build_stripped_inbounds=
  if [ -n "$build_stripped_inbounds" ]; then
    build_stripped_tmp=$BUILD_CANDIDATE_DIR/10-subscription.stripped.json
    if ! jq --argjson strip_socks "$INBOUND_STRIP_SOCKS" --argjson strip_http "$INBOUND_STRIP_HTTP" '
         def kind: ((.protocol? // "") | tostring | ascii_downcase);
         .inbounds = [.inbounds[]? |
           select(((kind | . == "dokodemo-door" or . == "tunnel" or . == "tun") or
                   ($strip_socks == 1 and (kind | . == "socks" or . == "mixed")) or
                   ($strip_http == 1 and kind == "http")) | not)]
       ' "$BUILD_CANDIDATE_DIR/10-subscription.json" > "$build_stripped_tmp" ||
       ! mv "$build_stripped_tmp" "$BUILD_CANDIDATE_DIR/10-subscription.json"; then
      rm -f "$build_stripped_tmp"
      BUILD_ERROR='Could not remove source inbounds'
      discard_build_candidate
      return 1
    fi
    build_event INFO "$build_id" "removed source inbounds: $build_stripped_inbounds"
  fi

  # Замена секции целиком, а не слияние: dns.servers — массив. Подстановка в
  # фрагмент подписки, чтобы ссылки на geosite: из оверрайда учитывались ниже.
  if [ "$DNS_OVERRIDE_ENABLED" = 1 ]; then
    build_dns_override=$RUNTIME_DIR/$build_id.dns-override.$build_tag.json
    b64_decode "$DNS_OVERRIDE_B64" > "$build_dns_override"
    if ! jq -e 'type == "object"' "$build_dns_override" >/dev/null 2>&1; then
      rm -f "$build_dns_override"
      BUILD_ERROR='DNS override must be a JSON object'
      discard_build_candidate
      return 1
    fi
    build_dns_tmp=$RUNTIME_DIR/$build_id.dns-merged.$build_tag.json
    if ! jq --slurpfile override "$build_dns_override" '.dns = $override[0]' \
         "$BUILD_CANDIDATE_DIR/10-subscription.json" > "$build_dns_tmp" ||
       ! mv "$build_dns_tmp" "$BUILD_CANDIDATE_DIR/10-subscription.json"; then
      rm -f "$build_dns_override" "$build_dns_tmp"
      BUILD_ERROR='Could not apply the DNS override'
      discard_build_candidate
      return 1
    fi
    rm -f "$build_dns_override"
    build_event INFO "$build_id" 'DNS section replaced by the container override'
  fi

  # Свои правила маршрутизации вставляются в массив подписки. Отдельным файлом
  # confdir их не добавить: Config.Override заменяет секцию routing целиком.
  if [ "$ROUTING_RULES_ENABLED" = 1 ]; then
    build_rules=$RUNTIME_DIR/$build_id.rules.$build_tag.json
    b64_decode "$ROUTING_RULES_B64" > "$build_rules"
    if ! jq -e 'type == "array" and all(.[]; type == "object")' "$build_rules" >/dev/null 2>&1; then
      rm -f "$build_rules"
      BUILD_ERROR='Routing rules must be a JSON array of objects'
      discard_build_candidate
      return 1
    fi
    build_rules_tmp=$RUNTIME_DIR/$build_id.rules-merged.$build_tag.json
    if ! jq --slurpfile rules "$build_rules" --arg position "$ROUTING_RULES_POSITION" '
         .routing = ((.routing // {}) |
           .rules = (if $position == "after"
                     then ((.rules // []) + $rules[0])
                     else ($rules[0] + (.rules // [])) end))
       ' "$BUILD_CANDIDATE_DIR/10-subscription.json" > "$build_rules_tmp" ||
       ! mv "$build_rules_tmp" "$BUILD_CANDIDATE_DIR/10-subscription.json"; then
      rm -f "$build_rules" "$build_rules_tmp"
      BUILD_ERROR='Could not add the routing rules'
      discard_build_candidate
      return 1
    fi
    rm -f "$build_rules"
    build_event INFO "$build_id" "container routing rules added at the $ROUTING_RULES_POSITION of the list"
  fi

  if [ "$EXTRA_OUTBOUNDS_ENABLED" = 1 ]; then
    build_outbounds=$RUNTIME_DIR/$build_id.outbounds.$build_tag.json
    b64_decode "$EXTRA_OUTBOUNDS_B64" > "$build_outbounds"
    if ! jq -e 'type == "array" and all(.[]; type == "object" and has("protocol") and (.tag | type) == "string")'          "$build_outbounds" >/dev/null 2>&1; then
      rm -f "$build_outbounds"
      BUILD_ERROR='Extra outbounds must be a JSON array of objects, each with a protocol and a tag'
      discard_build_candidate
      return 1
    fi
    # Теги должны быть свои: одноимённый outbound подписки был бы перекрыт
    # молча, а правила маршрутизации поехали бы не туда.
    build_outbound_clash=$(jq -r --slurpfile extra "$build_outbounds" '
        [(.outbounds // [])[].tag] as $existing |
        [$extra[0][].tag | select(. as $tag | $existing | index($tag))] | first // empty
      ' "$BUILD_CANDIDATE_DIR/10-subscription.json" 2>/dev/null || true)
    if [ -n "$build_outbound_clash" ]; then
      rm -f "$build_outbounds"
      BUILD_ERROR="The subscription already has an outbound tagged $build_outbound_clash"
      discard_build_candidate
      return 1
    fi
    build_outbounds_tmp=$RUNTIME_DIR/$build_id.outbounds-merged.$build_tag.json
    # В конец: Xray без routing отправляет трафик в первый outbound, и вставка
    # своего в начало забрала бы себе всё.
    if ! jq --slurpfile extra "$build_outbounds" '.outbounds = ((.outbounds // []) + $extra[0])'          "$BUILD_CANDIDATE_DIR/10-subscription.json" > "$build_outbounds_tmp" ||
       ! mv "$build_outbounds_tmp" "$BUILD_CANDIDATE_DIR/10-subscription.json"; then
      rm -f "$build_outbounds" "$build_outbounds_tmp"
      BUILD_ERROR='Could not add the extra outbounds'
      discard_build_candidate
      return 1
    fi
    build_event INFO "$build_id" "container outbounds added: $(jq -r '[.[].tag] | join(", ")' "$build_outbounds" 2>/dev/null)"
    rm -f "$build_outbounds"
  fi

  # Ядро с v26.12.22 не принимает settings.vnext и settings.servers и не читает
  # mux рядом с settings. Подписки и сохранённые в панели outbound'ы бывают и
  # такими, поэтому переводятся здесь, после слияния (scripts/outbounds.jq).
  build_outbounds_tmp=$RUNTIME_DIR/$build_id.outbounds-current.$build_tag.json
  if ! jq -f /scripts/outbounds.jq "$BUILD_CANDIDATE_DIR/10-subscription.json" > "$build_outbounds_tmp"; then
    rm -f "$build_outbounds_tmp"
    BUILD_ERROR='Could not convert outbounds to the current core format'
    discard_build_candidate
    return 1
  fi
  build_converted=$(jq -r --slurpfile before "$BUILD_CANDIDATE_DIR/10-subscription.json" '
      [(.outbounds // []), ($before[0].outbounds // [])] | transpose |
      map(select(.[0] != .[1] and (.[0].settings != .[1].settings)) | .[0].tag // "(untagged)" | tostring) | join(", ")
    ' "$build_outbounds_tmp" 2>/dev/null | tr -d '\r\n' | head -c 400) || build_converted=
  if ! mv "$build_outbounds_tmp" "$BUILD_CANDIDATE_DIR/10-subscription.json"; then
    rm -f "$build_outbounds_tmp"
    BUILD_ERROR='Could not convert outbounds to the current core format'
    discard_build_candidate
    return 1
  fi
  [ -z "$build_converted" ] || build_event INFO "$build_id" "outbounds converted from the old format (vnext, servers, mux) the core no longer reads: $build_converted"

  # Пулы fakedns, которые конфигурация реально использует. Раздел fakedns —
  # объект или массив пулов; без него fakedns включает и сервер "fakedns" в
  # dns.servers, и тогда ядро само заводит пулы по умолчанию с учётом
  # queryStrategy (infra/conf/fakedns.go). Пустой массив — fakedns нет.
  build_fakedns_pools=$(jq -c '
      def pools_of: (if type == "array" then . elif type == "object" then [.] else [] end) |
        map(.ipPool? | select(type == "string" and length > 0));
      (.fakedns? // .fakeDns?) as $section |
      if $section != null then ($section | pools_of)
      elif any((.dns.servers? // [])[]?;
               (if type == "object" then .address? else . end) |
               type == "string" and ascii_downcase == "fakedns") then
        ((.dns.queryStrategy? // "") | tostring | ascii_downcase) as $strategy |
        if (["useip4","useipv4","use_ip4","use_ipv4","use_ip_v4","use-ip4","use-ipv4","use-ip-v4"] | index($strategy)) != null then ["198.18.0.0/15"]
        elif (["useip6","useipv6","use_ip6","use_ipv6","use_ip_v6","use-ip6","use-ipv6","use-ip-v6"] | index($strategy)) != null then ["2001:2::/48"]
        else ["198.18.0.0/15","2001:2::/48"] end
      else [] end
    ' "$BUILD_CANDIDATE_DIR/10-subscription.json" 2>/dev/null) || build_fakedns_pools='[]'
  [ -n "$build_fakedns_pools" ] || build_fakedns_pools='[]'

  # Защита от петли через fakedns. Фейковый адрес, который ядро не сопоставило
  # с доменом (кэш пула вытеснен, перезапуск ядра), иначе ушёл бы в proxy как
  # обычный IP. Сопоставленный сюда не попадает: sniffing fakedns подменяет
  # назначение на домен даже при routeOnly (app/dispatcher/default.go). Своё
  # правило ставится первым всегда: правило подписки на тот же пул может
  # касаться одного протокола, иметь условия или стоять после правила на proxy.
  if [ "$FAKEDNS_GUARD_ENABLED" = 1 ] && [ "$build_fakedns_pools" != '[]' ]; then
    build_guard_plan=$(jq -c '
        [(.outbounds // [])[]? | select(type == "object" and
           ((.protocol? // "") | tostring | ascii_downcase) == "blackhole" and
           (.tag? | type) == "string" and (.tag | length) > 0) | .tag] as $blocks |
        {block: ($blocks[0] // null)}
      ' "$BUILD_CANDIDATE_DIR/10-subscription.json" 2>/dev/null) || build_guard_plan=
    if [ -n "$build_guard_plan" ]; then
      build_guard_block=$(printf '%s' "$build_guard_plan" | jq -r '.block // empty')
      build_guard_own=0
      if [ -z "$build_guard_block" ]; then
        if jq -e 'any((.outbounds // [])[]?; .tag? == "xray-remnasub-block")' \
             "$BUILD_CANDIDATE_DIR/10-subscription.json" >/dev/null 2>&1; then
          BUILD_ERROR='Outbound tag xray-remnasub-block is reserved for the container fakedns guard'
          discard_build_candidate
          return 1
        fi
        build_guard_block=xray-remnasub-block
        build_guard_own=1
      fi
      build_guard_tmp=$RUNTIME_DIR/$build_id.fakedns-guard.$build_tag.json
      if ! jq --arg block "$build_guard_block" --argjson own "$build_guard_own" --argjson pools "$build_fakedns_pools" '
           (if $own == 1 then .outbounds = ((.outbounds // []) + [{tag:$block,protocol:"blackhole"}]) else . end) |
           .routing = ((.routing // {}) |
             .rules = ([{ip:$pools,network:"tcp,udp",outboundTag:$block}] + (.rules // [])))
         ' "$BUILD_CANDIDATE_DIR/10-subscription.json" > "$build_guard_tmp" ||
         ! mv "$build_guard_tmp" "$BUILD_CANDIDATE_DIR/10-subscription.json"; then
        rm -f "$build_guard_tmp"
        BUILD_ERROR='Could not add the fakedns guard rule'
        discard_build_candidate
        return 1
      fi
      build_event INFO "$build_id" "fakedns pools $(printf '%s' "$build_fakedns_pools" | jq -r 'join(", ")') routed to $build_guard_block: an unmapped fake address must not reach a proxy"
    fi
  fi

  # DNS-вход контейнера. Входы подписки вырезаются вместе с её dns-in, а
  # пакеты на адрес контейнера перехват пропускает к локальным сокетам: без
  # своего слушателя запросы клиентов на :53 уходили в никуда. Запросы уходят в
  # dns-outbound подписки: его rules, dialerProxy и адрес задал автор, и
  # контейнер их не переписывает. Свой outbound добавляется, только если в
  # подписке такого нет; без rules ядро отдаёт A/AAAA встроенному DNS, а на
  # остальные типы отвечает пустым.
  if [ "$DNS_INBOUND_ENABLED" = 1 ]; then
    build_dns_outbound=$(jq -r '
        [(.outbounds // [])[]? |
         select(type == "object" and ((.protocol? // "") | tostring | ascii_downcase) == "dns" and
                (.tag? | type) == "string" and (.tag | length) > 0) | .tag] | first // empty
      ' "$BUILD_CANDIDATE_DIR/10-subscription.json" 2>/dev/null | tr -d '\r\n' | head -c 256) || build_dns_outbound=
    build_dns_own=0
    if [ -z "$build_dns_outbound" ]; then
      if jq -e 'any((.outbounds // [])[]?; .tag? == "xray-remnasub-dns")' \
           "$BUILD_CANDIDATE_DIR/10-subscription.json" >/dev/null 2>&1; then
        BUILD_ERROR='Outbound tag xray-remnasub-dns is reserved for the container DNS inbound'
        discard_build_candidate
        return 1
      fi
      build_dns_outbound=xray-remnasub-dns
      build_dns_own=1
    fi
    build_dns_inbound_tmp=$RUNTIME_DIR/$build_id.dns-inbound.$build_tag.json
    if ! jq --arg outbound "$build_dns_outbound" --argjson own "$build_dns_own" '
         (if $own == 1 then .outbounds = ((.outbounds // []) + [{tag:$outbound,protocol:"dns"}]) else . end) |
         .routing = ((.routing // {}) |
           .rules = ([{inboundTag:["xray-remnasub-dns"],outboundTag:$outbound}] + (.rules // [])))
       ' "$BUILD_CANDIDATE_DIR/10-subscription.json" > "$build_dns_inbound_tmp" ||
       ! mv "$build_dns_inbound_tmp" "$BUILD_CANDIDATE_DIR/10-subscription.json"; then
      rm -f "$build_dns_inbound_tmp"
      BUILD_ERROR='Could not add the container DNS inbound'
      discard_build_candidate
      return 1
    fi
    if [ "$build_dns_own" = 1 ]; then
      build_event INFO "$build_id" "DNS inbound on port $DNS_INBOUND_PORT routed to the container dns outbound; the subscription has none"
    else
      build_event INFO "$build_id" "DNS inbound on port $DNS_INBOUND_PORT routed to subscription outbound $build_dns_outbound"
      # Частая ошибка в подписках: "domains" вместо "domain". Ядро неизвестный
      # ключ молча пропускает, правило остаётся без условия и срабатывает на
      # любой запрос (proxy/dns/dns.go, DNSRule.Apply).
      build_dns_bad_rules=$(jq -r --arg tag "$build_dns_outbound" '
          [(.outbounds // [])[]? | select(.tag? == $tag)][0] |
          [(.settings.rules? // []) | if type == "array" then .[] else empty end |
           select(type == "object" and has("domains") and (has("domain") | not)) |
           ((.action? // "?") | tostring)] | join(", ")
        ' "$BUILD_CANDIDATE_DIR/10-subscription.json" 2>/dev/null || true)
      if [ -n "$build_dns_bad_rules" ]; then
        build_event WARN "$build_id" "outbound $build_dns_outbound has rules with \"domains\" (actions: $build_dns_bad_rules); the core reads \"domain\", so such a rule has no domain condition and applies to every query"
      fi
      # dokodemo без address отдаёт запрос с назначением 127.0.0.1:<порт>.
      # Пересылка по назначению (action direct, у старых подписок nonIPQuery
      # skip) без dialerProxy и без своего адреса вернула бы его в этот же вход.
      if jq -e --arg tag "$build_dns_outbound" '
           [(.outbounds // [])[]? | select(.tag? == $tag)][0] |
           ((.settings.rules? // []) | if type == "array" then . else [] end |
              any(.[]; ((.action? // "") | tostring | ascii_downcase) == "direct")) as $direct |
           (((.settings.nonIPQuery? // "") | tostring | ascii_downcase) == "skip") as $skip |
           ((.settings.address? // .settings.rewriteAddress? // "") | tostring | length > 0) as $rewrite |
           (((.proxySettings.tag? // "") | tostring | length > 0) or
            ((.streamSettings.sockopt.dialerProxy? // "") | tostring | length > 0)) as $proxied |
           ($direct or $skip) and ($rewrite | not) and ($proxied | not)
         ' "$BUILD_CANDIDATE_DIR/10-subscription.json" >/dev/null 2>&1; then
        build_event WARN "$build_id" "outbound $build_dns_outbound forwards some queries to their destination without dialerProxy or its own address; for the DNS inbound that is 127.0.0.1:$DNS_INBOUND_PORT, the inbound itself"
      fi
    fi
  fi

  if ! build_inbound_conflict=$(jq -r \
       --arg listener_mode "$build_listener_mode" \
       --argjson redir_port "$REDIR_PORT" \
       --argjson tproxy_port "$TPROXY_PORT" \
       --argjson dns_enabled "$DNS_INBOUND_ENABLED" \
       --argjson dns_port "$DNS_INBOUND_PORT" \
       --argjson socks_enabled "$LOCAL_SOCKS_ENABLED" \
       --argjson socks_port "$LOCAL_SOCKS_PORT" \
       --argjson http_enabled "$LOCAL_HTTP_ENABLED" \
       --argjson http_port "$LOCAL_HTTP_PORT" '
       def ascii_space:
         . == 9 or . == 10 or . == 11 or . == 12 or . == 13 or . == 32;
       def ascii_digit:
         . >= 48 and . <= 57;
       def numeric_text:
         type == "string" and length > 0 and (explode | all(.[]; ascii_digit));
       def trim_left_space:
         if length > 0 and (.[0] | ascii_space) then .[1:] | trim_left_space else . end;
       def trim_space:
         explode | trim_left_space | reverse | trim_left_space | reverse | implode;
       def remove_space:
         explode | map(select((ascii_space) | not)) | implode;
       def clean_text:
         (. // "" | tostring | explode |
          map(if . == 9 or . == 10 or . == 13 then 32 else . end) |
          implode | .[0:128]);
       def resolved_port($config; $value):
         ($value | tostring | trim_space) as $raw |
         if ($raw | startswith("env:")) then
           (($config.env? // {})[($raw[4:])] // env[($raw[4:])] // "" | tostring | trim_space)
         else $raw end;
       def uses_port($config; $inbound; $port):
         ($inbound.port? // "") as $configured |
         (if ($configured | type) == "number" then [($configured | floor | tostring)]
          elif ($configured | type) == "string" then ($configured | split(",") | map(resolved_port($config; .)))
          else [] end) |
         any(.[];
           (remove_space | split("-")) as $range |
           if ($range | length) == 1 and ($range[0] | numeric_text) then
             ($range[0] | tonumber) == $port
           elif ($range | length) == 2 and all($range[]; numeric_text) then
             (($range[0] | tonumber) <= $port and $port <= ($range[1] | tonumber))
           else false end);
       def uses_ip_listener($inbound):
         (($inbound.listen? // "") | if type == "string" then . else "" end) as $listen |
         ((($listen | startswith("/")) or ($listen | startswith("@"))) | not);
       # Вход подписки на loopback с локальным входом контейнера уживается.
       def loopback_listener($inbound):
         (($inbound.listen? // "") | if type == "string" then ascii_downcase else "" end) as $listen |
         ($listen | startswith("127.")) or $listen == "::1" or $listen == "[::1]" or $listen == "localhost";
       def configured_networks($inbound):
         (($inbound.protocol? // "") | tostring | ascii_downcase) as $protocol |
         if $protocol == "tun" then []
         elif $protocol == "wireguard" then ["udp"]
         elif $protocol == "dokodemo-door" or $protocol == "tunnel" or $protocol == "shadowsocks" then
           ($inbound.settings.network? // $inbound.settings.allowedNetwork? // "tcp") |
           (if type == "array" then . else tostring | split(",") end) |
           map(tostring | ascii_downcase | remove_space | select(. == "tcp" or . == "udp"))
         else ["tcp"] end |
         map(if . == "tcp" then
           (($inbound.streamSettings.network? // "tcp") | tostring | ascii_downcase) as $transport |
           if $transport == "mkcp" or $transport == "kcp" or $transport == "quic" or $transport == "hysteria" then "udp" else "tcp" end
         else . end) |
         unique;
       def managed_listeners($mode; $redir; $tproxy):
         [{name:"web UI",network:"tcp",port:80}] +
         (if $socks_enabled == 1 then [{name:"SOCKS",network:"tcp",port:$socks_port,local:true},{name:"SOCKS",network:"udp",port:$socks_port,local:true}] else [] end) +
         (if $http_enabled == 1 then [{name:"HTTP",network:"tcp",port:$http_port,local:true}] else [] end) +
         (if $dns_enabled == 1 then [{name:"DNS",network:"tcp",port:$dns_port},{name:"DNS",network:"udp",port:$dns_port}] else [] end) +
         if $mode == "tproxy" then [
           {name:"TPROXY",network:"tcp",port:$tproxy},
           {name:"TPROXY",network:"udp",port:$tproxy}
         ] elif $mode == "redir-tproxy" then [
           {name:"REDIR",network:"tcp",port:$redir},
           {name:"TPROXY",network:"udp",port:$tproxy}
         ] else [
           {name:"REDIR",network:"tcp",port:$redir}
         ] end;
       . as $config |
       ((.inbounds? // []) | if type == "array" then . else [] end) as $inbounds |
       ([managed_listeners($listener_mode; $redir_port; $tproxy_port)[] as $managed |
         $inbounds[] as $inbound |
         select(uses_ip_listener($inbound)) |
         select(($managed.local? // false | not) or (loopback_listener($inbound) | not)) |
         select((configured_networks($inbound) | index($managed.network)) != null) |
         select(uses_port($config; $inbound; $managed.port)) |
         {type:"listener",tag:($inbound.tag? | clean_text),protocol:($inbound.protocol? | clean_text),managed:$managed}] +
        [select($listener_mode == "redir-tun") |
         $inbounds[] as $inbound |
         select((($inbound.protocol? // "") | tostring | ascii_downcase) == "tun" and $inbound.settings.name? == "Xray") |
         {type:"tun",tag:($inbound.tag? | clean_text),protocol:"tun"}]) as $conflicts |
       if ($conflicts | length) == 0 then empty
       else $conflicts[0] |
         (.tag | if length == 0 then "(untagged)" else . end) as $tag |
         if .type == "tun" then
           "Source inbound " + $tag + " (tun) conflicts with container TUN interface Xray"
         else
           "Source inbound " + $tag + " (" + (.protocol | if length == 0 then "unknown" else . end) + ") conflicts with container " +
           .managed.name + " listener " + (.managed.network | ascii_upcase) + "/" + (.managed.port | tostring)
         end
       end
     ' "$BUILD_CANDIDATE_DIR/10-subscription.json" 2>/dev/null); then
    BUILD_ERROR='Could not inspect source inbound listeners'
    discard_build_candidate
    return 1
  fi
  if [ -n "$build_inbound_conflict" ]; then
    BUILD_ERROR=$build_inbound_conflict
    discard_build_candidate
    return 1
  fi

  if ! build_reserved_inbound_tag=$(jq -r '
       ["xray-remnasub-socks", "xray-remnasub-http", "xray-remnasub-tcp", "xray-remnasub-udp", "xray-remnasub-tproxy", "xray-remnasub-tun", "xray-remnasub-dns"] as $reserved |
       ([.inbounds[]?.tag? |
         select(type == "string") |
         . as $tag |
         select(($reserved | index($tag)) != null)][0] // empty)
     ' "$BUILD_CANDIDATE_DIR/10-subscription.json" 2>/dev/null); then
    BUILD_ERROR='Could not inspect source inbound tags'
    discard_build_candidate
    return 1
  fi
  if [ -n "$build_reserved_inbound_tag" ]; then
    BUILD_ERROR="Source inbound tag $build_reserved_inbound_tag is reserved for container-managed listeners"
    discard_build_candidate
    return 1
  fi

  # Входы контейнера собираются до geodata: исключения sniffing могут ссылаться
  # на geosite и geoip, и такие ссылки тоже требуют геобаз.
  [ "$XRAY_SNIFFING_ENABLED" = 1 ] && build_sniffing=true || build_sniffing=false
  [ "$XRAY_SNIFFING_ROUTE_ONLY" = 1 ] && build_route_only=true || build_route_only=false
  [ "$build_fakedns_pools" != '[]' ] && build_fakedns=true || build_fakedns=false
  # Sniffing своих входов: унаследованный или свой, со своими исключениями.
  # Списки уже очищены от пробелов при сохранении: регулярных выражений в jq
  # сборки для armv5 нет.
  build_sniffing_err=$build_metadata/sniffing.err
  if ! build_sniffing_plan=$(jq -n -c \
       --argjson sniffing_enabled "$build_sniffing" \
       --argjson route_only "$build_route_only" \
       --argjson inherited "$build_source_sniffing" \
       --argjson pools "$build_fakedns_pools" \
       --arg excluded "$(b64_decode "$XRAY_SNIFFING_EXCLUDE_B64")" \
       --arg excluded_ips "$(b64_decode "$XRAY_SNIFFING_EXCLUDE_IPS_B64")" \
       --arg dest "$XRAY_SNIFFING_DEST" \
       --argjson metadata_only "$XRAY_SNIFFING_METADATA_ONLY" '
       ($excluded | split("\n") | map(select(length > 0))) as $own_excluded |
       ($excluded_ips | split("\n") | map(select(length > 0))) as $own_excluded_ips |
       (if $dest == "none" then [] else ($dest | split(":")) end) as $own_dest |
       ($pools | length > 0) as $fakedns |
       # StringList в Xray — массив или одна строка.
       def string_list: if . == null then [] elif type == "array" then . else [.] end;
       # Адрес в биты без pow и регулярных выражений; null, если не разобрался.
       def bits($n; $width):
         reduce range(0; $width) as $i ({n: $n, out: []}; .out = [.n % 2] + .out | .n = ((.n - (.n % 2)) / 2)) | .out;
       def digits: length > 0 and (explode | all(.[]; . >= 48 and . <= 57));
       def hexval:
         explode | map(if . >= 48 and . <= 57 then . - 48 elif . >= 97 and . <= 102 then . - 87
                       elif . >= 65 and . <= 70 then . - 55 else -100000 end) |
         reduce .[] as $d (0; . * 16 + $d);
       def ip4_bits:
         split(".") as $p |
         if ($p | length) == 4 and all($p[]; digits and length <= 3) then
           ($p | map(tonumber)) as $n | if all($n[]; . <= 255) then [$n[] | bits(.; 8)[]] else null end
         else null end;
       def ip6_groups: if . == "" then [] else split(":") end;
       def ip6_bits:
         split("::") as $halves |
         if ($halves | length) > 2 then null else
           ($halves[0] | ip6_groups) as $left |
           (if ($halves | length) == 2 then ($halves[1] | ip6_groups) else [] end) as $right |
           (if ($halves | length) == 2 then 8 - ($left | length) - ($right | length) else 0 end) as $fill |
           ($left + [range(0; $fill) | "0"] + $right) as $groups |
           if $fill < 0 or ($groups | length) != 8 or any($groups[]; length == 0 or length > 4) then null
           else ($groups | map(hexval)) as $n |
             if any($n[]; . < 0 or . > 65535) then null else [$n[] | bits(.; 16)[]] end end
         end;
       def cidr:
         split("/") as $p |
         if ($p | length) > 2 then null else
           ($p[0] | if contains(":") then ip6_bits else ip4_bits end) as $b |
           if $b == null then null else
             (if ($p | length) == 2 then ($p[1] | if digits and length <= 3 then tonumber else -1 end)
              else ($b | length) end) as $len |
             if $len < 0 or $len > ($b | length) then null else {bits: $b, len: $len} end
           end
         end;
       # Привязка "as" — только в начале выражения или в скобках: jq 1.8
       # связывает её с бинарными операторами слева иначе, чем 1.7, и
       # "a and (b | min) as $m | ..." отдавал бы в $m результат всего and.
       def overlaps($y):
         . as $x |
         $x != null and $y != null and ($x.bits | length) == ($y.bits | length) and
         (([$x.len, $y.len] | min) as $m | $x.bits[0:$m] == $y.bits[0:$m]);
       def with_exclusions:
         (if ($own_excluded | length) > 0 then .domainsExcluded = ((.domainsExcluded | string_list) + $own_excluded | unique) else . end) |
         (if ($own_excluded_ips | length) > 0 then .ipsExcluded = ((.ipsExcluded | string_list) + $own_excluded_ips | unique) else . end);
       def origin: if (. as $entry | $own_excluded_ips | index($entry)) != null then "container settings" else "subscription" end;
       (if ($inherited | type) == "object" then ($inherited | with_exclusions)
        else {enabled:$sniffing_enabled,
              destOverride:($own_dest + (if $fakedns then ["fakedns"] else [] end)),
              metadataOnly:($metadata_only == 1),
              routeOnly:$route_only} | with_exclusions end) as $sniffing |
       ($sniffing.ipsExcluded | string_list) as $ips |
       # Адрес из ipsExcluded ядро не сниффит вовсе, и fakedns не вернёт ему
       # домен (app/dispatcher/default.go, shouldOverride). Сеть, задевающая
       # пул, из своих входов убирается; состав geoip и ext-ip без разбора
       # .dat не узнать, о них только предупреждение.
       # Каждая сеть разбирается один раз: на роутере сотни записей на два
       # пула заметны.
       ([$pools[] | cidr | select(. != null)]) as $pool_cidrs |
       (if $fakedns then [$ips[] | select(type == "string") | . as $entry | (cidr) as $c |
          select(any($pool_cidrs[]; . as $pool | $c | overlaps($pool))) | $entry] else [] end) as $removed |
       (if $fakedns then [$ips[] | select(type == "string" and (startswith("geoip:") or startswith("ext-ip:")))] else [] end) as $suspicious |
       ($sniffing |
        (if ($removed | length) > 0 then .ipsExcluded = [$ips[] | . as $entry | select(($removed | index($entry)) == null)] else . end) |
        (if (.ipsExcluded | type) == "array" and (.ipsExcluded | length) == 0 then del(.ipsExcluded) else . end)) as $result |
       # Без fakedns в destOverride ни один фейковый адрес не станет доменом.
       (($fakedns and $result.enabled == true and
         (($result.destOverride | string_list) | any(.[]; (tostring | ascii_downcase) == "fakedns" or (tostring | ascii_downcase) == "fakedns+others") | not))) as $add_fakedns |
       {sniffing: (if $add_fakedns then $result | .destOverride = (($result.destOverride | string_list) + ["fakedns"]) else $result end),
        removed: [$removed[] | {entry: ., from: origin}],
        suspicious: $suspicious,
        added_fakedns: $add_fakedns}
     ' 2> "$build_sniffing_err"); then
    BUILD_ERROR="Could not assemble sniffing settings for container inbounds: $(tr '\n' ' ' < "$build_sniffing_err" 2>/dev/null | head -c 600)"
    discard_build_candidate
    return 1
  fi
  rm -f "$build_sniffing_err"
  build_managed_sniffing=$(printf '%s' "$build_sniffing_plan" | jq -c '.sniffing')
  if ! jq -n --arg log_level "$LOG_LEVEL" --arg error "$XRAY_LOG_ERROR" --arg access "$XRAY_LOG_ACCESS" \
        --argjson dns_log "$XRAY_LOG_DNS" --argjson mask_address "$XRAY_LOG_MASK_ADDRESS" \
        '{log: ({loglevel: $log_level, dnsLog: ($dns_log == 1), maskAddress: (if $mask_address == 1 then "quarter" else "" end)}
                + (if $error == "" then {} else {error: $error} end)
                + (if $access == "" then {} else {access: $access} end))}' > "$BUILD_CANDIDATE_DIR/80-container-log.json" ||
     ! jq -n \
       --arg listener_mode "$build_listener_mode" \
       --argjson redir_port "$REDIR_PORT" \
       --argjson tproxy_port "$TPROXY_PORT" \
       --argjson managed_sniffing "$build_managed_sniffing" \
       --argjson tun_mtu "$TUN_MTU" \
       --argjson socks_enabled "$LOCAL_SOCKS_ENABLED" \
       --argjson socks_port "$LOCAL_SOCKS_PORT" \
       --arg socks_listen "$LOCAL_SOCKS_LISTEN" \
       --arg socks_user "$(b64_decode "$LOCAL_SOCKS_USER_B64")" \
       --arg socks_pass "$(b64_decode "$LOCAL_SOCKS_PASS_B64")" \
       --argjson http_enabled "$LOCAL_HTTP_ENABLED" \
       --argjson http_port "$LOCAL_HTTP_PORT" \
       --arg http_listen "$LOCAL_HTTP_LISTEN" \
       --arg http_user "$(b64_decode "$LOCAL_HTTP_USER_B64")" \
       --arg http_pass "$(b64_decode "$LOCAL_HTTP_PASS_B64")" \
       --argjson dns_enabled "$DNS_INBOUND_ENABLED" \
       --argjson dns_port "$DNS_INBOUND_PORT" \
       --arg dns_listen "$DNS_INBOUND_LISTEN" '
       $managed_sniffing as $sniffing |
       (if $socks_enabled == 1 then [
         {tag:"xray-remnasub-socks",port:$socks_port,listen:$socks_listen,protocol:"socks",
          settings:({udp:true} + (if $socks_user == "" then {auth:"noauth"}
                                  else {auth:"password",accounts:[{user:$socks_user,pass:$socks_pass}]} end)),
          sniffing:$sniffing}
       ] else [] end) as $socks_inbound |
       (if $http_enabled == 1 then [
         {tag:"xray-remnasub-http",port:$http_port,listen:$http_listen,protocol:"http",
          settings:(if $http_user == "" then {}
                    else {accounts:[{user:$http_user,pass:$http_pass}]} end),
          sniffing:$sniffing}
       ] else [] end) as $http_inbound |
       # Без sniffing: dns-outbound сам разбирает запрос, а подмена адреса
       # назначения по sniffing ему ни к чему.
       (if $dns_enabled == 1 then [
         {tag:"xray-remnasub-dns",port:$dns_port,listen:$dns_listen,protocol:"dokodemo-door",
          settings:{network:"tcp,udp"}}
       ] else [] end) as $dns_inbound |
       {inbounds:($dns_inbound + $socks_inbound + $http_inbound + if $listener_mode == "tproxy" then [
         {tag:"xray-remnasub-tproxy",port:$tproxy_port,protocol:"dokodemo-door",settings:{network:"tcp,udp",followRedirect:true},streamSettings:{sockopt:{tproxy:"tproxy"}},sniffing:$sniffing}
       ] elif $listener_mode == "redir-tproxy" then [
         {tag:"xray-remnasub-tcp",port:$redir_port,protocol:"dokodemo-door",settings:{network:"tcp",followRedirect:true},streamSettings:{sockopt:{tproxy:"redirect"}},sniffing:$sniffing},
         {tag:"xray-remnasub-udp",port:$tproxy_port,protocol:"dokodemo-door",settings:{network:"udp",followRedirect:true},streamSettings:{sockopt:{tproxy:"tproxy"}},sniffing:$sniffing}
       ] else [
         {tag:"xray-remnasub-tcp",port:$redir_port,protocol:"dokodemo-door",settings:{network:"tcp",followRedirect:true},streamSettings:{sockopt:{tproxy:"redirect"}},sniffing:$sniffing},
         {tag:"xray-remnasub-tun",protocol:"tun",settings:{name:"Xray",mtu:$tun_mtu,gateway:["100.64.0.1/32"]},sniffing:$sniffing}
       ] end)}
     ' > "$BUILD_CANDIDATE_DIR/90-container-inbounds.json"; then
    BUILD_ERROR='Could not assemble RouterOS configuration overlay'
    discard_build_candidate
    return 1
  fi
  if [ -n "$build_source_sniffing_from" ]; then
    build_event INFO "$build_id" "sniffing settings taken from source inbound $build_source_sniffing_from"
  elif [ "$XRAY_SNIFFING_INHERIT" = 1 ]; then
    build_event INFO "$build_id" 'source inbounds carry no sniffing settings; container settings are used'
  fi
  printf '%s' "$build_sniffing_plan" | jq -r '.removed[] | "\(.entry)\t\(.from)"' 2>/dev/null |
    while IFS='	' read -r build_removed_entry build_removed_from; do
      build_event WARN "$build_id" "sniffing ipsExcluded entry $build_removed_entry (from $build_removed_from) covers a fakedns pool and was dropped: a fake address there would never be turned back into its domain"
    done
  printf '%s' "$build_sniffing_plan" | jq -r '.suspicious[]' 2>/dev/null |
    while IFS= read -r build_suspicious_entry; do
      build_event WARN "$build_id" "sniffing ipsExcluded entry $build_suspicious_entry may cover a fakedns pool (geoip:private in common geoip.dat includes 198.18.0.0/15); fake addresses there stay unresolved"
    done
  if [ "$(printf '%s' "$build_sniffing_plan" | jq -r '.added_fakedns' 2>/dev/null)" = true ]; then
    build_event WARN "$build_id" 'the configuration uses fakedns but the sniffing destOverride lacked it; fakedns was added to the container inbounds'
  fi

  # Секция geodata убирается из фрагмента подписки, когда на геобазы никто не
  # ссылается: оверлей идёт позже и её собственную секцию не отменяет.
  if ! jq -e -s '[(.[0] | del(.geodata) | .. | strings), (.[1] | .. | strings)] | any(
        startswith("geoip:") or startswith("geosite:") or
        startswith("ext:") or startswith("ext-ip:"))' \
       "$BUILD_CANDIDATE_DIR/10-subscription.json" "$BUILD_CANDIDATE_DIR/90-container-inbounds.json" >/dev/null 2>&1 &&
     jq -e 'has("geodata") and .geodata != null' \
       "$BUILD_CANDIDATE_DIR/10-subscription.json" >/dev/null 2>&1; then
    build_geodata_strip=$RUNTIME_DIR/$build_id.geodata-strip.$build_tag.json
    if ! jq 'del(.geodata)' "$BUILD_CANDIDATE_DIR/10-subscription.json" > "$build_geodata_strip" ||
       ! mv "$build_geodata_strip" "$BUILD_CANDIDATE_DIR/10-subscription.json"; then
      rm -f "$build_geodata_strip"
      BUILD_ERROR='Could not drop the unused geodata section'
      discard_build_candidate
      return 1
    fi
    build_event INFO "$build_id" 'nothing references geoip or geosite; the geodata section was dropped'
  fi

  build_geodata_log=$build_metadata/geodata.prepare.log
  build_status "$build_id" working 'Подготовка geodata' geodata
  build_event INFO "$build_id" 'preparing geodata assets'
  # Принудительное обновление запрашивается панелью один раз: маркер снимается
  # тем же билдом, который его отработал.
  build_geodata_force=0
  if [ -f "$RUNTIME_DIR/$build_id.geodata-refresh" ] && [ "${BUILD_QUIET:-0}" != 1 ]; then
    build_geodata_force=1
    build_event INFO "$build_id" 'geodata will be downloaded again on request'
  fi
  if ! GEODATA_FORCE_REFRESH="$build_geodata_force" \
       GEODATA_EXTRA_REFS="$BUILD_CANDIDATE_DIR/90-container-inbounds.json" /scripts/geodata.sh prepare \
       "$BUILD_CANDIDATE_DIR/10-subscription.json" \
       "$BUILD_CANDIDATE_DIR/70-container-geodata-tail.json" \
       "$build_metadata/geodata.json" \
       "$GEODATA_STORAGE" 2> "$build_geodata_log"; then
    cp "$build_geodata_log" "$build_validation" 2>/dev/null || true
    BUILD_ERROR=$(tail -n 20 "$build_geodata_log" 2>/dev/null | tr '\n' ' ' | head -c 4096)
    [ -n "$BUILD_ERROR" ] || BUILD_ERROR='Could not prepare Xray geodata assets'
    discard_build_candidate
    return 1
  fi
  [ "$build_geodata_force" = 0 ] || rm -f "$RUNTIME_DIR/$build_id.geodata-refresh"
  build_event INFO "$build_id" "geodata ready in $(jq -r '.asset_dir // "?"' "$build_metadata/geodata.json" 2>/dev/null)"
  rm -f "$build_geodata_log"
  build_asset_dir=$(jq -r '.asset_dir // empty' "$build_metadata/geodata.json" 2>/dev/null || true)
  case "$GEODATA_STORAGE:$build_asset_dir" in
    memory:"$RUNTIME_DIR"/geodata/*|persistent:"$APP_DIR"/geodata/*) ;;
    *)
      BUILD_ERROR='Geodata asset directory is invalid'
      discard_build_candidate
      return 1
      ;;
  esac
  if [ ! -d "$build_asset_dir" ]; then
    BUILD_ERROR='Geodata assets are not ready'
    discard_build_candidate
    return 1
  fi

  chmod 700 "$BUILD_CANDIDATE_DIR" "$build_metadata" 2>/dev/null || true
  chmod 600 "$BUILD_CANDIDATE_DIR/10-subscription.json" "$BUILD_CANDIDATE_DIR/70-container-geodata-tail.json" "$BUILD_CANDIDATE_DIR/80-container-log.json" "$BUILD_CANDIDATE_DIR/90-container-inbounds.json" "$build_metadata/configs.json" "$build_metadata/geodata.json" "$build_metadata/listener.json" "$build_metadata/source.sha256" 2>/dev/null || true

  build_status "$build_id" working 'Проверка конфигурации' validation
  build_event INFO "$build_id" 'validating the assembled configuration with xray run -test'
  if ! XRAY_LOCATION_ASSET="$build_asset_dir" xray run -test -confdir "$BUILD_CANDIDATE_DIR" > "$build_validation" 2>&1; then
    # Отказ ядра — это одна строка, а не весь вывод: первые строки заняты
    # баннером версии, и в сообщении для панели от них никакой пользы.
    BUILD_ERROR=$(awk '
      /Failed to |^panic:|^fatal error:|\[Error\]/ {
        line = $0
        sub(/^[0-9\/]+ [0-9:.]+ /, "", line)
        print substr(line, 1, 1000)
        found = 1
        exit
      }
      END { if (!found) exit 1 }
    ' "$build_validation" 2>/dev/null) ||
      BUILD_ERROR=$(tail -n 5 "$build_validation" | tr '\n' ' ' | head -c 1000)
    [ -n "$BUILD_ERROR" ] || BUILD_ERROR='Xray rejected the selected configuration'
    discard_build_candidate
    return 1
  fi
  build_runtime_tmp=$build_metadata/runtime.json.tmp
  if ! jq -s '
        .[0] as $source |
        .[1] as $geodata |
        .[2].log as $log |
        .[3].inbounds as $managed |
        $source + {
          env:(($source.env // {}) + ($geodata.env // {})),
          geodata:$geodata.geodata,
          log:$log,
          inbounds:(($source.inbounds // []) + $managed),
          outbounds:(($source.outbounds // []) + ($geodata.outbounds // []))
        }
      ' \
        "$BUILD_CANDIDATE_DIR/10-subscription.json" "$BUILD_CANDIDATE_DIR/70-container-geodata-tail.json" "$BUILD_CANDIDATE_DIR/80-container-log.json" "$BUILD_CANDIDATE_DIR/90-container-inbounds.json" > "$build_runtime_tmp" ||
     ! jq -e 'type == "object"' "$build_runtime_tmp" >/dev/null 2>&1 ||
     ! mv "$build_runtime_tmp" "$build_metadata/runtime.json"; then
    BUILD_ERROR='Could not generate merged Xray runtime configuration'
    discard_build_candidate
    return 1
  fi
  chmod 600 "$build_metadata/runtime.json" 2>/dev/null || true
  BUILD_SELECTED_INDEX=$build_selected
  BUILD_SELECTED_FINGERPRINT=$build_selected_fingerprint
  if [ "${BUILD_DEFER_INSTALL:-0}" != 1 ]; then
    install_build_candidates "$build_id"
    case $? in 0|2|3) ;; *) return 1 ;; esac
  fi
  BUILD_ERROR=
}

# Хеш генерирует тот же busybox, что его и проверяет. md5crypt — запасной
# вариант, когда sha512 недоступен. Печатает две строки: хеш и алгоритм.
password_hash() {
  password_hash_value=
  password_hash_algorithm=md5crypt
  if command -v mkpasswd >/dev/null 2>&1; then
    password_hash_value=$(printf '%s\n' "$1" | mkpasswd -m sha512 -P 0 2>/dev/null || true)
    case "$password_hash_value" in
      '$6$'*) password_hash_algorithm=sha512crypt ;;
      *) password_hash_value= ;;
    esac
  fi
  if [ -z "$password_hash_value" ]; then
    password_hash_value=$(printf '%s\n' "$1" | openssl passwd -1 -stdin 2>/dev/null) || return 1
    case "$password_hash_value" in '$1$'*) ;; *) return 1 ;; esac
  fi
  printf '%s\n%s\n' "$password_hash_value" "$password_hash_algorithm"
}
