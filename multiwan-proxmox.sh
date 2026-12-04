#!/bin/bash
# =====================================================================
#  proxmox-deploy.sh — تنصيب MultiWAN كامل على Proxmox بأمر واحد
#
#  يُشغَّل على عقدة Proxmox نفسها (كـ root) وينفّذ كل شيء:
#    1) ينزّل صورة Debian 12 (generic — كيرنل عادي يدعم PPPoE)
#    2) ينشئ VM جديدة: كرت إدارة + كرت LAN للعملاء + كرت لكل مدخل PPPoE (VLAN)
#    3) يضبط cloud-init (IP الإدارة، مفتاح SSH، كلمة السر) ويشغّل الـVM
#    4) يتعرّف على أسماء الكروت داخل الـVM حسب الـMAC ويكتب multiwan.conf و uplinks.csv
#    5) ينسخ المشروع ويشغّل install.sh داخل الـVM ويتأكد أن اللوحة تعمل
#
#  الاستخدام:
#    bash proxmox-deploy.sh            # يسألك عن كل إعداد (Enter = القيمة بين [])
#    bash proxmox-deploy.sh -y         # بدون أسئلة، القيم الافتراضية أو من المتغيرات:
#    VMID=105 MGMT_IP=10.10.60.150/24 MGMT_GW=10.10.60.1 WAN_TAGS="1104 1105 1106" \
#      ADMIN_PASS=MyPass123 bash proxmox-deploy.sh -y
#
#  WAN_TAGS: قائمة المداخل بمسافات. كل عنصر: tag  أو  bridge:tag  أو  bridge:-  (بدون tag)
#     الافتراضي 6 مداخل: "1104 1105 1106 1107 1108 1109"  — أو مثلاً "Fiber02:1104 Fiber03:200"
#  LINES_FILE: (اختياري) ملف CSV على Proxmox بالخطوط  user,pass,mbps,mac,uplink  (السرعة بالميقا)
#
#  أسماء الكروت داخل الـVM تُضبط تلقائياً لتطابق Proxmox: net0 إدارة، net1 LAN، net2.. = wan1..
#  لـVM موجودة (أو بعد إضافة/تعديل كروت في Proxmox):
#    bash proxmox-deploy.sh --ifnames 115
#  تحديث كود MultiWAN داخل VM موجودة (الخطوط والإعدادات تبقى كما هي):
#    bash proxmox-deploy.sh --update 115
# =====================================================================
set -euo pipefail

AUTO=0; MODE=deploy
case "${1:-}" in
  -y|--yes) AUTO=1 ;;
  --ifnames) MODE=ifnames; VMID=${2:-} ;;
  --update) MODE=update; VMID=${2:-} ;;
  -h|--help) sed -n '2,28p' "$0"; exit 0 ;;
  "") ;;
  *) echo "خيار غير معروف: $1 (استخدم -h)"; exit 1 ;;
esac

die()  { echo -e "\n❌ $*" >&2; exit 1; }
step() { echo -e "\n==> $*"; }
[ "$(id -u)" = 0 ] || die "شغّله كـ root على عقدة Proxmox"
command -v qm >/dev/null && command -v pvesm >/dev/null || die "هذا السكربت يعمل على Proxmox VE فقط (لا يوجد qm)"

