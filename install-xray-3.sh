#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
VERSION=26.3.27
PORT=${PORT:-443}
HOST=${HOST:-}
SNI=www.sega.com
export DEBIAN_FRONTEND=noninteractive
TELEGRAM_BOT_TOKEN=${TELEGRAM_BOT_TOKEN:-}
TELEGRAM_CHAT_ID=${TELEGRAM_CHAT_ID:-}
export TELEGRAM_BOT_TOKEN TELEGRAM_CHAT_ID
if [[ -n $TELEGRAM_BOT_TOKEN || -n $TELEGRAM_CHAT_ID ]]; then
  [[ $TELEGRAM_BOT_TOKEN =~ ^[0-9]+:[A-Za-z0-9_-]+$ && $TELEGRAM_CHAT_ID =~ ^-?[0-9]+$ ]] || { echo 'Telegram Token 或 Chat ID 格式错误'; exit 1; }
fi
CONFIG=/usr/local/etc/xray/config.json
[[ $EUID == 0 ]] || { echo '请使用 root 运行'; exit 1; }
[[ $PORT =~ ^[0-9]{1,5}$ ]] && (( 10#$PORT >= 1 && 10#$PORT <= 65535 )) || { echo '端口无效'; exit 1; }
PORT=$((10#$PORT))
command -v apt-get >/dev/null || { echo '此脚本支持 Debian / Ubuntu'; exit 1; }
apt-get update
apt-get install -y curl ca-certificates openssl python3 unzip
if [[ -z $HOST ]]; then
  HOST=$(curl -4fsS --retry 5 --max-time 15 https://api.ipify.org || true)
  if [[ -z $HOST ]]; then echo '无法获取公网 IP，请通过 HOST 指定'; exit 1; fi
fi
[[ -n $HOST ]] || exit 1
# Optional explicit country code; otherwise use public IP geolocation.
COUNTRY=${COUNTRY:-}
if [[ -z $COUNTRY ]]; then
  COUNTRY=$(curl -4fsS --connect-timeout 5 --max-time 10 https://ipinfo.io/country 2>/dev/null || true)
fi
COUNTRY=${COUNTRY^^}
if [[ ! $COUNTRY =~ ^[A-Z]{2}$ ]]; then COUNTRY=XX; fi
SUFFIX=$(python3 -c 'import secrets,string; print("".join(secrets.choice(string.ascii_uppercase + string.digits) for _ in range(5)))')
NODE_NAME="XHTTP-REALITY-${COUNTRY}-${SUFFIX}"
export NODE_NAME
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
curl -fL --retry 3 https://raw.githubusercontent.com/XTLS/Xray-install/main/install-release.sh -o "$TMP/install.sh"
bash "$TMP/install.sh" install --version "$VERSION"
XRAY=/usr/local/bin/xray
"$XRAY" version | head -n1 | grep -F "Xray $VERSION " >/dev/null || { echo 'Xray 版本不匹配'; exit 1; }
UUID=$("$XRAY" uuid)
KEYS=$("$XRAY" x25519)
# Accept both legacy and newer Xray X25519 output labels.
PRIVATE=$(printf '%s\n' "$KEYS" | awk -F: '{k=tolower($1); gsub(/[^a-z]/,"",k); if(k=="privatekey" || k=="private") {v=$2; gsub(/[[:space:]]/,"",v); print v; exit}}')
PUBLIC=$(printf '%s\n' "$KEYS" | awk -F: '{k=tolower($1); gsub(/[^a-z]/,"",k); if(k=="password" || k=="publickey" || k=="public" || k=="passwordpublickey") {v=$2; gsub(/[[:space:]]/,"",v); print v; exit}}')
[[ $PRIVATE =~ ^[A-Za-z0-9_-]{43}$ && $PUBLIC =~ ^[A-Za-z0-9_-]{43}$ ]] || { echo '无法解析 X25519 密钥，请检查 xray x25519 输出的字段名称（不要公开私钥）'; exit 1; }
SID=$(openssl rand -hex 8)
XPATH=/$(openssl rand -hex 12)
export PORT HOST SNI UUID PRIVATE PUBLIC SID XPATH TMP
python3 - <<'PY'
import os,json,urllib.parse
from pathlib import Path
e=os.environ; p=Path(e['TMP']); port=int(e['PORT']); host=e['HOST']; sni=e['SNI']; uid=e['UUID']; sid=e['SID']; path=e['XPATH']; pub=e['PUBLIC']
config={'log':{'loglevel':'warning'},'inbounds':[{'listen':'0.0.0.0','port':port,'protocol':'vless','settings':{'clients':[{'id':uid}],'decryption':'none'},'streamSettings':{'network':'xhttp','security':'reality','realitySettings':{'show':False,'target':sni+':443','xver':0,'serverNames':[sni],'privateKey':e['PRIVATE'],'shortIds':[sid]},'xhttpSettings':{'path':path,'mode':'auto'}}}],'outbounds':[{'protocol':'freedom','tag':'direct'}]}
(p/'config.json').write_text(json.dumps(config,indent=2)+'\n')
q=urllib.parse.urlencode(dict(encryption='none',security='reality',sni=sni,fp='chrome',pbk=pub,sid=sid,type='xhttp',path=path,mode='stream-one'))
a='['+host+']' if ':' in host and not host.startswith('[') else host
(p/'link.txt').write_text(f'vless://{uid}@{a}:{port}?{q}#{e["NODE_NAME"]}\n')
j=json.dumps
(p/'mihomo.yaml').write_text(f'''proxies:
  - name: {j(e["NODE_NAME"])}
    type: vless
    server: {j(host)}
    port: {port}
    uuid: {j(uid)}
    network: xhttp
    tls: true
    udp: true
    servername: {j(sni)}
    client-fingerprint: chrome
    alpn: [h2]
    reality-opts:
      public-key: {j(pub)}
      short-id: {j(sid)}
    xhttp-opts:
      path: {j(path)}
      mode: stream-one
''')
PY
"$XRAY" run -test -config "$TMP/config.json"
BACKUP=''
if [[ -f $CONFIG ]]; then BACKUP="$CONFIG.bak.$(date +%s)"; cp -a "$CONFIG" "$BACKUP"; fi
# Preserve readability for the service account without exposing the private key to other users.
SERVICE_USER=$(systemctl show xray -p User --value)
SERVICE_USER=${SERVICE_USER:-root}
install -o "$SERVICE_USER" -m 600 "$TMP/config.json" "$CONFIG"
if ! systemctl enable xray || ! systemctl restart xray || ! systemctl is-active --quiet xray; then
  journalctl -u xray -n 30 --no-pager || true
  if [[ -n $BACKUP ]]; then cp -a "$BACKUP" "$CONFIG"; systemctl restart xray || true; fi
  exit 1
fi
install -d -m 700 /root/xray-client
install -m 600 "$TMP/link.txt" /root/xray-client/link.txt
install -m 600 "$TMP/mihomo.yaml" /root/xray-client/mihomo.yaml
printf '\n安装完成：Xray %s\n配置：%s\n请确认云防火墙及系统防火墙允许 TCP %s\n\n' "$VERSION" "$CONFIG" "$PORT"
if [[ -n $TELEGRAM_BOT_TOKEN ]]; then
  if python3 - <<'TELEGRAM'
import os, json, urllib.request, urllib.parse, time, socket
from pathlib import Path
e = os.environ
link = Path('/root/xray-client/link.txt').read_text().strip()
message = f"Xray 部署成功\n节点：{e['NODE_NAME']}\n主机：{socket.gethostname()}\n地址：{e['HOST']}:{e['PORT']}\n版本：26.3.27\n\n{link}"
url = 'https://api.telegram.org/bot' + e['TELEGRAM_BOT_TOKEN'] + '/sendMessage'
data = urllib.parse.urlencode({'chat_id': e['TELEGRAM_CHAT_ID'], 'text': message, 'link_preview_options': json.dumps({'is_disabled': True})}).encode()
for attempt in range(4):
    try:
        with urllib.request.urlopen(urllib.request.Request(url, data=data), timeout=20) as response:
            if json.load(response).get('ok') is True:
                print('Telegram 推送成功')
                break
    except Exception:
        pass
    if attempt == 3:
        raise SystemExit('Telegram 推送失败，请检查凭据和网络')
    time.sleep(2 ** attempt)
TELEGRAM
  then :; else echo 'Xray 已安装成功，节点仍保存在本地'; fi
else
  echo '未设置 Telegram 参数，跳过推送'
fi
# Avoid leaking node credentials into cloud-init logs.
printf '\n节点名称：%s\n' "$NODE_NAME"
printf '\n节点文件：/root/xray-client/link.txt\nMihomo 配置：/root/xray-client/mihomo.yaml\n'
if [[ -t 1 ]]; then cat /root/xray-client/link.txt; cat /root/xray-client/mihomo.yaml; fi
