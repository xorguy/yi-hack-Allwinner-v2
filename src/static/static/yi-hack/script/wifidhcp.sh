# Wired camera (eth0 has carrier and an IP): do not bring up Wi-Fi DHCP
if [ "$(cat /sys/class/net/eth0/carrier 2>/dev/null)" = "1" ] && \
   ifconfig eth0 2>/dev/null | grep -q "inet addr:"; then
    exit 0
fi

# Kill only the udhcpc of this interface: "killall udhcpc" would also kill the
# client of the other interface (e.g. eth0 on a wired camera)
for P in $(ps | grep "[u]dhcpc -i wlan0" | sed 's/^ *\([0-9]*\).*/\1/'); do
    kill $P
done
HN="yi-hack"
CONF_FILE="etc/system.conf"
YI_HACK_PREFIX="/tmp/sd/yi-hack"

get_config()
{
    key=$1
    grep -w $1 $YI_HACK_PREFIX/$CONF_FILE | cut -d "=" -f2-
}

STATIC_IP=$(get_config STATIC_IP)
STATIC_MASK=$(get_config STATIC_MASK)
STATIC_GW=$(get_config STATIC_GW)
STATIC_DNS1=$(get_config STATIC_DNS1)
STATIC_DNS2=$(get_config STATIC_DNS2)

if [ -z $STATIC_IP ] || [ -z $STATIC_MASK ]; then
    if [ -f /tmp/sd/yi-hack/etc/hostname ]; then
        HN=$(cat /tmp/sd/yi-hack/etc/hostname)
    fi
    DHCP_SCRIPT=""
    if [ -f /backup/tools/default.script ]; then
        DHCP_SCRIPT=/backup/tools/default.script
    elif [ -f /home/app/script/default.script ]; then
        DHCP_SCRIPT=/home/app/script/default.script
    fi
    if [ ! -z $DHCP_SCRIPT ]; then
        if [ "$(get_config DNS_DHCP_ONLY)" = "yes" ]; then
            DHCP_SCRIPT=$YI_HACK_PREFIX/script/udhcpc_hook.sh
        fi
        udhcpc -i wlan0 -b -s $DHCP_SCRIPT -x hostname:$HN
    fi
else
    ifconfig wlan0 $STATIC_IP netmask $STATIC_MASK
    if [ ! -z $STATIC_GW ]; then
        route add -net 0.0.0.0 gw $STATIC_GW
    fi
    if [ ! -z $STATIC_DNS1 ] || [ ! -z $STATIC_DNS2 ]; then
        rm /tmp/resolv.conf
        touch /tmp/resolv.conf
        if [ ! -z $STATIC_DNS1 ]; then
            echo "nameserver $STATIC_DNS1" >> /tmp/resolv.conf
        fi
        if [ ! -z $STATIC_DNS2 ]; then
            echo "nameserver $STATIC_DNS2" >> /tmp/resolv.conf
        fi
    fi
fi
