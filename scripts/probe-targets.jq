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
def numeric_text:
  type == "string" and length > 0 and (explode | all(.[]; ascii_digit));
def decimal_text:
  type == "string" and
  (split(".") as $parts |
   (($parts | length) == 1 and ($parts[0] | numeric_text)) or
   (($parts | length) == 2 and all($parts[]; numeric_text)));
def trim_left_space:
  if length > 0 and (.[0] | ascii_space) then .[1:] | trim_left_space else . end;
def trim_space:
  explode | trim_left_space | reverse | trim_left_space | reverse | implode;
def wait_duration:
  (if endswith("ms") then {amount:.[0:-2],unit:"ms"}
   elif endswith("s") then {amount:.[0:-1],unit:"s"}
   elif endswith("m") then {amount:.[0:-1],unit:"m"}
   else null end) as $duration |
  if $duration != null and ($duration.amount | decimal_text) then $duration else null end;
def http_method_char:
  . as $code |
  ($code >= 48 and $code <= 57) or ($code >= 65 and $code <= 90) or
  ([33,35,36,37,38,39,42,43,45,46,94,95,96,124,126] | index($code)) != null;
def http_method:
  type == "string" and length > 0 and length <= 32 and
  (explode | all(.[]; http_method_char));
def timeout_value($value; $fallback):
  if ($value | type) == "string" and ($value | length) > 0 then $value else (($fallback | tostring) + "s") end;
def wait_seconds($value; $fallback):
  if ($value | type) == "string" and ($value | length) > 0 then
    ($value | wait_duration) as $duration |
    if $duration != null then
      (($duration.amount | tonumber) * (if $duration.unit == "ms" then 0.001 elif $duration.unit == "m" then 60 else 1 end) | ceil) as $seconds |
      if $seconds < 1 then 1 elif $seconds > 120 then 120 else $seconds end
    else 120 end
  else $fallback end;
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
    {url:($config.burstObservatory.pingConfig.destination // $default_url),
     timeout:timeout_value($timeout; $default_timeout),wait_timeout:wait_seconds($timeout; $default_timeout),
     method:(if ($method | http_method) then $method else $default_method end)}
  elif $probe.source == "observatory" then
    {url:($config.observatory.probeURL // $default_url),timeout:"5s",wait_timeout:5,method:"GET"}
  else
    {url:$default_url,timeout:(($default_timeout | tostring) + "s"),wait_timeout:$default_timeout,method:$default_method}
  end) |
  .url |= (if http_url then . else $default_url end) |
  # Дольше двух минут никто не ждёт, а отказ засчитывается только явный:
  # ядро должно успеть сообщить о нём до конца ожидания.
  if .wait_timeout >= 120 then .timeout = "120s" else . end;
