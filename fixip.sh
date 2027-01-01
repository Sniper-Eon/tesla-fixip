#!/bin/sh
# 车机开机自动拉起：独立 sshd 2222 + 反向 SSH 隧道守护
# 放在 /home/tesla/fixip.sh（/home 重启后保留），由 U 盘命令 "sh /home/tesla/fixip.sh" 触发
RES=/tmp/rev_res.txt
: > "$RES"
log(){ echo "$@" >> "$RES"; }
log "=== fixip setup $(date) ==="
log "uid=$(id)"

mkdir -p /home/tesla/.ssh /root/.ssh /var/run/sshd /tmp
chmod 755 /var/run/sshd 2>/dev/null

cat > /home/tesla/.ssh/authorized_keys <<'EOF'
ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIItNlI1mXEKNMuc9B4U1QkN7GiRM4Oardt+uYHjFeo0z

EOF
cp /home/tesla/.ssh/authorized_keys /root/.ssh/authorized_keys
chmod 700 /home/tesla/.ssh /root/.ssh
chmod 600 /home/tesla/.ssh/authorized_keys /root/.ssh/authorized_keys


cat > /home/tesla/.ssh/sshd_tesla.conf <<'EOF'
Port 2222
ListenAddress 0.0.0.0
HostKey /var/etc/ssh/ssh_host_ed25519_key
HostKey /var/etc/ssh/ssh_host_ecdsa_key
PermitRootLogin yes
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
AuthorizedKeysFile /home/tesla/.ssh/authorized_keys
StrictModes no
PidFile /tmp/sshd_tesla.pid
Subsystem sftp internal-sftp
EOF
chmod 600 /home/tesla/.ssh/sshd_tesla.conf
chown -R tesla:tesla /home/tesla/.ssh


