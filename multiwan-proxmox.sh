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
n9PP6ef0c/o5/Zx+Tj+nn/8Yn/8PdNM5twBYAgA=
