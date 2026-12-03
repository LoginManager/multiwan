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
n/8Hm0AzLwBYAgA=
