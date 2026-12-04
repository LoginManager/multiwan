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
