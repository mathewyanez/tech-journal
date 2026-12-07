#!/bin/bash
# ir-linux.sh - Banana Republic Inc. (BanRepInc.local) incident response collector
# Read-only evidence collection for Linux hosts (br-lnx01 Rocky, br-lnx02 Kali).
# Collects volatile data, user activity, logs and persistence, writes a findings summary,
# then hashes everything (SHA-256) and packs it for chain of custody.
# Usage:  sudo ./ir-linux.sh [hours]      (default 24 hours)
# SYS-255 Final Project

HOURS="${1:-24}"
if [ "$(id -u)" -ne 0 ]; then echo "Run with sudo: sudo $0 $HOURS"; exit 1; fi

HOST=$(hostname)
STAMP=$(date +%F_%H%M)
OUT="/root/IR/${HOST}_${STAMP}"
mkdir -p "$OUT"
exec > >(tee -a "$OUT/00_transcript.txt") 2>&1

echo "=== Banana Republic Inc. IR Collector ==="
echo "Host: $HOST   Analyst: ${SUDO_USER:-root}   Window: last $HOURS h"
echo "Output: $OUT"
echo

# Run one section and save it to its own numbered file; keep going if it fails
save() {  # save <file> <command...>
    local name="$1"; shift
    echo "[+] $name"
    { "$@"; } > "$OUT/$name.txt" 2>&1
}

# Pick the right auth log (Rocky = secure, Kali/Debian = auth.log, or journal only)
if   [ -f /var/log/secure ];   then AUTHLOG=/var/log/secure
elif [ -f /var/log/auth.log ]; then AUTHLOG=/var/log/auth.log
else AUTHLOG=""; fi

# ---------- 1. System ----------
save 01_system_info bash -c '
  echo "Collected (local): $(date)"; echo "Collected (UTC):   $(date -u)"
  timedatectl 2>/dev/null; echo; hostnamectl 2>/dev/null; echo
  uptime; echo; uname -a; echo; cat /etc/os-release; echo
  ip -br addr; echo; ip route'

# ---------- 2. Users and logins ----------
save 02_users_logins bash -c '
  echo "--- Logged in now (w) ---"; w
  echo; echo "--- Recent logins (last) ---"; last -Faiw | head -50
  echo; echo "--- Failed logins (lastb) ---"; lastb -Faiw 2>/dev/null | head -50
  echo; echo "--- Accounts with a login shell ---"; grep -vE "nologin|false" /etc/passwd
  echo; echo "--- sudo / wheel members ---"; getent group sudo wheel'

# ---------- 3. Processes ----------
save 03_processes ps auxwwf
save 03b_process_hashes bash -c '
  for p in /proc/[0-9]*; do
    exe=$(readlink "$p/exe" 2>/dev/null) || continue
    printf "%s\t%s\t%s\n" "${p#/proc/}" "$(sha256sum "$exe" 2>/dev/null | cut -d" " -f1)" "$exe"
  done | sort -u -k3'

# ---------- 4. Network ----------
save 04_network bash -c '
  echo "--- Connections and listening ports ---"; ss -tunap
  echo; echo "--- ARP / neighbors ---"; ip neigh
  echo; echo "--- DNS config ---"; cat /etc/resolv.conf'

# ---------- 5. Shell history for every user ----------
echo "[+] 05_bash_history"
mkdir -p "$OUT/05_bash_history"
for h in /root/.bash_history /root/.zsh_history /home/*/.bash_history /home/*/.zsh_history; do
  [ -f "$h" ] || continue
  u=$(echo "$h" | cut -d/ -f2-3 | tr / _)
  cp -p "$h" "$OUT/05_bash_history/${u}_$(basename "$h")"
done

# ---------- 6. Authentication log ----------
echo "[+] 06_auth_log"
if [ -n "$AUTHLOG" ]; then cp -p "$AUTHLOG" "$OUT/06_auth_log.txt"
else journalctl --since "-${HOURS}h" _COMM=sshd _COMM=sudo _COMM=su > "$OUT/06_auth_log.txt" 2>&1; fi

