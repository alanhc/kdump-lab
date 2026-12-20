#!/usr/bin/env bash
# =============================================================================
# kdump-lab.sh — 在 QEMU 虛擬機裡學 kdump（適合遠端 / 無螢幕主機）
#
# 不需要 host 的 sudo：只用 qemu + KVM（使用者需在 kvm 群組）。
# Guest 是 Ubuntu 24.04 cloud image，透過 serial console 與 SSH 操作。
#
# 用法：  ./kdump-lab.sh <指令>
#   每個指令在執行前都會把「實際要跑的 shell 命令」印出來（以 + 開頭），
#   方便你照著學、之後自己手打。
#
# 建議順序：
#   prepare      下載 cloud image、建立磁碟、SSH key、cloud-init 設定
#   start        背景啟動 VM（首次開機 cloud-init 會安裝 kdump-tools 並重開機）
#   wait         等到 SSH 可以連線、且 cloud-init 跑完
#   status       檢查 kdump 是否就緒（crashkernel、kexec 是否載入）
#   setup-debug  安裝 kernel 除錯符號 (vmlinux) 與 headers（給 crash 工具用）
#   panic        觸發 kernel panic（sysrq-c）→ kdump 擷取 vmcore → 自動重開機
#   oops-module  編譯並載入一個「故意 NULL 指標」的 kernel module 讓它當機
#   list         列出 guest 裡收集到的 dump
#   analyze      用 crash 工具開啟最新的 vmcore（互動式）
#   ssh          SSH 進 guest
#   console      看 serial console log（可看到 panic 與 kdump 過程）
#   stop         關機
#   destroy      刪除 VM 磁碟（保留下載的 base image）
# =============================================================================
set -euo pipefail

# ---------- 可用環境變數覆寫的設定 ----------
LAB_DIR="${LAB_DIR:-$HOME/kdump-lab}"            # 所有 VM 檔案放這
SSH_PORT="${SSH_PORT:-2222}"                     # host:2222 -> guest:22
VM_MEM="${VM_MEM:-4096}"                         # MB；crashkernel 會從中保留一塊
VM_CPUS="${VM_CPUS:-4}"
DISK_SIZE="${DISK_SIZE:-30G}"
IMG_URL="${IMG_URL:-https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img}"
GUEST_USER="ubuntu"
CRASH_VERSION="${CRASH_VERSION:-9.0.3}"           # 從原始碼編的 crash 版本

BASE_IMG="$LAB_DIR/noble-base.img"   # 原始 cloud image（唯讀用）
DISK="$LAB_DIR/disk.qcow2"           # 以 base 為底的 overlay 磁碟（copy-on-write）
SEED="$LAB_DIR/seed.img"             # cloud-init NoCloud 設定碟（vfat, label=cidata）
KEY="$LAB_DIR/id_lab"                # 專用 SSH key
PIDFILE="$LAB_DIR/qemu.pid"
CONSOLE_LOG="$LAB_DIR/console.log"   # guest 的 ttyS0 輸出
MONITOR_SOCK="$LAB_DIR/monitor.sock" # QEMU monitor（可下 system_powerdown 等）

