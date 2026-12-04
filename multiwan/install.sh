#!/bin/bash
# =====================================================================
#  MultiWAN — install.sh — تثبيت/تحديث كامل بأمر واحد (Debian 12 على Proxmox)
#  الاستخدام:  cd multiwan && bash install.sh
#  آمن لإعادة التشغيل: لا يلمس /etc/multiwan/*.csv أو *.conf الموجودة
# =====================================================================
set -e
[ "$(id -u)" = 0 ] || { echo "شغّله كـ root"; exit 1; }
SRC=$(cd "$(dirname "$0")" && pwd)
D=/etc/multiwan
mkdir -p $D /var/lib/multiwan/uploads /opt/multiwan /etc/ppp/peers /etc/ppp/ip-up.d /etc/ppp/ip-down.d

# ---------- 1) الإعدادات (أول مرة فقط) ----------
for f in multiwan.conf uplinks.csv lines.csv; do [ -e $D/$f ] || cp $SRC/etc/$f $D/$f; done
touch $D/reserve.csv $D/failed.csv $D/weights
# الوزن صار السرعة بالميقا: تحويل القيم القديمة مرة واحدة (1→8M، 2→16M، 3→24M، 4→32M)
if [ ! -e $D/.speed-mbps ]; then
  awk -F, -v OFS=, '$3 ~ /^[1-4]$/ {$3=$3*8} {print}' $D/lines.csv > $D/lines.csv.tmp && mv $D/lines.csv.tmp $D/lines.csv
  awk -F, -v OFS=, '$3 ~ /^[1-4]$/ {$3=$3*8} {print}' $D/reserve.csv > $D/reserve.csv.tmp && mv $D/reserve.csv.tmp $D/reserve.csv
  awk -F, -v OFS=, '$5 ~ /^[1-4]$/ {$5=$5*8} {print}' $D/failed.csv > $D/failed.csv.tmp && mv $D/failed.csv.tmp $D/failed.csv
  touch $D/.speed-mbps