# ---------- 7. Persistence ----------
save 07_persistence bash -c '
  echo "--- User crontabs ---"
  for u in $(cut -d: -f1 /etc/passwd); do c=$(crontab -l -u "$u" 2>/dev/null) && echo "## $u" && echo "$c"; done
  echo; echo "--- /etc/crontab and cron.d ---"; cat /etc/crontab /etc/cron.d/* 2>/dev/null
  echo; echo "--- Enabled services ---"; systemctl list-unit-files --state=enabled --no-pager
  echo; echo "--- Systemd timers ---"; systemctl list-timers --all --no-pager
  echo; echo "--- authorized_keys ---"; ls -la /root/.ssh /home/*/.ssh 2>/dev/null; cat /root/.ssh/authorized_keys /home/*/.ssh/authorized_keys 2>/dev/null'

# ---------- 8. Mounts and shares ----------
save 08_mounts_shares bash -c '
  echo "--- Mounted SMB/CIFS shares ---"; mount | grep -Ei "cifs|smb"
  echo; echo "--- /etc/fstab ---"; cat /etc/fstab
  echo; echo "--- Samba config (if any) ---"; testparm -s 2>/dev/null
  echo; echo "--- Samba connections (if any) ---"; smbstatus 2>/dev/null'

# ---------- 9. Recently changed files ----------
MINS=$((HOURS*60))
save 09_recent_files bash -c "
  find /home /root /tmp /var/tmp /dev/shm /srv /opt -xdev -type f -mmin -$MINS \
       -not -path '/root/IR/*' -printf '%TY-%Tm-%Td %TH:%TM  %u  %s bytes  %p\n' 2>/dev/null | sort"

# ---------- 10. Sysmon for Linux and system journal ----------
save 10_sysmon bash -c "journalctl -t sysmon --since '-${HOURS}h' --no-pager 2>/dev/null || grep -h sysmon /var/log/syslog /var/log/messages 2>/dev/null"
save 10b_journal_errors journalctl -p warning --since "-${HOURS}h" --no-pager

# ---------- 11. Backup log (br-lnx01) ----------
[ -f /var/log/backup-pull.log ] && cp -p /var/log/backup-pull.log "$OUT/11_backup_log.txt" && echo "[+] 11_backup_log"

# ---------- 12. Findings summary ----------
echo "[+] 00_SUMMARY"
{
  echo "BANANA REPUBLIC INC. - IR SUMMARY"
  echo "Host: $HOST    Collected: $(date)    Window: last $HOURS h    Analyst: ${SUDO_USER:-root}"
  echo
  echo "[1] Shell commands touching file shares or moving data"
  grep -HnE "smbclient|mount.*cifs|rpcclient|scp |rsync|curl|wget|nc |base64|tar |zip |openssl" \
       "$OUT"/05_bash_history/* 2>/dev/null || echo "    none"
  echo
  echo "[2] Live connections to Windows file sharing (port 445)"
  ss -tnp | grep ":445" || echo "    none"
  echo
  echo "[3] Recently changed files in home/tmp folders (possible staged or stolen data)"
  grep -E "/home/|/root/|/tmp/" "$OUT/09_recent_files.txt" | grep -v "_history" | head -40 || echo "    none"
  echo
  echo "[4] Failed logins / sudo use (auth log)"
  grep -hE "Failed password|authentication failure|sudo:.*COMMAND" "$OUT/06_auth_log.txt" 2>/dev/null | tail -20 || echo "    none"
  echo
  echo "[5] Who is logged in now"
  who
} > "$OUT/00_SUMMARY.txt" 2>&1

# Hash any files found in step [3] so stolen data can be matched to the original
grep -E "/home/|/root/|/tmp/" "$OUT/09_recent_files.txt" | awk '{print $NF}' | grep -v "_history" |
  while read -r f; do [ -f "$f" ] && sha256sum "$f"; done > "$OUT/12_suspicious_file_hashes.txt" 2>/dev/null

# ---------- 13. Chain of custody: hash + archive ----------
echo "[+] Hashing evidence (SHA-256)"
( cd "$OUT" && find . -type f ! -name 99_manifest_sha256.txt -exec sha256sum {} \; > 99_manifest_sha256.txt )
TAR="${OUT}.tar.gz"
tar -czf "$TAR" -C "$(dirname "$OUT")" "$(basename "$OUT")" 2>/dev/null
sha256sum "$TAR" > "${TAR}.sha256"

echo
echo "=== Collection complete ==="
echo "Folder : $OUT"
echo "Archive: $TAR"
echo "SHA256 : $(cut -d' ' -f1 "${TAR}.sha256")"
echo "Start with 00_SUMMARY.txt"
echo
head -40 "$OUT/00_SUMMARY.txt"
