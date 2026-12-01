#!/bin/sh
# Replacement for /home/app/script/killwifi.sh (bind mounted by system.sh).
#
# dispatch runs this script before every Wi-Fi reconnect. The stock version
# does "killall udhcpc", which also kills the DHCP client of eth0 on a wired
# camera, so the eth0 lease is never renewed.
#
# - Wired (eth0 has carrier and an IP): only clean up Wi-Fi, leave eth0 and the
#   cloud processes alone.
# - Otherwise: stock behaviour, except that only the wlan0 udhcpc is killed.

wired()
{
    [ "$(cat /sys/class/net/eth0/carrier 2>/dev/null)" = "1" ] && \
        ifconfig eth0 2>/dev/null | grep -q "inet addr:"
}

kill_wlan_udhcpc()
{
    for P in $(ps | grep "[u]dhcpc -i wlan0" | sed 's/^ *\([0-9]*\).*/\1/'); do
        kill $P
    done
}

if wired; then
    killall wpa_supplicant 2>/dev/null
    kill_wlan_udhcpc
    # Drop the wlan0 IP and routes, but keep the interface up
    ifconfig wlan0 0.0.0.0
    ifconfig wlan0 up
    exit 0
fi

# ---- Stock behaviour (firmware 12.1.47.5) with targeted udhcpc kill ----

timeoutcnt=$(cat /proc/timeout_cnt)
echo "timeoutcnt="$timeoutcnt
timeoutcnt_target=100

if [ $timeoutcnt -gt $timeoutcnt_target ]
then
    echo "more timeoutcnt="$timeoutcnt
    reboot_by_watchdog
    reboot
else
    echo "less timeoutcnt="$timeoutcnt
fi

overruns=$(ifconfig |grep overruns|grep "RX"|awk '{print $5}'|cut -d: -f2)
echo "overruns="$overruns
target=10

if [ $overruns -gt $target ]
then
    echo "more overruns="$overruns
    reboot_by_watchdog
    reboot
else
    echo "less overruns="$overruns
fi

ifconfig wlan0 0.0.0.0
killall -9 hostapd
killall -9 udhcpd
killall wpa_supplicant
kill_wlan_udhcpc
killall p2p_tnp
killall cloud

target_pid=1
pid=$(ps|grep test_single.sh|grep -v grep|grep -v $1|awk '{if(NR==1){print $1;}}')
if [ $pid -gt $target_pid ]
then
    killall -9 hostapd
    killall -9 udhcpd
    killall wpa_supplicant
    kill_wlan_udhcpc
    killall p2p_tnp
    killall cloud
    sleep 1
    kill -9 $pid
    echo "kill process" $pid

    pid1=$(ps|grep test_single.sh|grep -v grep|grep -v $1|awk '{if(NR==1){print $1;}}')
    if [ $pid1 -gt $target_pid ]
    then
        killall -9 hostapd
        killall -9 udhcpd
        killall wpa_supplicant
        kill_wlan_udhcpc
        killall p2p_tnp
        killall cloud
        sleep 1
        kill -9 $pid1
        echo "kill process1" $pid1
    else
        echo "only one killwifi.sh"
    fi
else
    echo "only one killwifi.sh"
fi