fi
[ -e $D/failover.conf ]  || echo "FAILOVER_HOURS=24" > $D/failover.conf
[ -e $D/autoscale.conf ] || printf 'ENABLED=0\nMIN_LINES=4\nUP_PCT=70\nUP_SEC=60\nDOWN_PCT=30\nDOWN_SEC=600\nDRAIN_SEC=600\nCOOLDOWN_SEC=60\n' > $D/autoscale.conf
[ -e $D/reconnect.conf ] || printf 'MODE=off\nMIN_HOURS=1\nMAX_HOURS=6\nEVERY_HOURS=6\nSPREAD_SEC=60\nRANDOM_ORDER=1\nONLY_UP=1\n' > $D/reconnect.conf
chmod 600 $D/*.csv $D/multiwan.conf
. $D/multiwan.conf
echo "==> MGMT=$MGMT_IF ($MGMT_IP)  LAN=$LAN_IF ($LAN_IP)  uplinks: $(cut -d, -f1,2 $D/uplinks.csv | tr '\n' ' ')"

# ---------- 2) الشبكة (systemd-networkd) ----------
mkdir -p /etc/systemd/network /etc/cloud/cloud.cfg.d; rm -f /etc/network/interfaces
cat > /etc/systemd/network/10-mgmt.network <<EOF
[Match]
Name=$MGMT_IF
[Network]
Address=$MGMT_IP
DNS=$DNS
LinkLocalAddressing=no
IPv6AcceptRA=no
EOF
# ردود الإدارة (اللوحة/SSH) ترجع عبر gateway الإدارة من أي شبكة — دون أن يمر ترافيك العملاء منه
MGMT_NET=$(python3 -c 'import ipaddress,sys;print(ipaddress.ip_interface(sys.argv[1]).network)' "$MGMT_IP")
if [ -n "${TMP_GW:-}" ]; then cat >> /etc/systemd/network/10-mgmt.network <<EOF
[Route]
Destination=$MGMT_NET
Scope=link
Table=200
[Route]
Gateway=$TMP_GW
Table=200
[RoutingPolicyRule]
From=${MGMT_IP%/*}
Table=200
Priority=900
EOF
fi
cat > /etc/systemd/network/30-lan.network <<EOF
[Match]
Name=$LAN_IF
[Network]
Address=$LAN_IP
LinkLocalAddressing=no
IPv6AcceptRA=no
EOF
rm -f /etc/systemd/network/20-up-*.network
while IFS=, read -r n i c; do i=$(echo "$i"|tr -d '\r '); [ -z "$i" ] && continue
cat > /etc/systemd/network/20-up-$i.network <<EOF
[Match]
Name=$i
[Network]
LinkLocalAddressing=no
IPv6AcceptRA=no
EOF
done < $D/uplinks.csv
echo "network: {config: disabled}" > /etc/cloud/cloud.cfg.d/99-disable-network.cfg
# قاعدة cloud-init تعيد تسمية كرت الإدارة إلى eth0 عند الإقلاع التالي فلا يطابق $MGMT_IF
rm -f /etc/udev/rules.d/70-persistent-net.rules
systemctl enable --now systemd-networkd >/dev/null 2>&1 || true
networkctl reload; sleep 2

# ---------- 3) الحزم + الكيرنل العادي (صورة cloud ما فيها PPPoE) ----------
export DEBIAN_FRONTEND=noninteractive
TMPROUTE=0; ip route show default | grep -q . || { ip route add default via $TMP_GW && TMPROUTE=1; }
# DNS مؤقت إن لم يكن الحل يعمل (الحزم تحتاجه فقط)
getent hosts deb.debian.org >/dev/null 2>&1 || { rm -f /etc/resolv.conf; echo "nameserver ${DNS:-8.8.8.8}" > /etc/resolv.conf; }
apt-get update -qq
apt-get install -y -qq ppp nftables conntrack qemu-guest-agent python3-flask python3-openpyxl >/dev/null
NEEDREBOOT=0
if uname -r | grep -q cloud; then
  echo "==> الكيرنل cloud لا يدعم PPPoE — تثبيت linux-image-amd64"
  apt-get install -y -qq linux-image-amd64 >/dev/null
  apt-get purge -y -qq 'linux-image-*cloud*' >/dev/null 2>&1 || true; update-grub >/dev/null 2>&1 || true
  NEEDREBOOT=1
fi
[ $TMPROUTE -eq 1 ] && ip route del default via $TMP_GW || true
systemctl enable --now qemu-guest-agent >/dev/null 2>&1 || true
# SSH للإدارة
ssh-keygen -A >/dev/null 2>&1 || true; mkdir -p /run/sshd
printf 'PermitRootLogin yes\nPasswordAuthentication yes\n' > /etc/ssh/sshd_config.d/00-root.conf
systemctl enable --now ssh >/dev/null 2>&1 || true; systemctl restart ssh || true

# ---------- 4) السكربتات ----------
install -m 755 $SRC/bin/macvlan-up.sh $SRC/bin/multiwan-apply.sh $SRC/bin/pppoe-line.sh $SRC/bin/multiwan-route.sh $SRC/bin/multiwan-ifnames.sh $SRC/bin/multiwan-lan.sh $SRC/bin/multiwan-usage.sh \
               $SRC/bin/multiwan-failover.sh $SRC/bin/multiwan-reconnect.sh /usr/local/sbin/
install -m 755 $SRC/bin/multiwan-autoscale /usr/local/sbin/multiwan-autoscale
install -m 755 $SRC/bin/wanstat $SRC/bin/multiwan-update /usr/local/bin/
ln -sf /usr/local/sbin/multiwan-route.sh /etc/ppp/ip-up.d/50-multiwan
ln -sf /usr/local/sbin/multiwan-route.sh /etc/ppp/ip-down.d/50-multiwan
ln -sf /usr/local/sbin/multiwan-usage.sh /etc/ppp/ip-up.d/60-multiwan-usage
ln -sf /usr/local/sbin/multiwan-usage.sh /etc/ppp/ip-down.d/60-multiwan-usage
install -m 644 $SRC/web/app.py /opt/multiwan/app.py
install -m 644 $SRC/systemd/* /etc/systemd/system/

# ---------- 5) NAT + sysctl ----------
# pppN → mark 100+N (= جدول التوجيه 100+N في multiwan-route.sh)
PPPMARKS=$(for i in $(seq 0 255); do echo "\"ppp$i\" : $((100+i))"; done | paste -sd, -)
cat > /etc/nftables.conf <<EOF
#!/usr/sbin/nft -f
flush ruleset
table ip nat {
  chain postrouting {
    type nat hook postrouting priority 100; policy accept;
    oifname "ppp*" masquerade
  }
}
# ثبات الاتصال على خطه: أول حزمة تختار الخط عبر ECMP، ثم يُعلَّم الاتصال (ct mark = 100+N)
# وكل حزمه التالية من العملاء تُوجَّه بالعلامة لجدول نفس الخط — فلا تنقطع الاتصالات القائمة
# عندما يتصل/ينقطع خط آخر ويُعاد بناء الـECMP
table ip multiwan {
  map ppp2mark {
    type ifname : mark
    elements = { $PPPMARKS }
  }
  chain prerouting {
    type filter hook prerouting priority mangle; policy accept;
    iifname "$LAN_IF" ct mark != 0 meta mark set ct mark
  }
  chain postrouting {
    type filter hook postrouting priority mangle; policy accept;
    oifname "ppp*" ct mark 0 ct mark set oifname map @ppp2mark
  }
}
table inet filter {
  # عناوين خطوط PPPoE الحالية — يملؤها multiwan-route.sh عند كل اتصال/انقطاع
  set pppaddrs { type ipv4_addr; }
  chain input {
    type filter hook input priority 0; policy drop;
    # عناوين الخطوط لا ترد على البنق من أي جهة (الإنترنت أو العملاء)
    ip daddr @pppaddrs icmp type echo-request drop
    ct state established,related accept
    iif lo accept
    # الإدارة والعملاء فقط (ومنها البنق)؛ أي شيء يصل من الإنترنت على عناوين PPPoE يُرفض — حتى البنق
    iifname { "$MGMT_IF", "$LAN_IF" } accept
  }
  chain forward {
    type filter hook forward priority 0; policy drop;
    # MSS clamp قبل أي accept (وإلا لا يُطبَّق): PPPoE MTU 1492 → MSS ≤ 1452
    oifname "ppp*" tcp flags & (syn|rst) == syn tcp option maxseg size set rt mtu
    iifname "ppp*" tcp flags & (syn|rst) == syn tcp option maxseg size > 1452 tcp option maxseg size set 1452
    ct state established,related accept
    iifname "$LAN_IF" oifname "ppp*" accept
  }
}
EOF
cat > /etc/sysctl.d/90-multiwan.conf <<'EOF'
net.ipv4.ip_forward=1
net.ipv4.fib_multipath_hash_policy=1
net.ipv4.conf.all.rp_filter=2
net.ipv4.conf.default.rp_filter=2
net.netfilter.nf_conntrack_max=1048576
# IPv6 معطّل بالكامل (الخطوط والعملاء والإدارة)
net.ipv6.conf.all.disable_ipv6=1
net.ipv6.conf.default.disable_ipv6=1
net.ipv6.conf.lo.disable_ipv6=1
EOF
sysctl --system >/dev/null
nft -f /etc/nftables.conf

# ---------- 6) تشغيل ----------
rm -f /etc/cron.d/pppoe-reconnect /etc/cron.d/pppoe-random-each
systemctl daemon-reload
systemctl enable multiwan-ifnames >/dev/null 2>&1 || true
systemctl enable --now nftables macvlan multiwan-web multiwan-reconcile.timer multiwan-failover.timer multiwan-reconnect.timer multiwan-autoscale >/dev/null 2>&1
systemctl restart nftables macvlan multiwan-web multiwan-autoscale
/usr/local/sbin/multiwan-apply.sh

echo
echo "==> تم. اللوحة: http://${MGMT_IP%/*}:${WEB_PORT:-8080}  ($ADMIN_USER / $ADMIN_PASS)"
echo "    wanstat | journalctl -t multiwan -f"
[ $NEEDREBOOT -eq 1 ] && echo "⚠  تم تبديل الكيرنل — نفّذ: reboot"
exit 0
