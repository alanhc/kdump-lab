# kdump 學習實驗室（QEMU，遠端主機適用）

用一支腳本 `kdump-lab.sh` 在 QEMU/KVM 虛擬機裡完整走一遍 kdump：
**設定 crashkernel → 讓 kernel 當機 → 擷取 vmcore → 用 crash 分析**。

- 不需要 host 的 sudo（只要你在 `kvm` 群組，且 `/dev/kvm` 可寫）
- 不需要螢幕：VM 用 `-display none`，靠 serial log + SSH 操作，適合 SSH 進來的遠端主機
- Guest：Ubuntu 24.04 cloud image，所有檔案在 `~/kdump-lab/`
- 每個步驟都會把實際執行的命令印出來：
  - 青色 `+ ...` = 在 **host** 上跑的命令
  - 紫色 `[guest]$ ...` = 透過 SSH 在 **guest** 裡跑的命令

---

## 0. kdump 是什麼？（30 秒版）

```
 正常 kernel (第一個)                         capture kernel (第二個)
┌──────────────────────────┐   panic!   ┌───────────────────────────┐
│ 開機時 crashkernel=512M  │ ────────▶  │ 跑在那 512M 預留記憶體裡  │
│ 預留一塊記憶體；         │   kexec    │ 舊 kernel 的記憶體 =      │
│ kexec -p 預先把第二個    │  (不經過   │   /proc/vmcore            │
│ kernel 載入那塊記憶體    │   BIOS)    │ makedumpfile 存成檔案     │
└──────────────────────────┘            │ → /var/crash/<時間>/      │
                                        │ → 重開機                  │
                                        └───────────────────────────┘
之後：crash vmlinux(含除錯符號) dump.xxx  → 事後驗屍
```

---

## 1. 前置需求（host）

```bash
ls -l /dev/kvm                 # 要存在
id | grep kvm                  # 你要在 kvm 群組
which qemu-system-x86_64 qemu-img wget mkfs.vfat mcopy ssh python3
# Ubuntu 缺的話：sudo apt install qemu-system-x86 qemu-utils dosfstools mtools
```

---

## 2. 一步一步跑

### 步驟 1：`./kdump-lab.sh prepare` — 準備 VM 檔案

實際做的事：

```bash
mkdir -p ~/kdump-lab

# 下載 Ubuntu 24.04 cloud image（只下載一次）
wget -O ~/kdump-lab/noble-base.img \
  https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img

# 建立 overlay 磁碟：寫入只進 disk.qcow2，base image 不動，壞了刪掉重來即可
qemu-img create -f qcow2 -F qcow2 -b ~/kdump-lab/noble-base.img ~/kdump-lab/disk.qcow2 30G

# 實驗專用 SSH key（不碰你的 ~/.ssh）
ssh-keygen -t ed25519 -N '' -f ~/kdump-lab/id_lab

# 產生 cloud-init 的 user-data / meta-data，然後打包成「NoCloud 設定碟」
# 規則：vfat 檔案系統、volume label = CIDATA，cloud-init 開機時會自動讀
truncate -s 2M ~/kdump-lab/seed.img
mkfs.vfat -n CIDATA ~/kdump-lab/seed.img
mcopy -i ~/kdump-lab/seed.img ~/kdump-lab/user-data ~/kdump-lab/meta-data ::
```

`user-data` 的重點（可以打開 `~/kdump-lab/user-data` 看全文）：

| 設定 | 目的 |
|---|---|
| `package_upgrade: true` | 先升到最新 kernel，之後才找得到同版本的除錯符號 |
| `packages: kdump-tools` | 會自動放 `/etc/default/grub.d/kdump-tools.cfg` 加上 `crashkernel=` |
| `packages: crash makedumpfile build-essential` | 分析工具、dump 壓縮工具、編譯 module |
| `kernel.panic_on_oops = 1` | Oops（例如 NULL deref）直接升級為 panic → 才會觸發 kdump |
| `kernel.sysrq = 1` | 允許 `echo c > /proc/sysrq-trigger` |
| `runcmd: update-grub` + `power_state: reboot` | 讓 `crashkernel=` 寫進 grub 並重開機生效 |

### 步驟 2：`./kdump-lab.sh start` — 背景開機