# public version: no private key / no reverse tunnel — just start sshd 2222 here
/usr/sbin/sshd -f /home/tesla/.ssh/sshd_tesla.conf -E /tmp/sshd_tesla.log >> /tmp/rev_res.txt 2>&1 || true
# keep sshd alive
( while true; do sleep 10; ss -lnt 2>/dev/null | grep -q ':2222 ' || /usr/sbin/sshd -f /home/tesla/.ssh/sshd_tesla.conf -E /tmp/sshd_tesla.log; done ) >/dev/null 2>&1 &
sleep 1
log "sshd2222=$(ss -lnt 2>/dev/null | grep ':2222 ' | head -1)"
log "done $(date)"
# ============================================================
# postboot: 自动恢复 PlaidBox / Tailscale / WiFi 热点 / 1000m 召唤补丁
# ============================================================
(
  sleep 2
  L=/home/tesla/postboot.log
  echo "=== postboot $(date) ===" >> "$L"

  # 1) PlaidBox 重新激活（零补丁挂载 + daemon + 已装应用 tailscale 等）
  curl -fsSL https://plaidbox.lolis.in/install.sh 2>>"$L" | bash >>"$L" 2>&1

  # 2) 等热点接口出现（最多 30s）
  i=0; while [ $i -lt 30 ]; do iw dev ve-cp0 info >/dev/null 2>&1 && break; sleep 1; i=$((i+1)); done

  # 3) 确保热点开启（配置持久化 enabled=1）
  HSP=/opt/games/usr/appstore/webapps/kaiser.wifihotspot/backend/helper.sh
  [ -f "$HSP" ] && bash "$HSP" reconcile >>"$L" 2>&1

  # 4) 防火墙放行 ve-cp0 入站（INPUT 默认 DROP，否则 DHCP 拿不到 IP）
  i=0; while [ $i -lt 20 ]; do
    if iw dev ve-cp0 info >/dev/null 2>&1; then
      iptables -w 10 -I INPUT 1 -i ve-cp0 -j ACCEPT 2>>"$L"
      break
    fi
    sleep 1; i=$((i+1))
  done

  # 5) 重新挂 1000m 召唤 + 不自动重启 + drive-modes 补丁（/var/car-menu 里副本持久化）
  if [ -f /var/car-menu/libGUI.patch ] && [ -f /var/car-menu/libUtils.patch ]; then
    G=/usr/tesla/UI/lib/libQtCarGUI.so.1.0.0
    U=/usr/tesla/UI/lib/libQtCarUtils.so.1.0.0
    V=/usr/tesla/UI/lib/libQtCarVAPI.so.1.0.0
    umount "$G" 2>/dev/null; umount "$U" 2>/dev/null; umount "$V" 2>/dev/null
    mount --bind /var/car-menu/libGUI.patch "$G" 2>>"$L"
    mount -o remount,bind,exec,nosuid,nodev "$G" 2>>"$L"
    mount --bind /var/car-menu/libUtils.patch "$U" 2>>"$L"
    mount -o remount,bind,exec,nosuid,nodev "$U" 2>>"$L"
    if [ -f /var/car-menu/libVAPI.patch ]; then
      mount --bind /var/car-menu/libVAPI.patch "$V" 2>>"$L"
      mount -o remount,bind,exec,nosuid,nodev "$V" 2>>"$L"
    fi
    sv restart qtcar 2>>"$L"
    sv restart qtcar-vehicle 2>>"$L"
  fi
  # 5b) EAP feature keepalive
  [ -f /home/tesla/eap-keepalive.sh ] && nohup sh /home/tesla/eap-keepalive.sh >/dev/null 2>&1 < /dev/null &


  # 6) Clash (mihomo) 启动 + Chromium netns 的流量导进 Clash
  for p in /sbin /usr/sbin /bin /usr/bin /usr/local/bin; do case ":$PATH:" in *":$p:"*) ;; *) PATH="$PATH:$p";; esac; done
  export PATH
  if [ -x /home/tesla/clash/mihomo ]; then
    nohup sh /home/tesla/clash/start.sh >> /home/tesla/clash/mihomo.log 2>&1 < /dev/null &
    sleep 6
    VETH=""
    i=0
    while [ $i -lt 20 ]; do
      VETH=$(ip -o link show 2>/dev/null | grep "link-netns chromium" | head -1 | awk -F": " "{print \$2}" | cut -d@ -f1)
      [ -n "$VETH" ] && break
      sleep 2; i=$((i+1))
    done
    if [ -n "$VETH" ]; then
      HOSTIP=$(ip -4 -o addr show dev "$VETH" 2>/dev/null | awk "{print \$4}" | cut -d/ -f1 | head -1)
      # netns 内的 DNS: 127.0.0.1:53 -> 网关(主机 veth IP):53
      ip netns exec chromium iptables -w 10 -t nat -A OUTPUT -p udp --dport 53 -j DNAT --to-destination "$HOSTIP:53" 2>>"$L"
      ip netns exec chromium iptables -w 10 -t nat -A OUTPUT -p tcp --dport 53 -j DNAT --to-destination "$HOSTIP:53" 2>>"$L"
      # 主机: veth 进来的 53 -> mihomo DNS (fake-ip) 127.0.0.1:1053
      iptables -w 10 -t nat -I PREROUTING 1 -i "$VETH" -p udp --dport 53 -j DNAT --to-destination 127.0.0.1:1053 2>>"$L"
      iptables -w 10 -t nat -I PREROUTING 1 -i "$VETH" -p tcp --dport 53 -j DNAT --to-destination 127.0.0.1:1053 2>>"$L"
      # 主机: veth 进来的 TCP 443 -> mihomo redir 7892 (sniffer 认域名)
      iptables -w 10 -t nat -I PREROUTING 1 -i "$VETH" -p tcp --dport 443 -j DNAT --to-destination 127.0.0.1:7892 2>>"$L"
      # INPUT 放行这些被重定向的端口 (INPUT 默认 DROP / sandbox INTERNET 链)
      iptables -w 10 -I INPUT 1 -i "$VETH" -p udp --dport 1053 -j ACCEPT 2>>"$L"
      iptables -w 10 -I INPUT 1 -i "$VETH" -p tcp --dport 1053 -j ACCEPT 2>>"$L"
      iptables -w 10 -I INPUT 1 -i "$VETH" -p tcp --dport 7892 -j ACCEPT 2>>"$L"
      sysctl -w "net.ipv4.conf.$VETH.route_localnet=1" >>"$L" 2>&1
      sysctl -w net.ipv4.conf.all.route_localnet=1 >>"$L" 2>&1
    fi
    # hotspot clients (ve-cp0) also go through mihomo (allow-lan:true needed in config.yaml)
    if ip link show ve-cp0 >/dev/null 2>&1; then
      iptables -w 10 -t nat -I PREROUTING 1 -i ve-cp0 -p tcp --dport 443 -j DNAT --to-destination 127.0.0.1:7892 2>>"$L"
      iptables -w 10 -t nat -I PREROUTING 1 -i ve-cp0 -p udp --dport 53 -j DNAT --to-destination 127.0.0.1:1053 2>>"$L"
      iptables -w 10 -t nat -I PREROUTING 1 -i ve-cp0 -p tcp --dport 53 -j DNAT --to-destination 127.0.0.1:1053 2>>"$L"
      sysctl -w net.ipv4.conf.ve-cp0.route_localnet=1 >>"$L" 2>&1
    fi
  fi

  # 7) PlaidBox toolbox sshd grabs 2222 by default -> disable it so our sshd can bind
  TB=/opt/games/var/WebApp.tesla.toolbox/config.json
  if [ -f "$TB" ]; then
    sed -i 's/"ssh_enabled": *true/"ssh_enabled": false/; s/"ssh_port": *2222/"ssh_port": 2223/' "$TB" 2>>"$L"
  fi
  pkill -f toolbox-sshd 2>/dev/null

  echo "=== postboot done $(date) ===" >> "$L"
) >/dev/null 2>&1 </dev/null &

exit 0
