#!/bin/bash
# aws-vpn 開機腳本（手動建置用）：貼進 EC2 啟動範本的「User data」
# 只需要改下面四個設定；其他不用動。
BUCKET="<你的 S3 bucket 名稱>"   # 步驟 4 建的 bucket
MAX_MINUTES=120                  # 開機滿幾分鐘一律銷毀
IDLE_MINUTES=30                  # WireGuard 通道關閉後幾分鐘銷毀
WG_PORT=51820                    # WireGuard UDP 埠，要和安全群組一致

# 不用 -x：避免私鑰進 user-data 日誌與主控台輸出
set -Eeuo pipefail
exec > >(tee /var/log/aws-vpn.log) 2>&1
# 任何一步失敗就關機（啟動範本設定「關機＝銷毀」），不留半套機器
trap 'echo "[aws-vpn] FAILED at line $LINENO"; shutdown -h now' ERR
echo "[aws-vpn] start $(date -Is)"

# 0. 檢查設定有沒有改（沒改 bucket 名稱的話，最後上傳一定失敗，不如現在就停）
case "$BUCKET" in
  ""|*"<"*) echo "[aws-vpn] BUCKET 沒有設定，請把腳本開頭的 bucket 名稱改成實際名稱"; false ;;
esac

# 1. 最長存活時間：時間到關機＝銷毀
shutdown -h +${MAX_MINUTES} "aws-vpn max lifetime reached" || true

# 2. 安裝（Ubuntu 官方套件庫）
export DEBIAN_FRONTEND=noninteractive
APT="apt-get -o DPkg::Lock::Timeout=600 -y"
$APT update
$APT install --no-install-recommends wireguard-tools iptables qrencode python3-boto3

# 3. 透過 IMDSv2 取得公網 IP、區域、機器 ID
TOKEN=$(curl -sf --retry 5 -X PUT http://169.254.169.254/latest/api/token -H "X-aws-ec2-metadata-token-ttl-seconds: 600")
md() { curl -sf --retry 5 -H "X-aws-ec2-metadata-token: $TOKEN" "http://169.254.169.254/latest/meta-data/$1"; }
PUBLIC_IP=$(md public-ipv4)
[ -n "$PUBLIC_IP" ]
INSTANCE_ID=$(md instance-id)
REGION=$(md placement/region)
NIC=$(ip -4 route show default | awk '{print $5; exit}')

# 4. 產生金鑰與設定
umask 077
mkdir -p /etc/wireguard && cd /etc/wireguard
wg genkey | tee server.key | wg pubkey > server.pub
wg genkey | tee client.key | wg pubkey > client.pub
wg genpsk > client.psk

cat > wg0.conf <<CONF
[Interface]
Address = 10.66.66.1/24
ListenPort = ${WG_PORT}
MTU = 1420
PrivateKey = $(cat server.key)
PostUp = iptables -t nat -A POSTROUTING -s 10.66.66.0/24 -o $NIC -j MASQUERADE
PostDown = iptables -t nat -D POSTROUTING -s 10.66.66.0/24 -o $NIC -j MASQUERADE

[Peer]
PublicKey = $(cat client.pub)
PresharedKey = $(cat client.psk)
AllowedIPs = 10.66.66.2/32
CONF

# AllowedIPs 含 ::/0：IPv6 也進通道（伺服器不轉 IPv6，封包被丟棄、應用程式退回 IPv4），避免繞過 VPN
cat > client.conf <<CONF
[Interface]
PrivateKey = $(cat client.key)
Address = 10.66.66.2/32
DNS = 1.1.1.1, 8.8.8.8
MTU = 1420

[Peer]
PublicKey = $(cat server.pub)
PresharedKey = $(cat client.psk)
Endpoint = $PUBLIC_IP:${WG_PORT}
AllowedIPs = 0.0.0.0/0, ::/0
PersistentKeepalive = 25
CONF

echo "net.ipv4.ip_forward=1" > /etc/sysctl.d/99-aws-vpn.conf
sysctl -p /etc/sysctl.d/99-aws-vpn.conf
systemctl enable --now wg-quick@wg0

# 5. 閒置偵測：每分鐘檢查，最後握手超過 IDLE_MINUTES（＝通道關閉）就關機
echo "LIMIT=$((IDLE_MINUTES * 60))" > /etc/aws-vpn-idle.conf
cat > /usr/local/sbin/aws-vpn-idle <<'IDLE'
#!/bin/bash
. /etc/aws-vpn-idle.conf
NOW=$(date +%s)
LAST=$(wg show wg0 latest-handshakes | awk '{print $2}' | sort -n | tail -1)
BOOT=$(stat -c %Y /etc/wireguard/client.conf)
[ -z "$LAST" ] || [ "$LAST" = "0" ] && LAST=$BOOT
if [ $((NOW - LAST)) -gt $LIMIT ]; then
  logger -t aws-vpn "idle $((NOW - LAST))s > $LIMIT s, shutting down"
  shutdown -h now
fi
IDLE
chmod 755 /usr/local/sbin/aws-vpn-idle
cat > /etc/systemd/system/aws-vpn-idle.service <<'UNIT'
[Unit]
Description=aws-vpn idle check
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/aws-vpn-idle
UNIT
cat > /etc/systemd/system/aws-vpn-idle.timer <<'UNIT'
[Unit]
Description=aws-vpn idle check every minute
[Timer]
OnBootSec=1min
OnUnitActiveSec=1min
[Install]
WantedBy=timers.target
UNIT
systemctl daemon-reload
systemctl enable --now aws-vpn-idle.timer

# 6. 設定檔與 QR Code 上傳到 S3（先傳 QR 再傳 conf：控制頁以 conf 存在判斷就緒）
qrencode -t SVG -o client.svg < client.conf
python3 - "$REGION" "$BUCKET" "$INSTANCE_ID" <<'PY'
import sys, boto3
region, bucket, iid = sys.argv[1:4]
s3 = boto3.client("s3", region_name=region)
for name, ctype in (("client.svg", "image/svg+xml"), ("client.conf", "text/plain")):
    with open(f"/etc/wireguard/{name}", "rb") as f:
        s3.put_object(Bucket=bucket, Key=f"{iid}/{name}", Body=f.read(), ContentType=ctype)
PY
echo "[aws-vpn] ready $(date -Is)"