```bash
qemu-system-x86_64 \
  -name kdump-lab \
  -machine q35,accel=kvm -cpu host \
  -m 4096 -smp 4 \
  -drive file=$HOME/kdump-lab/disk.qcow2,if=virtio,format=qcow2 \
  -drive file=$HOME/kdump-lab/seed.img,if=virtio,format=raw,readonly=on \
  -netdev user,id=n0,hostfwd=tcp:127.0.0.1:2222-:22 \
  -device virtio-net-pci,netdev=n0 \
  -display none \
  -serial file:$HOME/kdump-lab/console.log \
  -monitor unix:$HOME/kdump-lab/monitor.sock,server,nowait \
  -pidfile $HOME/kdump-lab/qemu.pid -daemonize
```

| 參數 | 意義 |
|---|---|
| `-machine q35,accel=kvm -cpu host` | 用 KVM 硬體加速，CPU 特性跟 host 一樣 |
| `-m 4096 -smp 4` | 4GB RAM、4 vCPU（crashkernel 會從 RAM 預留 512M） |
| 第一個 `-drive` | 系統碟（overlay qcow2） |
| 第二個 `-drive` | cloud-init 設定碟 seed.img（唯讀） |
| `-netdev user,hostfwd=tcp:127.0.0.1:2222-:22` | 使用者模式網路，不用 root；host 的 2222 轉到 guest 22，只綁 localhost |
| `-display none` | 遠端主機沒螢幕 |
| `-serial file:...` | guest 的 ttyS0 寫進檔案，panic 與 kdump 過程都看得到 |
| `-monitor unix:...` | QEMU monitor socket，可送 `system_powerdown`、`info status` 等 |
| `-pidfile ... -daemonize` | 丟到背景，記下 PID |

> 你 SSH 斷線 VM 也不會停（`-daemonize`）。

### 步驟 3：`./kdump-lab.sh wait` — 等 cloud-init 跑完

第一次開機會 `apt upgrade` + 裝套件 + 重開機，約 3–10 分鐘。腳本會反覆嘗試：

```bash
ssh -i ~/kdump-lab/id_lab -p 2222 ubuntu@127.0.0.1 'cloud-init status --wait'
ssh -i ~/kdump-lab/id_lab -p 2222 ubuntu@127.0.0.1 'grep crashkernel= /proc/cmdline'
```

想看進度：另開一個終端機跑 `./kdump-lab.sh console`（= `tail -f ~/kdump-lab/console.log`）。

### 步驟 4：`./kdump-lab.sh status` — 確認 kdump 就緒 ⭐ 重要觀念

| guest 指令 | 該看到什麼 | 意義 |
|---|---|---|
| `cat /proc/cmdline` | `crashkernel=2G-4G:320M,4G-32G:512M,...` | 依 RAM 大小決定預留量 |
| `sudo grep -i "crash kernel" /proc/iomem` | `5f000000-7effffff : Crash kernel` | 實際被預留的實體記憶體範圍 |
| `sudo dmesg \| grep crashkernel` | `crashkernel reserved: ... (512 MB)` | 開機時預留成功 |
| `cat /sys/kernel/kexec_crash_loaded` | `1` | 第二個 kernel 已經用 `kexec -p` 載入 |
| `sudo kdump-config show` | `current state: ready to kdump` | 也會印出實際的 `kexec -p` 命令 |

`kdump-config show` 印出的 kexec 命令值得細看，capture kernel 的開機參數有：
`nr_cpus=1`（只用一顆 CPU 省記憶體）、`reset_devices`（重置硬體）、`irqpoll`、
`systemd.unit=kdump-tools-dump.service`（開機後只做「存 dump」這件事）。

### 步驟 5：`./kdump-lab.sh setup-debug` — 安裝除錯符號 + 新版 crash

crash 需要「**有除錯符號的 vmlinux**」，一般的 `/boot/vmlinuz` 是壓縮過、沒符號的。

```bash
# guest 內：
sudo apt-get install -y ubuntu-dbgsym-keyring
echo "deb http://ddebs.ubuntu.com noble main restricted universe multiverse
deb http://ddebs.ubuntu.com noble-updates main restricted universe multiverse" \
  | sudo tee /etc/apt/sources.list.d/ddebs.list
sudo apt-get update
sudo apt-get install -y linux-image-unsigned-$(uname -r)-dbgsym
```