HERE=$(cd "$(dirname "$0")" && pwd)
REPO_TARBALL=${REPO_TARBALL:-https://github.com/LoginManager/multiwan/archive/refs/heads/${REPO_BRANCH:-main}.tar.gz}
IMG_URL=${IMG_URL:-https://cloud.debian.org/images/cloud/bookworm/latest/debian-12-generic-amd64.qcow2}
IMG_DIR=/var/lib/vz/template/multiwan
IMG=$IMG_DIR/$(basename "$IMG_URL")
KEY=/root/.ssh/multiwan_ed25519

randpass() { head -c 64 /dev/urandom | tr -dc 'A-Za-z0-9' | cut -c1-12; }
ask() {  # ask VAR "السؤال" افتراضي
  local var=$1 q=$2 def=${!1:-$3} ans=""
  if [ $AUTO -eq 0 ]; then read -r -p "  $q [$def]: " ans </dev/tty || true; fi
  printf -v "$var" '%s' "${ans:-$def}"
}

WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
load_src() {  # SRC = مجلد multiwan/ (مضمّن في السكربت، أو بجانبه، أو من GitHub)
  if grep -q '^__MULTIWAN_PAYLOAD__$' "$0" 2>/dev/null; then
    # نسخة الملف الواحد: المشروع مضمّن في آخر هذا السكربت
    mkdir -p "$WORK/src"
    sed '1,/^__MULTIWAN_PAYLOAD__$/d' "$0" | base64 -d | tar -xz -C "$WORK/src" || die "الملفات المضمّنة تالفة"
    SRC=$WORK/src; echo "  (المشروع مضمّن في السكربت)"
  elif [ -f "$HERE/multiwan/install.sh" ]; then SRC=$HERE/multiwan
  elif [ -f "$HERE/install.sh" ] && [ -d "$HERE/bin" ]; then SRC=$HERE
  else
    echo "  تنزيل المشروع من $REPO_TARBALL"
    mkdir -p "$WORK/repo"; curl -fsSL "$REPO_TARBALL" | tar -xz -C "$WORK/repo" --strip-components=1 || die "فشل تنزيل المشروع"
    SRC=$WORK/repo/multiwan
  fi
  [ -f "$SRC/install.sh" ] || die "لم أجد install.sh في $SRC"
  echo "  المصدر: $SRC"
}

# تنفيذ أمر داخل الـVM عبر qemu-guest-agent (يعمل حتى لو الشبكة مقطوعة)؛ stdin يُمرَّر للأمر
gexec() {
  qm guest exec "$VMID" --timeout 300 --pass-stdin 1 -- "$@" | perl -MJSON::PP -0777 -ne '
    binmode STDOUT, ":utf8"; binmode STDERR, ":utf8";
    my $j = decode_json($_); print $j->{"out-data"} // ""; print STDERR $j->{"err-data"} // "";
    exit(defined $j->{exitcode} ? $j->{exitcode} : 1)'
}
agent_wait() { local n; for n in $(seq 1 ${1:-60}); do qm agent "$VMID" ping >/dev/null 2>&1 && return 0; sleep 5; done; return 1; }
# "MAC netN bridge VLANtag" لكل كرت من إعداد Proxmox
ifmap() {
  qm config "$VMID" | sed -n 's/^\(net[0-9]*\): [a-z0-9]*=\([0-9A-Fa-f:]*\),\(.*\)$/\1 \2 \3/p' | while read -r n mac opts; do
    br=$(sed -n 's/.*bridge=\([^,]*\).*/\1/p' <<<"$opts"); tag=$(sed -n 's/.*tag=\([0-9]*\).*/\1/p' <<<"$opts")
    echo "$(tr 'A-F' 'a-f' <<<"$mac") $n $br${tag:+ VLAN$tag}"
  done | sort -V -k2
}
# يسمّي كروت الـVM net0.. حسب Proxmox ويحدّث الإعداد ثم يعيد الإقلاع
apply_ifnames() {
  agent_wait 12 || die "qemu-guest-agent لا يرد في الـVM $VMID — تأكد أنها شغّالة و Options → QEMU Guest Agent مفعّل"
  echo "  الكروت في Proxmox:"; ifmap | sed 's/^/    /'
  ifmap | gexec tee /etc/multiwan/ifnames >/dev/null || die "تعذّر الكتابة داخل الـVM"
  gexec tee /usr/local/sbin/multiwan-ifnames.sh < "$SRC/bin/multiwan-ifnames.sh" >/dev/null
  gexec chmod 755 /usr/local/sbin/multiwan-ifnames.sh </dev/null
  # خدمة تغيّر الأسماء عند كل إقلاع قبل الشبكة (احتياط إن لم تطبّقها udev)
  gexec tee /etc/systemd/system/multiwan-ifnames.service < "$SRC/systemd/multiwan-ifnames.service" >/dev/null
  gexec bash -c 'systemctl daemon-reload && systemctl enable multiwan-ifnames' </dev/null >/dev/null 2>&1 || die "تعذّر تفعيل multiwan-ifnames.service"
  gexec bash /usr/local/sbin/multiwan-ifnames.sh </dev/null | sed 's/^/  │ /' || die "multiwan-ifnames.sh فشل داخل الـVM"
  echo "  إعادة إقلاع الـVM $VMID ..."
  qm reboot "$VMID" --timeout 180 >/dev/null 2>&1 || { qm stop "$VMID" >/dev/null; qm start "$VMID" >/dev/null; }
  sleep 10; agent_wait 60 || die "الـVM لم تعد بعد الإقلاع — افحص الكونسول"
  echo "  الكروت داخل الـVM الآن:"; gexec ip -br link </dev/null | grep -vE '^(lo|mv|ppp)' | sed 's/^/    /'
  local bad; bad=$(ifmap | while read -r mac n _; do gexec cat /sys/class/net/$n/address </dev/null 2>/dev/null | grep -qi "$mac" || echo "$n"; done)
  [ -z "$bad" ] || die "لم تُطبَّق الأسماء: $bad — داخل الـVM: ls /etc/systemd/network/10-multiwan-*"
  echo "  ✓ الأسماء مطابقة لـProxmox"
}

# ---------------- وضع --update: نسخ الكود الجديد وتشغيل install.sh داخل VM موجودة ----------------
if [ "$MODE" = update ]; then
  [[ ${VMID:-} =~ ^[0-9]+$ ]] || die "الاستخدام: bash $0 --update <رقم الـVM>"
  qm config "$VMID" >/dev/null 2>&1 || die "الـVM $VMID غير موجودة على هذه العقدة"
  step "تحديث MultiWAN داخل الـVM $VMID"
  load_src
  agent_wait 12 || die "qemu-guest-agent لا يرد في الـVM $VMID"
  tar -C "$SRC" --exclude=__pycache__ --exclude="*.pyc" -czf - . | base64 | gexec bash -c 'rm -rf /opt/multiwan-src && mkdir -p /opt/multiwan-src && base64 -d | tar -xz -C /opt/multiwan-src' \
    || die "تعذّر نسخ الملفات إلى الـVM"
  echo "  نُسخت الملفات — تشغيل install.sh (الإعدادات في /etc/multiwan لا تُمس)"
  gexec bash -c 'rm -f /var/log/multiwan-install.rc; setsid nohup bash -c "bash /opt/multiwan-src/install.sh > /var/log/multiwan-install.log 2>&1; echo \$? > /var/log/multiwan-install.rc" >/dev/null 2>&1 </dev/null &' </dev/null
  shown=0; rc=""
  for n in $(seq 1 120); do
    sleep 5
    out=$(gexec tail -n +$((shown+1)) /var/log/multiwan-install.log </dev/null 2>/dev/null || true)
    [ -n "$out" ] && { printf '%s\n' "$out" | sed 's/^/  │ /'; shown=$((shown + $(printf '%s\n' "$out" | wc -l))); }
    rc=$(gexec cat /var/log/multiwan-install.rc </dev/null 2>/dev/null || true)
    [ -n "$rc" ] && break
  done
  [ -n "$rc" ] || die "انتهت المهلة — السجل داخل الـVM: /var/log/multiwan-install.log"
  [ "$rc" = 0 ] || die "install.sh فشل (rc=$rc) — السجل داخل الـVM: /var/log/multiwan-install.log"
  echo; echo "✅ تم التحديث. أعد تحميل اللوحة في المتصفح."
  exit 0
fi

# ---------------- وضع --ifnames: ضبط أسماء كروت VM موجودة ----------------
if [ "$MODE" = ifnames ]; then
  [[ ${VMID:-} =~ ^[0-9]+$ ]] || die "الاستخدام: bash $0 --ifnames <رقم الـVM>"
  qm config "$VMID" >/dev/null 2>&1 || die "الـVM $VMID غير موجودة على هذه العقدة"
  step "ضبط أسماء كروت الـVM $VMID لتطابق Proxmox"
  load_src >/dev/null
  apply_ifnames
  echo; echo "✅ تم. افتح اللوحة ← المداخل للتأكد (wan1=net2 ... بتعليق الـVLAN)."
  exit 0
fi

# ---------------- الإعدادات ----------------
DEF_STORAGE=$(pvesm status -content images 2>/dev/null | awk 'NR>1 && $3=="active"{print $1}' | grep -xE 'local-lvm|local-zfs' | head -1 || true)
[ -n "$DEF_STORAGE" ] || DEF_STORAGE=$(pvesm status -content images 2>/dev/null | awk 'NR>1 && $3=="active"{print $1}' | head -1 || true)
DEF_PASS=$(randpass)

echo "======== MultiWAN — إعداد VM جديدة على Proxmox ========"
echo "--- الـVM"
ask VMID        "رقم الـVM"                             "$(pvesh get /cluster/nextid 2>/dev/null || echo 105)"
ask VM_NAME     "اسم الـVM"                             multiwan
ask STORAGE     "التخزين (للقرص و cloud-init)"           "${DEF_STORAGE:-local-lvm}"
ask CORES       "عدد الأنوية"                           4
ask MEMORY      "الذاكرة MB"                            2048
ask DISK        "حجم القرص"                             8G
echo "--- كرت الإدارة (net0)"
ask MGMT_BRIDGE "bridge الإدارة"                        vmbr0
ask MGMT_TAG    "VLAN tag للإدارة (فارغ = بدون)"        ""
ask MGMT_IP     "IP الإدارة/الماسك"                     10.10.60.150/24
ask MGMT_GW     "Gateway الإدارة (للتثبيت فقط)"         10.10.60.1
ask DNS         "DNS"                                   8.8.8.8
echo "--- كرت العملاء LAN (net1)"
ask LAN_BRIDGE  "bridge الـLAN"                         Fiber02
ask LAN_TAG     "VLAN tag للـLAN (فارغ = بدون)"         121
ask LAN_IP      "IP الـVM على شبكة العملاء (gateway لهم)" 192.168.121.1/24
echo "--- مداخل PPPoE (net2 ...)"
ask WAN_BRIDGE  "bridge الافتراضي للمداخل"              Fiber02
ask WAN_TAGS    "VLAN tags للمداخل (بمسافات، واحد لكل WAN)" "1104 1105 1106 1107 1108 1109"
echo "--- الدخول"
ask WEB_PORT    "منفذ اللوحة"                           8080
ask ADMIN_USER  "مستخدم اللوحة"                         admin
ask ADMIN_PASS  "كلمة سر اللوحة"                        "$DEF_PASS"
ask ROOT_PASS   "كلمة سر root للـVM (SSH/Console)"      "$ADMIN_PASS"
ask LINES_FILE  "ملف الخطوط CSV (فارغ = تضيفها من اللوحة)" ""

# ---------------- التحقق ----------------
step "التحقق من الإعدادات"
IPRE='^([0-9]{1,3}\.){3}[0-9]{1,3}'
[[ $VMID =~ ^[0-9]+$ ]] && [ "$VMID" -ge 100 ] || die "رقم VM غير صالح: $VMID"
if ls /etc/pve/nodes/*/qemu-server/$VMID.conf >/dev/null 2>&1 || ls /etc/pve/nodes/*/lxc/$VMID.conf >/dev/null 2>&1; then
  die "الرقم $VMID مستخدم مسبقاً — اختر رقماً آخر"
fi
pvesm status -storage "$STORAGE" >/dev/null 2>&1 || die "التخزين $STORAGE غير موجود"
[[ $MGMT_IP =~ $IPRE/[0-9]{1,2}$ ]] || die "IP الإدارة يجب أن يكون بالشكل 10.10.60.150/24"
[[ $LAN_IP  =~ $IPRE/[0-9]{1,2}$ ]] || die "IP الـLAN يجب أن يكون بالشكل 192.168.121.1/24"
[[ $MGMT_GW =~ $IPRE$ ]] || die "Gateway غير صالح: $MGMT_GW"
for p in "$ADMIN_PASS" "$ROOT_PASS"; do [[ $p =~ ^[A-Za-z0-9._@%+=-]{6,}$ ]] || die "كلمة السر: 6 أحرف على الأقل، حروف/أرقام و . _ @ % + = - فقط"; done
[[ $ADMIN_USER =~ ^[A-Za-z0-9._-]+$ ]] || die "اسم المستخدم غير صالح"
for t in $MGMT_TAG $LAN_TAG; do [[ $t =~ ^[0-9]+$ ]] || die "VLAN tag غير صالح: $t"; done
[ -z "$LINES_FILE" ] || [ -f "$LINES_FILE" ] || die "ملف الخطوط غير موجود: $LINES_FILE"
brok() { ip link show "$1" >/dev/null 2>&1 || die "الـbridge '$1' غير موجود على هذه العقدة"; }
brok "$MGMT_BRIDGE"; brok "$LAN_BRIDGE"

# المداخل: bridge + tag لكل واحد
WAN_BR=(); WAN_TG=()
for w in $WAN_TAGS; do
  if [[ $w == *:* ]]; then b=${w%%:*}; t=${w#*:}; else b=$WAN_BRIDGE; t=$w; fi
  [ "$t" = "-" ] && t=""
  [ -z "$t" ] || [[ $t =~ ^[0-9]+$ ]] || die "VLAN tag غير صالح للمدخل: $w"
  brok "$b"; WAN_BR+=("$b"); WAN_TG+=("$t")
done
[ ${#WAN_BR[@]} -ge 1 ] || die "حدد مدخلاً واحداً على الأقل في WAN_TAGS"
MIP=${MGMT_IP%/*}
ping -c1 -W1 "$MIP" >/dev/null 2>&1 && die "العنوان $MIP يرد على ping — مستخدم من جهاز آخر"

echo "  VM $VMID ($VM_NAME) على $STORAGE — ${CORES} أنوية، ${MEMORY}MB، قرص $DISK"
echo "  net0 إدارة : $MGMT_BRIDGE${MGMT_TAG:+ tag=$MGMT_TAG}  $MGMT_IP  gw $MGMT_GW"
echo "  net1 LAN   : $LAN_BRIDGE${LAN_TAG:+ tag=$LAN_TAG}  $LAN_IP"
for k in "${!WAN_BR[@]}"; do echo "  net$((k+2)) wan$((k+1)) : ${WAN_BR[$k]}${WAN_TG[$k]:+ tag=${WAN_TG[$k]}}"; done
if [ $AUTO -eq 0 ]; then
  read -r -p "متابعة؟ [Y/n]: " ok </dev/tty || true
  case "${ok:-y}" in y|Y|yes|نعم|ن) ;; *) echo "أُلغي."; exit 1 ;; esac
fi

# ---------------- مصدر المشروع ----------------
step "تجهيز ملفات المشروع"
load_src

# ---------------- صورة Debian ----------------
step "صورة Debian 12"
mkdir -p "$IMG_DIR"
if [ ! -s "$IMG" ]; then
  echo "  تنزيل $IMG_URL"
  curl -fL --progress-bar -o "$IMG.part" "$IMG_URL" || die "فشل تنزيل الصورة"
  sums=$(curl -fsSL "$(dirname "$IMG_URL")/SHA512SUMS" 2>/dev/null | awk -v f="$(basename "$IMG")" '$2==f{print $1}' || true)
  if [ -n "$sums" ]; then
    [ "$(sha512sum "$IMG.part" | cut -d' ' -f1)" = "$sums" ] || { rm -f "$IMG.part"; die "الصورة تالفة (SHA512 لا يطابق) — أعد التشغيل"; }
    echo "  SHA512 ✓"
  fi
  mv "$IMG.part" "$IMG"
else echo "  موجودة: $IMG"; fi

# ---------------- مفتاح SSH ----------------
[ -f $KEY ] || ssh-keygen -q -t ed25519 -N "" -C "multiwan-deploy" -f $KEY
SSHO=(-i $KEY -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=5 -o ServerAliveInterval=10)
vssh() { ssh "${SSHO[@]}" debian@"$MIP" "$@"; }      # يمرّر stdin (للنسخ)
vrun() { ssh -n "${SSHO[@]}" debian@"$MIP" "$@"; }   # أوامر فقط — لا يأكل stdin

# ---------------- إنشاء الـVM ----------------
step "إنشاء VM $VMID"
nic() { echo "virtio,bridge=$1,firewall=0${2:+,tag=$2}"; }
NETS=(--net0 "$(nic "$MGMT_BRIDGE" "$MGMT_TAG")" --net1 "$(nic "$LAN_BRIDGE" "$LAN_TAG")")
for k in "${!WAN_BR[@]}"; do NETS+=(--net$((k+2)) "$(nic "${WAN_BR[$k]}" "${WAN_TG[$k]}")"); done

qm create "$VMID" --name "$VM_NAME" --ostype l26 --cpu host --cores "$CORES" --memory "$MEMORY" \
  --scsihw virtio-scsi-single --agent enabled=1 --onboot 1 --serial0 socket --vga serial0 "${NETS[@]}"
CREATED=1
cleanup_vm() { if [ "${CREATED:-0}" = 1 ]; then echo "  (الـVM $VMID بقيت للفحص — لحذفها: qm stop $VMID; qm destroy $VMID --purge)"; fi; }
trap 'cleanup_vm; rm -rf "$WORK"' EXIT

if ! qm set "$VMID" --scsi0 "$STORAGE:0,import-from=$IMG,discard=on,ssd=1,iothread=1" >/dev/null 2>&1; then
  echo "  import-from غير مدعوم — استخدام importdisk"
  qm importdisk "$VMID" "$IMG" "$STORAGE" >/dev/null
  disk=$(qm config "$VMID" | sed -n 's/^unused0: //p')
  qm set "$VMID" --scsi0 "$disk,discard=on,ssd=1,iothread=1" >/dev/null
fi
qm resize "$VMID" scsi0 "$DISK" >/dev/null
qm set "$VMID" --ide2 "$STORAGE:cloudinit" --boot order=scsi0 \
  --ciuser debian --cipassword "$ROOT_PASS" --sshkeys $KEY.pub \
  --ipconfig0 "ip=$MGMT_IP,gw=$MGMT_GW" --nameserver "$DNS" >/dev/null
echo "  تم الإنشاء"

step "تشغيل الـVM وانتظار SSH (حتى 5 دقائق)"
qm start "$VMID"
for n in $(seq 1 60); do vrun true 2>/dev/null && break; [ "$n" = 60 ] && die "الـVM لم ترد على SSH على $MIP — افحص الكونسول: qm terminal $VMID"; sleep 5; echo -n "."; done
echo " ✓"
vrun "sudo cloud-init status --wait >/dev/null 2>&1 || true"

# ---------------- أسماء الكروت داخل الـVM حسب الـMAC ----------------
step "التعرّف على الكروت"
VM_IFS=$(vrun 'for d in /sys/class/net/*; do echo "$(basename $d) $(cat $d/address)"; done')
ifname() {
  local mac; mac=$(qm config "$VMID" | sed -n "s/^net$1: [a-z0-9]*=\([0-9A-Fa-f:]*\),.*/\1/p" | tr 'A-F' 'a-f')
  awk -v m="$mac" '$2==m{print $1}' <<<"$VM_IFS"
}
MGMT_IF=$(ifname 0); LAN_IF=$(ifname 1)
[ -n "$MGMT_IF" ] && [ -n "$LAN_IF" ] || die "تعذّر تحديد أسماء الكروت داخل الـVM"
UPLINKS=""
for k in "${!WAN_BR[@]}"; do
  i=$(ifname $((k+2))); [ -n "$i" ] || die "تعذّر تحديد كرت net$((k+2))"
  UPLINKS+="wan$((k+1)),$i,${WAN_BR[$k]} VLAN${WAN_TG[$k]:-none}"$'\n'
done
echo "  إدارة=$MGMT_IF  LAN=$LAN_IF"; printf '%s' "$UPLINKS" | sed 's/^/  مدخل: /'

# ---------------- ملفات الإعداد ----------------
step "كتابة الإعدادات ونسخ المشروع"
vrun "sudo mkdir -p /etc/multiwan && sudo chmod 700 /etc/multiwan"
vssh "sudo tee /etc/multiwan/multiwan.conf >/dev/null" <<EOF
# /etc/multiwan/multiwan.conf — مولّد بواسطة proxmox-deploy.sh ($(date '+%F %T'))
# كرت الإدارة (net0 / $MGMT_BRIDGE)
MGMT_IF=$MGMT_IF
MGMT_IP=$MGMT_IP
# gateway مؤقت على الإدارة لتثبيت الحزم فقط
TMP_GW=$MGMT_GW
# كرت الخروج للعملاء (net1 / $LAN_BRIDGE${LAN_TAG:+ tag $LAN_TAG})
LAN_IF=$LAN_IF
LAN_IP=$LAN_IP
DNS=$DNS
WEB_PORT=$WEB_PORT
ADMIN_USER=$ADMIN_USER
ADMIN_PASS=$ADMIN_PASS
EOF
printf '%s' "$UPLINKS" | vssh "sudo tee /etc/multiwan/uplinks.csv >/dev/null"
if [ -n "$LINES_FILE" ]; then tr -d '\r' < "$LINES_FILE" | { grep . || true; } | vssh "sudo tee /etc/multiwan/lines.csv >/dev/null"
else vrun "sudo truncate -s0 /etc/multiwan/lines.csv"; fi
echo "root:$ROOT_PASS" | vssh "sudo chpasswd"
tar -C "$SRC" --exclude=__pycache__ --exclude="*.pyc" -czf - . | vssh "sudo rm -rf /opt/multiwan-src && sudo mkdir -p /opt/multiwan-src && sudo tar -xzf - -C /opt/multiwan-src"
echo "  ✓"

# ---------------- التثبيت داخل الـVM ----------------
# يعمل في الخلفية داخل الـVM حتى لا ينقطع إذا أُعيد ضبط الشبكة أثناء التثبيت
step "تشغيل install.sh داخل الـVM (عدة دقائق)"
vrun "sudo rm -f /var/log/multiwan-install.rc; sudo setsid nohup bash -c 'bash /opt/multiwan-src/install.sh > /var/log/multiwan-install.log 2>&1; echo \$? > /var/log/multiwan-install.rc' >/dev/null 2>&1 < /dev/null &"
shown=0; rc=""
for n in $(seq 1 240); do
  sleep 5
  out=$(vrun "sudo tail -n +$((shown+1)) /var/log/multiwan-install.log 2>/dev/null" 2>/dev/null || true)
  [ -n "$out" ] && { printf '%s\n' "$out" | sed 's/^/  │ /'; shown=$((shown + $(printf '%s\n' "$out" | wc -l))); }
  rc=$(vrun "sudo cat /var/log/multiwan-install.rc 2>/dev/null" 2>/dev/null || true)
  [ -n "$rc" ] && break
done
[ -n "$rc" ] || die "انتهت المهلة — السجل داخل الـVM: /var/log/multiwan-install.log"
[ "$rc" = 0 ] || die "install.sh فشل (rc=$rc) — السجل: ssh -i $KEY debian@$MIP sudo cat /var/log/multiwan-install.log"

if vrun "uname -r" | grep -q cloud; then
  step "إعادة إقلاع لتفعيل الكيرنل الجديد"
  vrun "sudo systemctl reboot" || true; sleep 15
  for n in $(seq 1 60); do vrun true 2>/dev/null && break; sleep 5; done
fi

# ---------------- أسماء الكروت = أسماء Proxmox ----------------
step "تسمية الكروت net0, net1, ... لتطابق Proxmox"
apply_ifnames
MGMT_IF=net0; LAN_IF=net1
UPLINKS=$(gexec cat /etc/multiwan/uplinks.csv </dev/null)$'\n'

# ---------------- التحقق ----------------
step "التحقق من اللوحة"
code=000
for n in $(seq 1 12); do
  code=$(curl -s -o /dev/null -w '%{http_code}' -u "$ADMIN_USER:$ADMIN_PASS" "http://$MIP:$WEB_PORT/" || true)
  [ "$code" = 200 ] && break; sleep 5
done
[ "$code" = 200 ] && echo "  اللوحة تعمل ✓" || echo "  ⚠ اللوحة لم ترد (HTTP $code) — افحص: ssh root@$MIP journalctl -u multiwan-web -n 30"
CREATED=0

INFO=/root/multiwan-vm$VMID.txt
cat > "$INFO" <<EOF
MultiWAN VM $VMID ($VM_NAME) — $(date '+%F %T')
اللوحة : http://$MIP:$WEB_PORT   المستخدم: $ADMIN_USER   كلمة السر: $ADMIN_PASS
SSH    : ssh root@$MIP   (كلمة السر: $ROOT_PASS)   أو: ssh -i $KEY debian@$MIP
الكروت : إدارة=$MGMT_IF  LAN=$LAN_IF ($LAN_IP)
$(printf '%s' "$UPLINKS" | sed 's/^/مدخل  : /')
EOF
chmod 600 "$INFO"
echo
echo "================ ✅ تم ================"
cat "$INFO"
echo
echo "الخطوة التالية: افتح اللوحة وأضف خطوط PPPoE (أو ارفع ملف Excel/CSV)."
echo "العملاء: gateway = ${LAN_IP%/*} على VLAN ${LAN_TAG:-بدون tag}."
echo "حُفظت هذه المعلومات في $INFO"
exit 0
__MULTIWAN_PAYLOAD__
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
/wGqt7jcAKgCAA==
