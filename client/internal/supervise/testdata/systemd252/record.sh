#!/bin/sh
# Records what `systemctl show` says on this machine's systemd for a unit as
# `6net install` writes it, and for each way a unit can run something other
# than what its file in /etc/systemd/system says. Run as root on a machine
# that is nobody's: it writes and removes units named 6net-connector.service.
set -u
U=6net-connector.service
E=/etc/systemd/system
P=LoadState,FragmentPath,Names,DropInPaths,NeedDaemonReload,ExecStart,BindPaths,BindReadOnlyPaths,RootDirectory,RootImage,MountImages,TemporaryFileSystem,ExtensionImages,ExtensionDirectories,DynamicUser,PAMName,InaccessiblePaths,PrivateTmp,ProtectHome,PrivateDevices,ProtectKernelModules,LogNamespace
OUT=${1:-/root/recorded}
mkdir -p "$OUT" /usr/local/bin /var/lib/6net /b
[ -x /usr/local/bin/6net ] || { printf '#!/bin/sh\nexec sleep 1000\n' > /usr/local/bin/6net; chmod 755 /usr/local/bin/6net; }

A='/usr/local/bin/6net serve --state-dir /var/lib/6net --interface'
B='/usr/local/bin/6net serve --state-dir /b --interface'

unit() { # unit TEXT-OF-SERVICE-SECTION...
  printf '[Unit]\nDescription=6net connector (io.6net.connector)\nAfter=network-online.target NetworkManager.service systemd-resolved.service\nWants=network-online.target\n\n[Service]\nType=simple\n'
  printf '%b' "$1"
  printf 'ExecStopPost=/usr/local/bin/6net cleanup --interface\nRestart=on-failure\nRestartPreventExitStatus=2 3 4 5\nRestartSec=2\nNoNewPrivileges=true\nPrivateTmp=true\nProtectSystem=true\n\n[Install]\nWantedBy=multi-user.target\n'
}
clean() {
  systemctl disable --now $U sixnet.service >/dev/null 2>&1
  rm -rf $E/$U $E/sixnet.service $E/real.service /opt/real.service \
    $E/$U.d $E/6net-.service.d $E/service.d $E/sixnet.service.d $E/real.service.d \
    /etc/systemd/system.attached /run/systemd/system.attached /run/systemd/generator/$U.d \
    /etc/systemd/system.control /run/systemd/system.control /run/systemd/transient/$U /run/systemd/generator.early/$U \
    /run/systemd/system/$U /usr/lib/systemd/system/$U
  rm -f /etc/systemd/system-generators/sixnet-recorded
  systemctl daemon-reload
}
show() { systemctl daemon-reload; systemctl show $U --no-pager -p $P > "$OUT/$1.show" 2>&1; echo "rc=$?" >> "$OUT/$1.rc"; }
generator() { # generator WHICH-ARGUMENT PATH-UNDER-IT TEXT
  mkdir -p /etc/systemd/system-generators
  printf '#!/bin/sh\nmkdir -p "$(dirname "$%s/%s")"\ncat > "$%s/%s" <<"G"\n%s\nG\n' "$1" "$2" "$1" "$2" "$3" > /etc/systemd/system-generators/sixnet-recorded
  chmod 755 /etc/systemd/system-generators/sixnet-recorded
}
dropin() { mkdir -p "$1"; printf '[Service]\nExecStart=\nExecStart=%s\n' "$B" > "$1/override.conf"; }

