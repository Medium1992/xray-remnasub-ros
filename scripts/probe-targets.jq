# Какие outbound'ы проверять у конфигурации: одинаково для проверки одной
# строки, всех сразу и автопереключения. Сначала то, что опрашивала бы сама
# подписка, затем серверы балансировщиков, и только потом первый прокси.
def proxy:
  type == "object" and
  ((.protocol? // "" | tostring | ascii_downcase) as $protocol |
    (["freedom","blackhole","dns","loopback"] | index($protocol)) == null);

def selectors($value):
  [$value | if type == "array" then .[] else empty end | select(type == "string")];

# Позиции подходящих outbound'ов, повторы тегов пропускаются.
def matching($outbounds; $selectors):
  reduce range(0; $outbounds | length) as $position ([];
    ($outbounds[$position]) as $outbound |
    ($outbound.tag? // null) as $tag |
    if ($outbound | proxy) and ($tag | type) == "string" and ($tag | length) > 0 and
       any($selectors[]; . as $selector | $tag | startswith($selector)) and
       (any(.[]; $outbounds[.].tag == $tag) | not)
    then . + [$position] else . end);

def probe_targets:
  ((.outbounds? // []) | if type == "array" then . else [] end) as $outbounds |
  matching($outbounds; selectors(.burstObservatory?.subjectSelector?)) as $burst |
  matching($outbounds; selectors(.observatory?.subjectSelector?)) as $regular |
  matching($outbounds; [.routing?.balancers? | if type == "array" then .[] else empty end | selectors(.selector?)[]]) as $balanced |
  ([range(0; $outbounds | length) | select($outbounds[.] | proxy)][0:1]) as $first |
  (if ($burst | length) > 0 then {source:"burst",positions:$burst}
   elif ($regular | length) > 0 then {source:"observatory",positions:$regular}
   elif ($balanced | length) > 0 then {source:"balancer",positions:$balanced}
   elif ($first | length) > 0 then {source:"default",positions:$first}
   else {source:"none",positions:[]} end) |
  .targets = [.positions[] | $outbounds[.]];

# Каким запросом проверять: у подписки со своим burstObservatory или observatory
# берутся его адрес, метод и таймаут, у остальных настройки контейнера.
def ascii_space:
  . == 9 or . == 10 or . == 11 or . == 12 or . == 13 or . == 32;
def ascii_digit:
  . >= 48 and . <= 57;
def trim_left_space:
  if length > 0 and (.[0] | ascii_space) then .[1:] | trim_left_space else . end;
def trim_space:
  explode | trim_left_space | reverse | trim_left_space | reverse | implode;
def digits_value:
  reduce (explode[]) as $digit (0; . * 10 + $digit - 48);
# Длительность в записи Go, как её читает ядро: 5s, 1m30s, 0s100ms, 100000us.
# Возвращает секунды или null, если это не длительность.
def duration_seconds:
  {ns:0.000000001,us:0.000001,"\u00b5s":0.000001,"\u03bcs":0.000001,ms:0.001,s:1,m:60,h:3600} as $units |
  def close:
    (.number | split(".")) as $parts |
    if $units[.unit] == null or ($parts | length) > 2 or ($parts | join("") | length) == 0 then .valid = false
    else .total += (($parts[0] | digits_value) +
                    (($parts[1] // "") | digits_value / (reduce range(0; length) as $position (1; . * 10)))) * $units[.unit] |
      .number = "" | .unit = "" end;
  (if startswith("-") then -1 else 1 end) as $sign |
  (if startswith("-") or startswith("+") then .[1:] else . end) as $text |
  if $text == "0" then 0
  elif $text == "" then null
  else
    (reduce ($text | explode[]) as $code ({number:"",unit:"",total:0,valid:true};
      if ($code | ascii_digit) or $code == 46 then
        (if .unit != "" then close else . end) | .number += ([$code] | implode)
      else .unit += ([$code] | implode) end) | close) |
    if .valid then .total * $sign else null end
  end;
def http_method_char:
  . as $code |
  ($code >= 48 and $code <= 57) or ($code >= 65 and $code <= 90) or
  ([33,35,36,37,38,39,42,43,45,46,94,95,96,124,126] | index($code)) != null;
def http_method:
  type == "string" and length > 0 and length <= 32 and
  (explode | all(.[]; http_method_char));
# Таймаут ядру передаётся как в подписке. Меняется только заведомо больший двух
# минут: столько никто не ждёт, а об отказе ядро должно успеть сообщить. Сколько
# ждать самому контейнеру, считается отдельно.
def timeout_request($value; $fallback):
  if ($value | type) == "string" and ($value | length) > 0 then
    ($value | duration_seconds) as $seconds |
    if $seconds == null then {timeout:$value,wait_timeout:120}
    elif $seconds > 120 then {timeout:"120s",wait_timeout:120}
    # Ноль и меньше ядро заменяет своими пятью секундами.
    elif $seconds <= 0 then {timeout:$value,wait_timeout:5}
    else {timeout:$value,wait_timeout:($seconds | ceil)} end
  else {timeout:(($fallback | tostring) + "s"),wait_timeout:$fallback} end;
def http_url:
  type == "string" and length <= 2048 and (startswith("http://") or startswith("https://")) and
  (explode | all(.[]; ascii_space | not));

def probe_request($default_url; $default_method; $default_timeout):
  . as $config |
  probe_targets as $probe |
  $probe +
  (if $probe.source == "burst" then
    ($config.burstObservatory.pingConfig.timeout // null) as $timeout |
    ($config.burstObservatory.pingConfig.httpMethod // $default_method | tostring | trim_space | ascii_upcase) as $method |
    timeout_request($timeout; $default_timeout) +
    {url:($config.burstObservatory.pingConfig.destination // $default_url),
     method:(if ($method | http_method) then $method else $default_method end)}
  elif $probe.source == "observatory" then
    {url:($config.observatory.probeURL // $default_url),timeout:"5s",wait_timeout:5,method:"GET"}
  else
    {url:$default_url,timeout:(($default_timeout | tostring) + "s"),wait_timeout:$default_timeout,method:$default_method}
  end) |
  .url |= (if http_url then . else $default_url end);
