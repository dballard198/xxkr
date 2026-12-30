#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
VERSION=26.3.27
PORT=${PORT:-443}
HOST=${HOST:-}
SNI=www.sega.com
CONFIG=/usr/local/etc/xray/config.json
[[ $EUID == 0 ]] || { echo '请使用 root 运行'; exit 1; }
[[ $PORT =~ ^[0-9]{1,5}$ ]] && (( 10#$PORT >= 1 && 10#$PORT <= 65535 )) || { echo '端口无效'; exit 1; }
PORT=$((10#$PORT))
command -v apt-get >/dev/null || { echo '此脚本支持 Debian / Ubuntu'; exit 1; }
apt-get update
apt-get install -y curl ca-certificates openssl python3 unzip
if [[ -z $HOST ]]; then
  HOST=$(curl -4fsS --max-time 10 https://api.ipify.org || true)
  if [[ -z $HOST ]]; then read -rp '请输入 VPS 公网 IP 或域名: ' HOST </dev/tty; fi
fi
[[ -n $HOST ]] || exit 1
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
(p/'link.txt').write_text(f'vless://{uid}@{a}:{port}?{q}#XHTTP-REALITY\n')
j=json.dumps
(p/'mihomo.yaml').write_text(f'''proxies:
  - name: XHTTP-REALITY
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
cat /root/xray-client/link.txt
printf '\nOpenClash / Mihomo:\n'
cat /root/xray-client/mihomo.yaml
