#!/bin/bash
set -euo pipefail

echo 'Installing nftables'
doas install -m 644 -o root -g root ~/dotfiles/system/etc/nftables.conf /etc/nftables.conf
doas sed -i 's/^#\?SAVE_ON_STOP=.*/SAVE_ON_STOP="no"/' /etc/conf.d/nftables
doas nft -f /etc/nftables.conf
doas rc-service nftables save
doas rc-update add nftables default

echo 'Installing doas'
doas install -m 644 -o root -g root ~/dotfiles/system/etc/doas.conf /etc/doas.conf


echo 'Installing mpv'
doas install -D -m 644 -o root -g root ~/dotfiles/system/etc/mpv/mpv.conf /etc/mpv/mpv.conf


echo 'Setup faillock'
doas install -D -m 644 -o root -g root ~/dotfiles/system/etc/security/faillock.conf /etc/security/faillock.conf


echo 'Install scripts'
doas install -D -m 755 -t /usr/local/bin ~/dotfiles/system/usr/local/bin/*


echo 'Install `local` service hooks'
doas install -D -m 755 -t /etc/local.d ~/dotfiles/system/etc/local.d/*.stop


echo 'Installing power management'
doas install -D -m 644 -o root -g root ~/dotfiles/system/etc/elogind/logind.conf.d/lid.conf /etc/elogind/logind.conf.d/lid.conf

if ls -d /sys/class/power_supply/BAT* >/dev/null 2>&1; then
    echo 'Laptop: installing the sleep hook and UPower settings'
    doas install -D -m 755 -o root -g root ~/dotfiles/system/etc/elogind/system-sleep/rtc-alarm-loop /etc/elogind/system-sleep/rtc-alarm-loop

    for setting in UsePercentageForPolicy=true PercentageLow=15 PercentageCritical=8 PercentageAction=5 CriticalPowerAction=PowerOff; do
        key=${setting%%=*}
        doas sed -i "s/^#\?[[:space:]]*${key}=.*/${setting}/" /etc/UPower/UPower.conf
        grep -q "^${setting}$" /etc/UPower/UPower.conf || echo "warning: ${key} not set in /etc/UPower/UPower.conf"
    done
fi

echo 'Done'
