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

