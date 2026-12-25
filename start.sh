#!/bin/bash

check_yes_no() {
  echo "$1"
  local ans
  PS3="> "
  select ans in Yes No; do
    [[ $ans == Yes ]] && eval "$1" && echo -e "[\e[92mOK\e[0m]" && return 0
    [[ $ans == No ]] && return 1
  done
}

confirm() {
  echo "$1"
  local ans
  PS3="> "
  select ans in Yes No; do
    [[ $ans == Yes ]] && return 0
    [[ $ans == No ]] && return 1
  done
}

offer_swapfile() (
  local available_kib
  if [[ -e /swapfile || -L /swapfile ]]; then
    echo '[!] /swapfile already exists. Skipping swap creation.' >&2
    return 0
  fi
  if [[ -e /etc/fstab ]] && ! awk '$1 !~ /^#/ && $3 == "swap" { exit 1 }' /etc/fstab; then
    echo '[!] Check the existing swap configuration in /etc/fstab. Skipping swap creation.' >&2
    return 0
  fi

  # Leave at least 1 GiB free for the updates that follow.
  available_kib=$(df -k --output=avail / | awk 'NR == 2 { print $1 }')
  if (( available_kib < 3 * 1024 * 1024 )); then
    echo '[!] Creating swap requires 3 GiB free on /. Skipping swap creation.' >&2
    return 0
  fi
  confirm 'Create a 2 GiB swap file at /swapfile and enable it now and at boot?' || return 0

  # Never overwrite an existing file, even if it appeared during the prompt.
  umask 077
  set -o noclobber
  : > /swapfile || return 1
  trap 'rm -- /swapfile' EXIT
  chmod 600 /swapfile || return 1
  dd if=/dev/zero of=/swapfile bs=1M count=2048 status=progress || return 1
  mkswap /swapfile || return 1
  swapon /swapfile || return 1
  trap - EXIT

  if ! printf '\n/swapfile none swap defaults,nofail 0 0\n' >> /etc/fstab; then
    echo '[!] Swap is active, but could not be saved in /etc/fstab.' >&2
    return 1
  fi
  systemctl daemon-reload && echo -e "[\e[92mOK\e[0m]"
)