> ⚠️ **實測踩到的坑 1**：`ddebs.ubuntu.com` 常常落後最新 kernel 好幾版（實測：鏡像只到 6.8.0-149，guest 跑 6.8.0-155），
> 也常回 503。腳本會自動 fallback 到 Launchpad：
> ```bash
> PKG=linux-image-unsigned-$(uname -r)-dbgsym
> # 1) 查發佈紀錄 → 2) 取得 .ddeb 下載網址 → 3) 下載安裝
> curl "https://api.launchpad.net/devel/ubuntu/+archive/primary?ws.op=getPublishedBinaries&binary_name=$PKG&exact_match=true&status=Published&distro_arch_series=https://api.launchpad.net/devel/ubuntu/noble/amd64"
> curl "<上一步的 self_link>?ws.op=binaryFileUrls"
> wget -O /tmp/$PKG.ddeb "<網址>" && sudo dpkg -i /tmp/$PKG.ddeb
> ```
> 裝好後 vmlinux 在 `/usr/lib/debug/boot/vmlinux-$(uname -r)`（約 400MB）。

> ⚠️ **實測踩到的坑 2**：Ubuntu 24.04 附的 `crash 8.0.4` 分析「Oops 引起的 panic」時，`bt` 會直接 segfault。
> 所以腳本從原始碼編 crash 9.0.3，裝到 `/usr/local/bin/crash`：
> ```bash
> sudo apt-get install -y git bison flex texinfo g++ libncurses-dev zlib1g-dev \
>      libgmp-dev libmpfr-dev liblzo2-dev libsnappy-dev libzstd-dev
> git clone --depth 1 -b 9.0.3 https://github.com/crash-utility/crash.git ~/crash-src
> cd ~/crash-src && make -j$(nproc) lzo snappy zstd   # 會自動下載並編 gdb
> sudo install -m 755 crash /usr/local/bin/crash
> ```

### 步驟 6：`./kdump-lab.sh panic` — 第一次當機（sysrq）

```bash
# guest 內（腳本用 nohup + sleep 1，讓 SSH 先正常返回再觸發）：
echo c | sudo tee /proc/sysrq-trigger
```

接著發生的事（`./kdump-lab.sh console` 可以看到）：

1. `Kernel panic - not syncing: sysrq triggered crash`
2. kexec 直接跳進 capture kernel（不經 BIOS，所以很快）
3. `kdump-tools: running makedumpfile -F -c -d 31 /proc/vmcore | compress > /var/crash/<時間>/dump-incomplete`
   - `-c` 壓縮、`-d 31` 過濾掉 free / cache / zero / user page，只留 kernel 需要的
4. `saved vmcore in /var/crash/<時間>` → 重開機

腳本在觸發前記下 `/proc/sys/kernel/random/boot_id`，重連後比對，**確定真的重開過**才算完成。

### 步驟 7：`./kdump-lab.sh list` / `./kdump-lab.sh analyze` — 驗屍

```bash
ls -l /var/crash/                  # 每次當機一個目錄：202612200901/
ls -l /var/crash/202612200901/     # dmesg.<時間>（當機前的 log）、dump.<時間>（vmcore）
sudo /usr/local/bin/crash /usr/lib/debug/boot/vmlinux-$(uname -r) /var/crash/202612200901/dump.202612200901   # 用新版，不要用 /usr/bin/crash
```

crash 裡常用指令：

| 指令 | 用途 |
|---|---|
| `sys` | 總覽：kernel 版本、uptime、**PANIC 原因** |
| `log` | 當機前的 dmesg |
| `bt` | 當機那個 task 的 backtrace（最常用） |
| `bt -a` | 所有 CPU 的 backtrace |
| `ps` | 當機時所有行程，`>` 標記正在 CPU 上跑的 |
| `dis -l <函式>` | 反組譯並對應原始碼行號 |
| `struct task_struct <位址>` | 依型別印出記憶體內容 |
| `mod` / `mod -s <名> <.ko>` | 列出 module / 載入某 module 的符號 |
| `files <pid>`、`vm <pid>` | 某行程開的檔案、記憶體映射 |

實測 sysrq 那次的 `bt`：
```
PANIC: "Kernel panic - not syncing: sysrq triggered crash"
PID: 6660  COMMAND: "sh"
 #2 panic
 #3 sysrq_handle_crash
 #4 __handle_sysrq
 #5 write_sysrq_trigger      ← 寫 /proc/sysrq-trigger
 #7 vfs_write
 ...
```

### 步驟 8：`./kdump-lab.sh oops-module` — 自己寫一個會當機的 driver

腳本在 guest 建立 `~/oops/oops.c`：

