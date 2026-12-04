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
O/+d/85/579/e7//D8DfR5wAWAIA