ensure_string_match() {
  local boot_kernel
  if [[ ! -d /sys/module/xt_string ]] && ! modprobe -q xt_string; then
    dnf -q -y install "kernel-modules-extra-$(uname -r)" && modprobe xt_string || return 1
  fi
  [[ -d /sys/module/ts_bm ]] || modprobe ts_bm || return 1

  # The earlier DNF upgrade may have installed a different kernel for the next boot.
  if command -v grubby >/dev/null && boot_kernel=$(grubby --default-kernel); then
    boot_kernel=${boot_kernel##*/vmlinuz-}
    if [[ $boot_kernel != "$(uname -r)" && -d /lib/modules/$boot_kernel ]]; then
      modinfo -k "$boot_kernel" xt_string >/dev/null 2>&1 ||
        dnf -q -y install "kernel-modules-extra-$boot_kernel" || return 1
    fi
  fi
}

prepare_forward_rules() {
  local iface net pattern
  local -a patterns=() interfaces=() rules=()
  FORWARD_RULES=

  if confirm 'Block BitTorrent in forwarded IPv4 traffic by keyword? Encrypted traffic may pass.'; then
    patterns+=(info_hash announce torrent 'announce.php?passkey=' .torrent 'peer_id='
      'BitTorrent protocol' BitTorrent)
  fi
  if confirm 'Drop forwarded IPv4 packets containing "Eset"? This can break ESET updates.'; then
    patterns+=(Eset)
  fi

  if confirm 'Block forwarding to private IPv4 networks (RFC 1918) via public WAN interfaces?'; then
    if command -v ip >/dev/null; then
      ip -brief -4 address show
    else
      ls /sys/class/net
    fi
    read -r -p 'Public WAN interfaces (space-separated, Enter to skip): ' -a interfaces
    for iface in "${interfaces[@]}"; do
      # Only accept literal interface names. A trailing "+" would match a prefix.
      if [[ ! $iface =~ ^[[:alnum:]_][[:alnum:]_.-]*$ || $iface == lo || ! -d /sys/class/net/$iface ]]; then
        echo "[!] Skipping invalid WAN interface: $iface" >&2
        continue
      fi
      for net in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16; do
        rules+=("-A FORWARD -o $iface -d $net -j DROP")
      done
    done
  fi

  if (( ${#patterns[@]} )); then
    if ensure_string_match; then
      for pattern in "${patterns[@]}"; do
        rules+=("-A FORWARD -m string --string \"$pattern\" --algo bm --to 65535 -j DROP")
      done
    else
      echo '[!] String matching unavailable. Skipping packet string filters.' >&2
    fi
  fi
  if (( ${#rules[@]} )); then
    printf -v FORWARD_RULES '%s\n' "${rules[@]}"
  fi
}

if [ "$(whoami)" = root ]; then
  # shellcheck source=/dev/null
  . /etc/os-release
  RHEL_MAJOR=${VERSION_ID%%.*}

  #-------------------------------------------------------------------------------
  # SWAP (up to 1 GiB of RAM, before the first DNF transaction)
  #-------------------------------------------------------------------------------
  if awk '
    /^MemTotal:/  { low_ram = ($2 > 0 && $2 <= 1048576) }
    /^SwapTotal:/ { no_swap = ($2 == 0) }
    END { exit !(low_ram && no_swap) }
  ' /proc/meminfo; then
    offer_swapfile
  fi

  #-------------------------------------------------------------------------------
  # UPDATE
  #-------------------------------------------------------------------------------
  check_yes_no 'dnf -y upgrade --refresh'
  check_yes_no 'dnf -q -y install net-tools'

  #-------------------------------------------------------------------------------
  # IPTABLES-SERVICES вместо firewalld
  #-------------------------------------------------------------------------------
  if confirm \
'Replace firewalld with iptables-services and install the default rules?'; then
    if dnf -q -y install iptables-services; then
      prepare_forward_rules
      IPTABLES_CONFIG=$(cat <<EOF
*filter
:INPUT ACCEPT [0:0]
:FORWARD ACCEPT [0:0]
:OUTPUT ACCEPT [0:0]

# loopback
-A INPUT -i lo -j ACCEPT

# ICMP (ping)
-A INPUT -p icmp -j ACCEPT

# Разрешаем уже установленные и связанные соединения
-A INPUT -m state --state RELATED,ESTABLISHED -j ACCEPT

# SSH
-A INPUT -p tcp -m state --state NEW --dport 22 -j ACCEPT

# Остальное — рубим
-A INPUT -j REJECT --reject-with icmp-host-prohibited

${FORWARD_RULES}COMMIT
EOF
      )
      if ! iptables-restore --test <<< "$IPTABLES_CONFIG"; then
        echo '[!] Invalid iptables rules. Keeping the current firewall.' >&2
      elif systemctl is-active --quiet iptables &&
        ! confirm 'Replace active and saved iptables rules now? New SSH connections will require port 22.'; then
        echo 'Keeping the current iptables rules.'
      elif printf '%s\n' "$IPTABLES_CONFIG" >/etc/sysconfig/iptables &&
        dnf -q -y remove firewalld && systemctl enable iptables; then
        systemctl reload-or-restart iptables && echo -e "[\e[92mOK\e[0m]"
      fi
    fi
  fi

  #-------------------------------------------------------------------------------
  # SELINUX (disable)
  #-------------------------------------------------------------------------------
  if confirm \
'Disable SELinux (setenforce 0 now and set SELINUX=disabled in config)?'; then
    if command -v setenforce &>/dev/null; then
      setenforce 0 || true
    fi
    if [ -f /etc/selinux/config ]; then
      sed -i 's/^SELINUX=.*/SELINUX=disabled/' /etc/selinux/config
    fi
  fi

  #-------------------------------------------------------------------------------
  # DISABLE IPV6 (via sysctl)
  #-------------------------------------------------------------------------------
  if confirm 'Disable IPv6 via sysctl?'; then
    cat >/etc/sysctl.d/99-disable-ipv6.conf <<'EOF'
net.ipv6.conf.all.disable_ipv6 = 1
net.ipv6.conf.default.disable_ipv6 = 1
net.ipv6.conf.lo.disable_ipv6 = 1
EOF
    sysctl --system
  fi

  #-------------------------------------------------------------------------------
  # LOOSE REVERSE-PATH FILTERING (for VPN and asymmetric routing)
  #-------------------------------------------------------------------------------
  if confirm \
'Use loose IPv4 reverse-path filtering for VPN and asymmetric routing?'; then
    cat >/etc/sysctl.d/99-rp-filter.conf <<'EOF'
net.ipv4.conf.all.rp_filter = 2
EOF
    sysctl --system
  fi

  #-------------------------------------------------------------------------------
  # REPOSITORIES (EPEL)
  #-------------------------------------------------------------------------------
  # Keep the installed provider, including AlmaLinux's AltArch EPEL package.
  if rpm -q --whatprovides epel-release >/dev/null 2>&1; then
    echo 'EPEL release package is already installed; skipping installation.'
  elif [[ $ID == almalinux ]]; then
    # AlmaLinux repositories select the EPEL package for this architecture.
    check_yes_no 'dnf -q -y install epel-release'
  else
    check_yes_no \
"dnf -q -y install https://dl.fedoraproject.org/pub/epel/epel-release-latest-${RHEL_MAJOR}.noarch.rpm"
  fi

  #-------------------------------------------------------------------------------
  # TIME SYNC (Chrony)
  #-------------------------------------------------------------------------------
  check_yes_no 'ln -sf /usr/share/zoneinfo/Europe/Moscow /etc/localtime'
  check_yes_no 'dnf -q -y install chrony'
  check_yes_no 'systemctl enable --now chronyd'

  #-------------------------------------------------------------------------------
  # Python 3
  #-------------------------------------------------------------------------------
  check_yes_no 'dnf -q -y install python3 python3-devel python3-pip'

  #-------------------------------------------------------------------------------
  # NGINX
  #-------------------------------------------------------------------------------
  if check_yes_no 'dnf -q -y install nginx'; then
    check_yes_no 'systemctl enable --now nginx'
    check_yes_no 'iptables -I INPUT -p tcp --dport 80 -j ACCEPT'
    check_yes_no 'iptables -I INPUT -p tcp --dport 443 -j ACCEPT'
    check_yes_no 'service iptables save'
  fi

  #-------------------------------------------------------------------------------
  # MariaDB
  #-------------------------------------------------------------------------------
  if check_yes_no 'dnf -q -y install mariadb mariadb-server'; then
    check_yes_no 'systemctl enable --now mariadb'
  fi

  #-------------------------------------------------------------------------------
  # MongoDB (9.0 repo)
  #-------------------------------------------------------------------------------
  if confirm 'Configure the official MongoDB 9.0 repository?'; then
    if cat >/etc/yum.repos.d/mongodb-org-9.0.repo <<EOF
[mongodb-org-9.0]
name=MongoDB Repository
baseurl=https://repo.mongodb.org/yum/redhat/$RHEL_MAJOR/mongodb-org/9.0/\$basearch/
gpgcheck=1
enabled=1
gpgkey=https://pgp.mongodb.com/server-9.asc
EOF
    then
      echo -e "[\e[92mOK\e[0m]"
      check_yes_no 'dnf -q -y install mongodb-org'
      check_yes_no 'systemctl enable mongod --now'
    fi
  fi

  #-------------------------------------------------------------------------------
  # FAIL2BAN
  #-------------------------------------------------------------------------------
  if confirm 'Install Fail2Ban for SSH with iptables-services?'; then
    if dnf -q -y --setopt=install_weak_deps=False install \
      fail2ban-server fail2ban-systemd; then
      mkdir -p /etc/fail2ban/jail.d
      if cat >/etc/fail2ban/jail.d/sshd.local <<'EOF'
[DEFAULT]
banaction = iptables-multiport
banaction_allports = iptables-allports
backend = systemd

[sshd]
enabled = true
EOF
      then
        if fail2ban-client -t; then
          systemctl enable --now fail2ban && echo -e "[\e[92mOK\e[0m]"
        fi
      fi
    fi
  fi

  #-------------------------------------------------------------------------------
  # SYSTEMD-JOURNAL LOG SIZE LIMITS
  #-------------------------------------------------------------------------------
  if confirm 'Limit systemd-journald log size?'; then
    mkdir -p /etc/systemd/journald.conf.d
    cat >/etc/systemd/journald.conf.d/limit-size.conf <<'EOF'
[Journal]
SystemMaxUse=100M
SystemMaxFileSize=20M
MaxRetentionSec=1month
EOF
    systemctl restart systemd-journald
  fi

  #-------------------------------------------------------------------------------
  # LOGROTATE (gzip)
  #-------------------------------------------------------------------------------
  if confirm 'Enable gzip compression in /etc/logrotate.conf?' &&
    { rpm -q logrotate gzip >/dev/null || dnf -q -y install logrotate gzip; }; then
    # Only inspect global defaults before the first include or per-log rule.
    if [[ ! -s /etc/logrotate.conf ]]; then
      echo '[!] /etc/logrotate.conf is missing or empty. Skipping compression.' >&2
    elif defaults=$(sed -E '/^[[:space:]]*(include[[:space:]=]|["\/~{])/Q' /etc/logrotate.conf); then
      # Prefer the last active directive over the commented package default.
      setting=$(grep -En '^[[:space:]]*(no)?compress[[:space:]]*$' <<< "$defaults" | tail -n 1) || setting=
      if [[ $setting =~ :[[:space:]]*compress ]]; then
        echo 'Logrotate compression is already enabled.'
      elif [[ -n $setting ]] ||
        setting=$(grep -nm1 '^[[:space:]]*#[[:space:]]*compress[[:space:]]*$' <<< "$defaults"); then
        sed -i --follow-symlinks "${setting%%:*}c compress" /etc/logrotate.conf
      else
        sed -i --follow-symlinks '1i compress' /etc/logrotate.conf
      fi
    fi
  fi

  #-------------------------------------------------------------------------------
  # DEVELOPMENT TOOLS
  #-------------------------------------------------------------------------------
  check_yes_no 'dnf -q -y groupinstall "Development Tools"'

  #---------------------------------------
  # Neovim (latest stable from GitHub)
  #---------------------------------------
  if confirm 'Установить последнюю версию Neovim из GitHub?'; then
    case $(uname -m) in
      x86_64) NVIM_ARCH=x86_64 ;;
      aarch64 | arm64) NVIM_ARCH=arm64 ;;
      *) NVIM_ARCH= ;;
    esac

    if [[ -z $NVIM_ARCH ]]; then
      echo "Unsupported architecture: $(uname -m)"
    elif NVIM_TMP=$(mktemp); then
      NVIM_DEST_TMP=/usr/local/bin/.nvim.new
      echo "[+] Скачиваю официальный Neovim AppImage для $NVIM_ARCH..."
      if curl -fL \
"https://github.com/neovim/neovim/releases/latest/download/nvim-linux-${NVIM_ARCH}.appimage" \
          -o "$NVIM_TMP" &&
        chmod +x "$NVIM_TMP" &&
        "$NVIM_TMP" --version >/dev/null 2>&1 &&
        install -m 0755 "$NVIM_TMP" "$NVIM_DEST_TMP" &&
        mv -f "$NVIM_DEST_TMP" /usr/local/bin/nvim &&
        ln -sf /usr/local/bin/nvim /usr/local/bin/vim; then
        rm -f /usr/local/bin/nvim-linux-x86_64.appimage \
          /usr/local/bin/nvim-linux-arm64.appimage
        echo "[+] Neovim установлен глобально как 'nvim' и 'vim'"
      else
        echo "[!] Не удалось скачать или проверить Neovim" >&2
      fi
      rm -f "$NVIM_TMP" "$NVIM_DEST_TMP"
    fi
  fi

  #-------------------------------------------------------------------------------
  # OTHER UTILITIES
  #-------------------------------------------------------------------------------
  check_yes_no 'dnf -q -y install open-vm-tools'
  check_yes_no 'dnf -q -y install wget'
  check_yes_no 'dnf -q -y install nano'
  check_yes_no 'dnf -q -y install rsync'
  check_yes_no 'dnf -q -y install mc'
  check_yes_no 'dnf -q -y install tmux'
  check_yes_no 'dnf -q -y install /usr/bin/locate && updatedb'
  check_yes_no 'dnf -q -y install httpd-tools'
  check_yes_no 'dnf -q -y install lrzsz'
  check_yes_no 'dnf -q -y install s-nail'
  check_yes_no 'dnf -q -y install ripgrep'
  check_yes_no 'dnf -q -y remove cockpit'
fi

#-------------------------------------------------------------------------------
# DOTFILES / CONFIGS (user)
#-------------------------------------------------------------------------------
check_yes_no \
'curl -s https://raw.githubusercontent.com/Rilkener/red-hat-starter-kit/refs/heads/main/.bashrc -o ~/.bashrc'
check_yes_no \
'curl -s https://raw.githubusercontent.com/Rilkener/red-hat-starter-kit/refs/heads/main/.tmux.conf -o ~/.tmux.conf'
