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
eD/XVvK8Qxe8r9E5DU69r8GSktkhxtS2XVzUqMi3jIpUdWCMFjEsigeWP9ssZYy6xSbKhfUpEpjH
iNeDbU6nASUMscRPKCnV8Z2ASuK5rYUhYolJ2P8NJu0THCNv5jSwXVJXAWcP27555LY1kOUAO4EU
h2IGr6g90f12HNjYv0ca8BZlCvwXnUYGuwe23J197arkkJ1d0zAkZlrIVjgqGQmLA3H86MLwUSN0
YmmEiC/xp+to2UWzq2hlXo9jzx7XTb4j0idJJhWbBYRU7GhP9oRucTldOK/aB+SrGpZGM/DvKzqM
vhYTAvm0LkyMpIam8gLJVrfjlWV+ujDdjHIrLXynTriJnKi6REjuxPg1gi/NKXzDnMKc94Iss5mT
6mzDhRpnHO4cu0q/NCL7jBRTo9lLekZrkVgCjMVmy5X2ZKVowsPjQM1GWXQnpgxlDMkfeU8K0MMz
XU+ltn7C0u/EMGGXlnzwiL7tmpZ68FB+39XmeQM054KvOXiJT3bzprmeIRJMZ8CZn8kJ0nzOBuvF
N4GEs7UHFoaxDdfnHrQKgRqTEvHZHl42n/3ufE6wVHl/jhpv1n8HQz+EAQ+DEqq8YZC517fu3L92
Y5ucCoDHCFxmDkkPDsVGGMbCC8ySSnltJh5B5gcq7O3hkbW3RyR9bw99O/f2pGUlAWE8yKHbECYk
oP/BANGFt0GuH0HJHRx5/nDAp8Obm6/ubd1/8BBVEJcrlytkExp2canctmRh/4eXn5efl5+Xn5ef
l5+Xn5efl5+Xn5efl5+Xn5efl5+Xn5efl5+Xn5efl5+Xn/++Pv8vXbyX9QCoAgA=