# 印出並執行命令（教學用）
run() { printf '\033[1;36m+ %s\033[0m\n' "$*" >&2; "$@"; }
info() { printf '\033[1;32m==> %s\033[0m\n' "$*" >&2; }
die() { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

SSH_OPTS=(-i "$KEY" -p "$SSH_PORT"
          -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
          -o LogLevel=ERROR -o ConnectTimeout=5)
gssh() { ssh "${SSH_OPTS[@]}" "$GUEST_USER@127.0.0.1" "$@"; }
# 印出並在 guest 執行
grun() { printf '\033[1;35m[guest]$ %s\033[0m\n' "$*" >&2; gssh "$@"; }

is_running() { [[ -f $PIDFILE ]] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; }

# -----------------------------------------------------------------------------
cmd_prepare() {
  run mkdir -p "$LAB_DIR"

  # 1) 下載 Ubuntu 24.04 cloud image（約 600MB，只下載一次）
  if [[ ! -f $BASE_IMG ]]; then
    info "下載 cloud image"
    run wget -O "$BASE_IMG.part" "$IMG_URL"
    run mv "$BASE_IMG.part" "$BASE_IMG"
  fi

  # 2) 建立 overlay 磁碟：寫入只進 disk.qcow2，base image 保持乾淨，壞了可重來
  if [[ ! -f $DISK ]]; then
    info "建立 overlay 磁碟 ($DISK_SIZE)"
    run qemu-img create -f qcow2 -F qcow2 -b "$BASE_IMG" "$DISK" "$DISK_SIZE"
  fi

  # 3) 專用 SSH key（不動你自己的 ~/.ssh）
  [[ -f $KEY ]] || run ssh-keygen -t ed25519 -N '' -f "$KEY" -C kdump-lab

  # 4) cloud-init 設定
  info "產生 cloud-init 設定"
  # instance-id 只在第一次產生：若每次 prepare 都換新的，cloud-init 會以為是新機器，
  # 下次開機重跑全部設定並自動重開機（會打斷正在進行的工作）
  local iid
  iid=$(sed -n 's/^instance-id: //p' "$LAB_DIR/meta-data" 2>/dev/null || true)
  [[ -n $iid ]] || iid="kdump-lab-$(date +%s)"
  cat > "$LAB_DIR/meta-data" <<EOF
instance-id: $iid
local-hostname: kdump-lab
EOF

  cat > "$LAB_DIR/user-data" <<EOF
#cloud-config
users:
  - name: $GUEST_USER
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
    lock_passwd: false
    ssh_authorized_keys:
      - $(cat "$KEY.pub")
# 也設個密碼，SSH 壞掉時可從 serial console 登入
chpasswd:
  expire: false
  users:
    - {name: $GUEST_USER, password: ubuntu, type: text}
ssh_pwauth: false

package_update: true
package_upgrade: true        # 先升到最新 kernel，之後才裝得到對應的 dbgsym/headers
packages:
  - kdump-tools              # kdump 主角：設定 crashkernel、載入 capture kernel、存 vmcore
  - crash                    # 分析 vmcore 的工具
  - makedumpfile             # 壓縮/過濾 vmcore
  - build-essential          # 編譯練習用 kernel module

write_files:
  # 讓 kdump 開啟（Ubuntu 預設就是 1，這裡寫明以便學習）
  - path: /etc/default/kdump-tools.d/lab.conf
    content: |
      USE_KDUMP=1
  # 確保 Oops 會變成 panic，這樣 module 的 NULL deref 也會觸發 kdump
  - path: /etc/sysctl.d/90-kdump-lab.conf
    content: |
      kernel.panic_on_oops = 1
      kernel.sysrq = 1

runcmd:
  # kdump-tools 會放 /etc/default/grub.d/kdump-tools.cfg 加上 crashkernel=...
  - [update-grub]

# 跑完重開機，讓 crashkernel= 生效
power_state:
  mode: reboot
  message: "kdump-lab: rebooting to apply crashkernel="
  condition: true
EOF

  # 5) 做成 NoCloud 設定碟：vfat 檔案系統，volume label 必須是 cidata
  run rm -f "$SEED"
  run truncate -s 2M "$SEED"
  run mkfs.vfat -n CIDATA "$SEED"
  run mcopy -i "$SEED" "$LAB_DIR/user-data" "$LAB_DIR/meta-data" ::

  info "完成。下一步：$0 start"
}

# -----------------------------------------------------------------------------
cmd_start() {
  is_running && die "VM 已在執行 (pid $(cat "$PIDFILE"))"
  [[ -f $DISK ]] || die "先跑 $0 prepare"
  [[ -w /dev/kvm ]] || die "/dev/kvm 不可寫，請把自己加進 kvm 群組"

  info "背景啟動 VM；serial 輸出寫到 $CONSOLE_LOG"
  # 參數說明：
  #  -enable-kvm -cpu host        用硬體虛擬化，快很多
  #  -m / -smp                    記憶體與 CPU 數
  #  -drive ...virtio             系統碟（overlay）
  #  -drive ...seed.img           cloud-init 設定碟
  #  -netdev user,hostfwd=...     使用者模式網路，host:SSH_PORT 轉到 guest:22
  #  -display none                遠端主機沒有螢幕
  #  -serial file:...             guest ttyS0（kernel 訊息、panic、kdump）寫進檔案
  #  -monitor unix:...            QEMU monitor socket，可用來關機/存快照
  #  -daemonize -pidfile          丟到背景
  run qemu-system-x86_64 \
    -name kdump-lab \
    -machine q35,accel=kvm -cpu host \
    -m "$VM_MEM" -smp "$VM_CPUS" \
    -drive file="$DISK",if=virtio,format=qcow2 \
    -drive file="$SEED",if=virtio,format=raw,readonly=on \
    -netdev user,id=n0,hostfwd=tcp:127.0.0.1:"$SSH_PORT"-:22 \
    -device virtio-net-pci,netdev=n0 \
    -display none \
    -serial file:"$CONSOLE_LOG" \
    -monitor unix:"$MONITOR_SOCK",server,nowait \
    -pidfile "$PIDFILE" \
    -daemonize
  info "已啟動。下一步：$0 wait   （第一次會裝套件+重開機，約 3~10 分鐘）"
}

# -----------------------------------------------------------------------------
cmd_wait() {
  info "等待 SSH 連線…（可另開終端機跑 $0 console 看進度）"
  local i
  for i in $(seq 1 180); do
    if gssh true 2>/dev/null; then break; fi
    sleep 5
  done
  gssh true || die "SSH 一直連不上，看看 $CONSOLE_LOG"
  info "SSH OK，等待 cloud-init 完成"
  # 第一次開機 cloud-init 結束後會 reboot，SSH 會短暫斷線，所以重試
  for i in $(seq 1 120); do
    if gssh 'cloud-init status --wait >/dev/null 2>&1; test -f /var/lib/cloud/instance/boot-finished' 2>/dev/null \
       && gssh 'grep -q crashkernel= /proc/cmdline' 2>/dev/null; then
      info "就緒！crashkernel 已生效。下一步：$0 status"
      return 0
    fi
    sleep 5
  done
  die "等太久了；用 $0 ssh 進去看 'cloud-init status --long'"
}

# -----------------------------------------------------------------------------
cmd_status() {
  info "1. 開機參數裡要有 crashkernel=（替 capture kernel 保留記憶體）"
  grun 'cat /proc/cmdline'
  info "2. 實際保留了多少記憶體（Crash kernel 區段）"
  grun 'sudo grep -i "crash kernel" /proc/iomem || true; dmesg 2>/dev/null | grep -i crashkernel || sudo dmesg | grep -i crashkernel'
  info "3. capture kernel 是否已用 kexec 載入（1 = 已載入）"
  grun 'cat /sys/kernel/kexec_crash_loaded'
  info "4. kdump-tools 的整體狀態"
  grun 'sudo kdump-config show'
  info "5. 相關 sysctl"
  grun 'sysctl kernel.panic_on_oops kernel.sysrq kernel.panic'
}

# -----------------------------------------------------------------------------
cmd_setup_debug() {
  info "安裝 debug symbol (含 vmlinux) — crash 必須有它才能解析 vmcore"
  # Ubuntu 的除錯符號放在 ddebs.ubuntu.com
  grun 'sudo apt-get install -y ubuntu-dbgsym-keyring'
  grun 'printf "deb http://ddebs.ubuntu.com %s main restricted universe multiverse\ndeb http://ddebs.ubuntu.com %s-updates main restricted universe multiverse\n" $(lsb_release -cs) $(lsb_release -cs) | sudo tee /etc/apt/sources.list.d/ddebs.list'
  grun 'sudo apt-get update'
  info "下載 linux-image-unsigned-\$(uname -r)-dbgsym（約 1GB+，需要一點時間）"
  if ! grun 'sudo DEBIAN_FRONTEND=noninteractive apt-get install -y linux-image-unsigned-$(uname -r)-dbgsym'; then
    # ddebs.ubuntu.com 常常落後最新 kernel 好幾版；Launchpad 一定有，直接抓 .ddeb
    info "ddebs 鏡像沒有這版，改從 Launchpad 下載"
    info "  1) 用 Launchpad API 查這個 binary 的發佈紀錄  2) 取得檔案 URL  3) wget + dpkg -i"
    grun 'set -e
      PKG=linux-image-unsigned-$(uname -r)-dbgsym
      API=https://api.launchpad.net/devel/ubuntu/+archive/primary
      PUB=$(curl -s "$API?ws.op=getPublishedBinaries&binary_name=$PKG&exact_match=true&status=Published&distro_arch_series=https://api.launchpad.net/devel/ubuntu/$(lsb_release -cs)/amd64" \
            | python3 -c "import json,sys; print(json.load(sys.stdin)[\"entries\"][0][\"self_link\"])")
      URL=$(curl -s "$PUB?ws.op=binaryFileUrls" | python3 -c "import json,sys; print(json.load(sys.stdin)[0])")
      echo "下載: $URL"
      wget --progress=dot:giga -O /tmp/$PKG.ddeb "$URL"
      sudo dpkg -i /tmp/$PKG.ddeb
      rm -f /tmp/$PKG.ddeb'
  fi
  info "安裝對應的 kernel headers（編譯練習 module 用）"
  grun 'sudo DEBIAN_FRONTEND=noninteractive apt-get install -y linux-headers-$(uname -r)'
  grun 'ls -lh /usr/lib/debug/boot/vmlinux-$(uname -r)'

  # Ubuntu 24.04 內建的 crash 8.0.4 對 6.8 kernel 支援不完整：
  # 分析「Oops 造成的 panic」時跑 bt 會 segfault。所以從原始碼編新版。
  info "編譯新版 crash ($CRASH_VERSION)，裝到 /usr/local/bin（會優先於 /usr/bin/crash）"
  grun 'sudo DEBIAN_FRONTEND=noninteractive apt-get install -y git bison flex texinfo g++ libncurses-dev zlib1g-dev libgmp-dev libmpfr-dev liblzo2-dev libsnappy-dev libzstd-dev'
  grun "rm -rf ~/crash-src && git clone --depth 1 -b $CRASH_VERSION https://github.com/crash-utility/crash.git ~/crash-src"
  info "make 會自動下載 gdb 原始碼並一起編譯（約 5~10 分鐘）；lzo/snappy/zstd 讓它能讀各種壓縮格式的 dump"
  grun 'cd ~/crash-src && make -j$(nproc) lzo snappy zstd > ~/crash-build.log 2>&1 || { tail -30 ~/crash-build.log; exit 1; }'
  # 裝完一定要 sync：若接著馬上讓 kernel 當機，沒寫回磁碟的檔案會壞掉/消失
  grun 'sudo install -m 755 ~/crash-src/crash /usr/local/bin/crash && sync && /usr/local/bin/crash --version | grep -m1 crash'
  info "完成。下一步：$0 panic"
}

# -----------------------------------------------------------------------------
warn_no_crash() {
  gssh 'test -x /usr/local/bin/crash' 2>/dev/null \
    || info "⚠ 提醒：新版 crash 尚未安裝（$0 setup-debug），之後分析 Oops dump 時內建 crash 會 segfault"
  # 若有 make/apt 還在跑，當機會把它們寫到一半的檔案弄壞
  if gssh 'pgrep -x make >/dev/null || pgrep -x apt-get >/dev/null' 2>/dev/null; then
    die "guest 裡還有 make/apt-get 在跑，等它結束再讓 kernel 當機"
  fi
  grun 'sync'
}

cmd_panic() {
  warn_no_crash
  info "確認 kdump 已就緒"
  grun 'test "$(cat /sys/kernel/kexec_crash_loaded)" = 1' || die "kdump 還沒載入，先跑 $0 status"
  info "觸發 kernel panic：寫 c 到 /proc/sysrq-trigger"
  info "接下來：kernel panic → kexec 進 capture kernel → makedumpfile 存到 /var/crash → 重開機"
  info "SSH 會斷線，這是正常的。可另開終端機跑 $0 console 觀看"
  # 記下目前的 boot_id，之後用來確認「真的重開機過」
  OLD_BOOT_ID=$(gssh cat /proc/sys/kernel/random/boot_id)
  # 用 nohup + sleep 讓 SSH 先正常返回，再觸發
  grun 'sudo nohup sh -c "sleep 1; echo c > /proc/sysrq-trigger" >/dev/null 2>&1 &' || true
  cmd_wait_reboot
}

# 等 guest 從 crash 重開機回來
cmd_wait_reboot() {
  info "等待 guest 存完 dump 並重開機…"
  local i
  for i in $(seq 1 120); do
    sleep 5
    local id; id=$(gssh cat /proc/sys/kernel/random/boot_id 2>/dev/null) || continue
    if [[ -n $id && $id != "$OLD_BOOT_ID" ]]; then
      info "回來了！（boot_id 已改變 = 確實重開機過）"
      cmd_list
      info "下一步：$0 analyze"
      return 0
    fi
  done
  die "guest 沒回來，看看 $CONSOLE_LOG"
}

# -----------------------------------------------------------------------------
cmd_oops_module() {
  warn_no_crash
  info "在 guest 裡寫一個故意解參考 NULL 的 kernel module"
  gssh 'mkdir -p ~/oops && cat > ~/oops/oops.c' <<'EOF'
// oops.c — 載入時故意 NULL pointer dereference
#include <linux/module.h>
#include <linux/kernel.h>

struct lab_obj { int magic; };

static noinline void lab_do_bad_thing(struct lab_obj *p)
{
	pr_info("kdump-lab: about to dereference %px\n", p);
	p->magic = 0xdead;          /* <-- 這行會 Oops；panic_on_oops=1 → panic → kdump */
}

static int __init lab_init(void)
{
	lab_do_bad_thing(NULL);
	return 0;
}

static void __exit lab_exit(void) { }

module_init(lab_init);
module_exit(lab_exit);
MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("kdump lab: deliberate NULL deref");
EOF
  gssh 'cat > ~/oops/Makefile' <<'EOF'
obj-m += oops.o
KDIR ?= /lib/modules/$(shell uname -r)/build
all:
	$(MAKE) -C $(KDIR) M=$(PWD) modules
clean:
	$(MAKE) -C $(KDIR) M=$(PWD) clean
EOF
  info "編譯 module"
  grun 'cd ~/oops && make'
  info "載入 module → 當機（SSH 會斷線）"
  OLD_BOOT_ID=$(gssh cat /proc/sys/kernel/random/boot_id)
  # 注意用 $HOME 而不是 ~：~ 在 sudo 的 root shell 裡會變成 /root
  # 先 sync！否則剛編好的 oops.ko 還在 page cache，當機後磁碟上就不見了（分析時需要它）
  grun 'sync'
  grun 'sudo nohup sh -c "sleep 1; insmod $HOME/oops/oops.ko" >/dev/null 2>&1 &' || true
  cmd_wait_reboot
  info "分析時可以試（$0 analyze 進去後）："
  cat >&2 <<'EOT'
    bt                                       # exception RIP 會指向 lab_do_bad_thing.constprop.0+N [oops]
    log | tail -40                           # 看 "BUG: kernel NULL pointer dereference" 與 CR2
    mod -s oops /home/ubuntu/oops/oops.ko    # 載入 module 的符號與 debug info
    dis -l lab_do_bad_thing.constprop.0 12   # 反組譯 12 條指令，-l 標出 oops.c 行號；+23 對到第 10 行
EOT
}

# -----------------------------------------------------------------------------
cmd_list() {
  info "/var/crash 底下每次當機一個目錄（以時間命名）"
  grun 'sudo kdump-config status; ls -l /var/crash/; ls -l /var/crash/2*/ 2>/dev/null || true'
}

cmd_analyze() {
  # 明確用新版；Ubuntu 內建的 /usr/bin/crash 8.0.4 在 Oops dump 上跑 bt 會 segfault
  gssh 'test -x /usr/local/bin/crash' \
    || die "找不到 /usr/local/bin/crash（新版 crash 沒裝好或編譯被中斷）。先跑：$0 setup-debug"
  info "用 crash 開最新的 dump。常用指令："
  cat >&2 <<'EOF'
    sys        系統資訊（kernel 版本、panic 原因）
    log        dmesg（panic 前的 kernel log）
    bt         當機那顆 CPU 的 backtrace
    bt -a      所有 CPU 的 backtrace
    ps         當機時的行程列表
    dis -l <func>   反組譯並對應原始碼行
    struct task_struct <addr>   印出結構
    files <pid> / vm <pid>      看某行程的檔案 / 記憶體
    quit       離開
EOF
  # -t 讓 crash 有互動式終端
  printf '\033[1;35m[guest]$ %s\033[0m\n' 'sudo /usr/local/bin/crash /usr/lib/debug/boot/vmlinux-$(uname -r) /var/crash/<最新>/dump.*' >&2
  ssh -t "${SSH_OPTS[@]}" "$GUEST_USER@127.0.0.1" \
    'd=$(ls -td /var/crash/2*/ | head -1); f=$(ls "$d"dump.* | head -1); echo "dump: $f"; sudo /usr/local/bin/crash /usr/lib/debug/boot/vmlinux-$(uname -r) "$f"'
}

# -----------------------------------------------------------------------------
cmd_ssh() { ssh "${SSH_OPTS[@]}" "$GUEST_USER@127.0.0.1" "$@"; }

cmd_console() {
  info "Ctrl-C 離開（不會影響 VM）"
  run tail -n 50 -f "$CONSOLE_LOG"
}

cmd_stop() {
  is_running || { info "VM 沒在跑"; return 0; }
  info "透過 QEMU monitor 送 ACPI 關機"
  run python3 -c "import socket,sys; s=socket.socket(socket.AF_UNIX); s.connect(sys.argv[1]); s.send(b'system_powerdown\n')" "$MONITOR_SOCK"
  local i; for i in $(seq 1 30); do is_running || { info "已關機"; return 0; }; sleep 2; done
  info "沒反應，強制結束"
  run kill "$(cat "$PIDFILE")"
}

cmd_destroy() {
  cmd_stop
  run rm -f "$DISK" "$SEED" "$PIDFILE" "$CONSOLE_LOG" "$MONITOR_SOCK" "$LAB_DIR/user-data" "$LAB_DIR/meta-data"
  info "已刪除 VM 磁碟（base image 與 SSH key 保留）。重來：$0 prepare && $0 start"
}

# -----------------------------------------------------------------------------
usage() { sed -n '2,29p' "$0" | sed 's/^# \{0,1\}//'; }

case "${1:-}" in
  prepare)      cmd_prepare ;;
  start)        cmd_start ;;
  wait)         cmd_wait ;;
  status)       cmd_status ;;
  setup-debug)  cmd_setup_debug ;;
  panic)        cmd_panic ;;
  oops-module)  cmd_oops_module ;;
  list)         cmd_list ;;
  analyze)      cmd_analyze ;;
  ssh)          shift; cmd_ssh "$@" ;;
  console)      cmd_console ;;
  stop)         cmd_stop ;;
  destroy)      cmd_destroy ;;
  *)            usage ;;
esac