clean; unit "ExecStart=$A\n" > $E/$U; show as-written
clean; show not-installed
clean; unit "ExecStart=$A\n" > $E/$U; mkdir -p $E/$U.d; printf '[Service]\nLimitNOFILE=4096\n' > $E/$U.d/limits.conf; show dropin-harmless
clean; unit "ExecStart=$A\n" > $E/$U; dropin $E/$U.d; show dropin-unit
clean; unit "ExecStart=$A\nDescription=x\rExecStart=\rExecStart=$B\n" > $E/$U; show bare-cr
clean; unit "ExecStart=$A\nDescription=x\0ExecStart=\0ExecStart=$B\n" > $E/$U; show nul-byte
clean; unit "ExecStart=$A\n\0357\0273\0277ExecStart=$B\n" > $E/$U; show bom-mid-file
clean; unit "ExecStart=$A\n" | sed 's/^WantedBy=.*/&\nAlias=sixnet.service/' > $E/$U; systemctl enable $U >/dev/null 2>&1; dropin $E/sixnet.service.d; show dropin-alias-name
clean; unit "ExecStart=$A\n" > $E/real.service; ln -s real.service $E/$U; dropin $E/real.service.d; show dropin-link-target-name
clean; unit "ExecStart=$A\n" > /opt/real.service; ln -s /opt/real.service $E/$U; show unit-is-a-link
clean; unit "ExecStart=$A\n" > $E/$U; dropin /etc/systemd/system.attached/$U.d; show dropin-etc-attached
clean; unit "ExecStart=$A\n" > $E/$U; dropin /run/systemd/system.attached/$U.d; show dropin-run-attached
clean; unit "ExecStart=$A\n" > $E/$U; generator 1 "$U.d/override.conf" "$(printf '[Service]\nExecStart=\nExecStart=%s' "$B")"; show dropin-generator
clean; unit "ExecStart=$A\n" > $E/$U; generator 3 "$U.d/override.conf" "$(printf '[Service]\nExecStart=\nExecStart=%s' "$B")"; show dropin-generator-late
clean; unit "ExecStart=$A\n" > $E/$U; mkdir -p /etc/systemd/system.control; unit "ExecStart=$B\n" > /etc/systemd/system.control/$U; show unit-system-control
clean; unit "ExecStart=$A\n" > $E/$U; mkdir -p /run/systemd/transient; unit "ExecStart=$B\n" > /run/systemd/transient/$U; show unit-transient
clean; unit "ExecStart=$A\n" > $E/$U; generator 2 "$U" "$(unit "ExecStart=$B\n")"; show unit-generator-early
clean; unit "ExecStart=/bin/sh -c \"exec /usr/local/bin/6net serve --state-dir /b\" --state-dir /var/lib/6net\n" > $E/$U; show shell-wrapper
clean; unit "ExecStart=$A\nBindPaths=/b:/var/lib/6net\n" > $E/$U; show bind-paths
clean; unit "ExecStart=$A\nBindReadOnlyPaths=/b:/var/lib/6net\n" > $E/$U; show bind-read-only-paths
clean; unit "ExecStart=$A\nRootDirectory=/b\n" > $E/$U; show root-directory
clean; unit "ExecStart=$A\nTemporaryFileSystem=/var/lib/6net\n" > $E/$U; show temporary-file-system
clean; unit "ExecStart=/usr/local/bin/6net serve --state-dir /tmp/6net --interface\n" > $E/$U; show state-in-tmp
clean; unit "ExecStart=/usr/local/bin/6net serve --state-dir /tmp/6net --interface\n" | grep -v '^PrivateTmp' > $E/$U; show state-in-tmp-no-private-tmp
clean; unit "ExecStart=/usr/local/bin/6net serve --state-dir /tmpfoo/6net --interface\n" > $E/$U; show state-in-tmpfoo
clean; unit "ExecStart=/usr/local/bin/6net serve --state-dir /home/kay/6net --interface\n" > $E/$U; show state-in-home
clean; unit "ExecStart=/usr/local/bin/6net serve --state-dir /home/kay/6net --interface\nProtectHome=yes\n" > $E/$U; show protect-home-yes
clean; unit "ExecStart=/usr/local/bin/6net serve --state-dir /home/kay/6net --interface\nProtectHome=tmpfs\n" > $E/$U; show protect-home-tmpfs
clean; unit "ExecStart=/usr/local/bin/6net serve --state-dir /home/kay/6net --interface\nProtectHome=read-only\n" > $E/$U; show protect-home-read-only
clean; unit "ExecStart=$A\nProtectHome=yes\n" > $E/$U; show protect-home-yes-state-elsewhere
clean; unit "ExecStart=$A\nDynamicUser=yes\n" > $E/$U; show dynamic-user
clean; unit "ExecStart=$A\nInaccessiblePaths=/var/lib/6net\n" > $E/$U; show inaccessible-directory
clean; unit "ExecStart=$A\nInaccessiblePaths=/srv -/var/lib\n" > $E/$U; show inaccessible-parent
clean; unit "ExecStart=$A\nInaccessiblePaths=/var/lib/6network /srv\n" > $E/$U; show inaccessible-elsewhere
clean; unit "ExecStart=$A\nInaccessiblePaths=\"/srv/q d\"\n" > $E/$U; show inaccessible-with-a-space
clean; unit "ExecStart=/usr/local/bin/6net serve --state-dir /dev/shm/6net --interface\nPrivateDevices=yes\n" > $E/$U; show private-devices
clean; unit "ExecStart=/usr/local/bin/6net serve --state-dir /usr/lib/modules/6net --interface\nProtectKernelModules=yes\n" > $E/$U; show protect-kernel-modules
clean; unit "ExecStart=$A\nPAMName=login\n" > $E/$U; show pam-name
clean; unit "ExecStart=/usr/local/bin/6net serve --state-dir /run/systemd/journal/6net --interface\nLogNamespace=sixnet\n" > $E/$U; show log-namespace
clean; unit "" | sed "s|^Wants=.*|&\nExecStart=$A|" > $E/$U; show execstart-in-unit-section
clean; unit "ExecStart=$A\n" | sed "s|^Wants=.*|&\nExecStart=$B|" > $E/$U; show execstart-also-in-unit-section
clean; unit "ExecStart=$B\n" > /run/systemd/system/$U; show unit-only-in-run
clean; unit "ExecStart=$B\n" > /usr/lib/systemd/system/$U; show unit-only-in-usr-lib
clean; unit "ExecStart=$A\nExecStart=$B\n" > $E/$U; show two-commands
clean; unit "ExecStart=-$A\n" > $E/$U; show ignore-errors-prefix
clean; unit "ExecStart=@$A\n" > $E/$U; show argv0-prefix
clean; unit "ExecStart=/usr/local/bin/6net serve --state-dir \"/var/lib/6 net\" --interface\n" > $E/$U; show space-in-directory
clean; unit "ExecStart=/usr/local/bin/6net serve --state-dir /var/lib/\$\$HOME/%%h --interface\n" > $E/$U; show dollar-and-percent
clean; unit "ExecStart=$A\n" > $E/$U; systemctl daemon-reload; sleep 1; unit "ExecStart=$B\n" > $E/$U; systemctl show $U --no-pager -p $P > "$OUT/changed-since-loaded.show" 2>&1
clean; unit "ExecStart=$A\n" > $E/$U; systemctl daemon-reload; systemctl start $U; sleep 1; systemctl show $U --no-pager -p $P > "$OUT/running.show" 2>&1; systemctl stop $U
clean; unit "ExecStart=$A\n" > $E/$U; systemctl daemon-reload; systemctl start $U; sleep 1; unit "ExecStart=$B\n" > $E/$U; systemctl show $U --no-pager -p $P > "$OUT/running-changed-since-loaded.show" 2>&1; systemctl stop $U
clean; id sixnet-recorded >/dev/null 2>&1 || useradd -r -s /sbin/nologin sixnet-recorded; unit "ExecStart=/usr/local/bin/6net serve --state-dir /var/lib/6net\nUser=sixnet-recorded\nProtectSystem=strict\nReadWritePaths=/var/lib/6net /var/log/6net\n" | grep -v -e '^ExecStopPost' -e '^ProtectSystem=true' > $E/$U; show as-written-userspace
clean; unit "ExecStart=$A\n" > $E/$U; systemctl daemon-reload; su -s /bin/sh sixnet-recorded -c "systemctl show $U --no-pager -p $P" > "$OUT/asked-by-another-account.show" 2>&1; echo "rc=$?" > "$OUT/asked-by-another-account.rc"
userdel sixnet-recorded 2>/dev/null
clean
systemctl --version | head -1 > "$OUT/VERSION"