```c
static noinline void lab_do_bad_thing(struct lab_obj *p)
{
	p->magic = 0xdead;   /* p == NULL → page fault → Oops → (panic_on_oops) → kdump */
}
static int __init lab_init(void) { lab_do_bad_thing(NULL); return 0; }
```

```bash
cd ~/oops && make                 # 用 /lib/modules/$(uname -r)/build 編譯
sync                              # ← 一定要！否則 oops.ko 還在 page cache，當機後就不見了
sudo insmod ~/oops/oops.ko        # 當機
```

> ⚠️ **實測踩到的坑 3**：沒 `sync` 的話，重開機後 `oops.ko` 消失（ext4 延遲寫入），`mod -s` 就讀不到。
> ⚠️ **坑 4**：module 函式不要叫 `oops_init` / `oops_exit`，kernel 已經有同名函式（`include/linux/panic.h`），編譯會失敗。
> ⚠️ **坑 5**：腳本用 `sudo sh -c "insmod $HOME/..."` 而不是 `~/...`，因為 `~` 在 root shell 會變成 `/root`。

分析（新版 crash 實測輸出）：
```
crash> bt
PID: 1664  COMMAND: "insmod"
 #3 oops_end
 #4 page_fault_oops
 #7 asm_exc_page_fault
    [exception RIP: lab_do_bad_thing.constprop.0+23]     ← 就是這裡
    RDI: 0000000000000000                                ← 參數 p = NULL
 #8 _MODULE_INIT_TEXT_START_oops [oops]
 #9 do_one_initcall
#10 do_init_module
#11 load_module                                          ← insmod 載入流程

crash> log | tail -40                     # BUG: kernel NULL pointer dereference, address: 0000000000000000
crash> mod -s oops /home/ubuntu/oops/oops.ko
crash> dis -l lab_do_bad_thing.constprop.0 12
/home/ubuntu/oops/oops.c: 9
0xffffffffc0947022 <lab_do_bad_thing.constprop.0+18>:	call   0xffffffff985b8d80 <_printk>
/home/ubuntu/oops/oops.c: 10
0xffffffffc0947027 <lab_do_bad_thing.constprop.0+23>:	movl   $0xdead,0x0     ← 寫入位址 0 = 當機點，oops.c 第 10 行
```
（`dis -l` 不加數量時這個版本只印一行，所以加 `12` 指定指令數。）
（`.constprop.0` 是 GCC 做 constant propagation 產生的函式副本名稱，因為參數永遠是 NULL。）

---

## 3. 其他指令

```bash
./kdump-lab.sh ssh               # 進 guest（等同 ssh -i ~/kdump-lab/id_lab -p 2222 ubuntu@127.0.0.1）
./kdump-lab.sh ssh 'uname -r'    # 在 guest 跑單一指令
./kdump-lab.sh console           # 看 serial log（Ctrl-C 離開，不影響 VM）
./kdump-lab.sh stop              # 透過 QEMU monitor 送 system_powerdown（ACPI 關機）
./kdump-lab.sh destroy           # 刪 VM 磁碟（保留 base image 跟 key），之後可 prepare 重來
```

SSH 壞掉時：serial console 可以用帳號 `ubuntu` / 密碼 `ubuntu` 登入（需要互動式 serial，
可把 `-serial file:...` 改成 `-serial mon:stdio` 前景執行）。

環境變數可覆寫：`LAB_DIR`、`SSH_PORT`(2222)、`VM_MEM`(4096)、`VM_CPUS`(4)、`DISK_SIZE`(30G)、`CRASH_VERSION`(9.0.3)。

---

## 4. 進階練習題

1. **改 crashkernel 大小**：guest 裡改 `/etc/default/grub.d/kdump-tools.cfg` 改成 `crashkernel=128M`、`sudo update-grub && sudo reboot`，再 panic —— 太小時 capture kernel 會 OOM，看看 console.log 發生什麼。
2. **不同的 dump level**：`/etc/default/kdump-tools` 裡 `MAKEDUMP_ARGS="-c -d 0"`（不過濾），比較 dump 大小。
3. **soft lockup / hung task**：寫 module 在 spinlock 裡死迴圈，配合 `kernel.softlockup_panic=1`。
4. **use-after-free**：`kfree` 後再寫入，配合 `slub_debug=FZP` 開機參數，用 `kmem -s` 觀察 slab。
5. **在 crash 裡追資料結構**：`ps` 找 PID → `task <pid>` → `struct mm_struct <addr>` → `vm <pid>`。
