# Outbound'ы старого формата в том виде, который принимает ядро с v26.12.22.
# На входе конфигурация или массив конфигураций.
#
#   settings.vnext / settings.servers — ядро на них падает, поля переносятся
#     прямо в settings. Если рядом есть settings.address, ядро и раньше
#     читало его, а вложенный список пропускало. Список не из одного элемента
#     ядро не принимало никогда: он остаётся как есть, и причину назовёт ядро.
#   mux рядом с settings — ядро его молча не читает. У VLESS и VMess он
#     становится settings.multiplex с прежним смыслом чисел: concurrency 0 или
#     без него — 8, меньше нуля — TCP без mux; xudpConcurrency 0 — UDP вместе
#     с TCP. Меньше нуля у xudpConcurrency (UDP мимо mux) новому ядру не
#     выразить, если TCP идёт через mux: UDP пойдёт вместе с ним.
def protocol: ((.protocol? // "") | tostring | ascii_downcase);

def flat($list):
  if (.settings | type) != "object" or (.settings | has($list) | not) then .
  elif .settings.address != null or .settings[$list] == null then del(.settings[$list])
  elif (.settings[$list] | type) == "array" and (.settings[$list] | length) == 1 and
       (.settings[$list][0] | type) == "object" and
       ((.settings[$list][0].users // []) | type == "array" and length <= 1) then
    .settings[$list][0] as $server |
    .settings = ((.settings | del(.[$list])) + ($server | del(.users)) + (($server.users // [])[0] // {}))
  else . end;

def number_or($default): if type == "number" then . else $default end;

def multiplex:
  if has("mux") | not then .
  else
    .mux as $mux |
    del(.mux) |
    if ($mux | type) != "object" or $mux.enabled != true or (.settings | type) != "object" or
       .settings.multiplex != null or (protocol | . != "vless" and . != "vmess") then .
    else
      ($mux.concurrency | number_or(0)) as $tcp |
      ($mux.xudpConcurrency | number_or(0)) as $udp |
      .settings.multiplex = ({
        maxInnerConns: (if $tcp == 0 then 8 elif $tcp < 0 then 0 else $tcp end),
        xudpMaxInnerConns: (if $udp < 0 then 0 else $udp end)
      } + (if ($mux.xudpProxyUDP443 | type) == "string" then {xudpProxyUDP443: $mux.xudpProxyUDP443} else {} end))
    end
  end;

def outbound:
  if type != "object" then .
  else
    (protocol as $protocol |
      if $protocol == "vless" or $protocol == "vmess" then flat("vnext")
      elif $protocol == "trojan" or $protocol == "shadowsocks" or $protocol == "socks" or $protocol == "http" then flat("servers")
      else . end) |
    multiplex
  end;

def config:
  if type == "object" and (.outbounds | type) == "array" then .outbounds |= map(outbound) else . end;

if type == "array" then map(config) else config end
