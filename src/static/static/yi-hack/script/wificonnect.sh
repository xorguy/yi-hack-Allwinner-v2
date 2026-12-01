#!/bin/sh
# Replacement for /home/app/script/wificonnect.sh (bind mounted by system.sh).
#
# Firmware 12.x dispatch never brings up eth0 and keeps reconnecting Wi-Fi.
# While eth0 has carrier and an IP, do not start wpa_supplicant: dispatch
# retries periodically, and Wi-Fi comes back as soon as the cable is lost.
# wlan0 is kept up (without IP): dispatch checks that it is listed by ifconfig.

if [ "$(cat /sys/class/net/eth0/carrier 2>/dev/null)" = "1" ] && \
   ifconfig eth0 2>/dev/null | grep -q "inet addr:"; then
    ifconfig wlan0 up
    exit 0
fi

# ---- Stock behaviour ----
ifconfig wlan0 up
sleep 1
/backup/tools/wpa_supplicant -c/tmp/wpa_supplicant.conf -g/var/run/wpa_supplicant-global -Dnl80211 -iwlan0 -B;
