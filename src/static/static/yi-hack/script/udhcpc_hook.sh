#!/bin/sh

# udhcpc hook used when DNS_DHCP_ONLY=yes.
# Runs the stock firmware default.script (ip, routes, /tmp/dns0, /tmp/dns1...)
# and then rewrites /tmp/resolv.conf with the DNS servers provided by DHCP only,
# dropping the public servers hardcoded by the firmware script.

RESOLV_CONF="/tmp/resolv.conf"

if [ -f /backup/tools/default.script ]; then
    FW_SCRIPT=/backup/tools/default.script
else
    FW_SCRIPT=/home/app/script/default.script
fi

$FW_SCRIPT "$@"
RET=$?

case "$1" in
    renew|bound)
        # Keep the firmware file if DHCP didn't provide any DNS server
        if [ -n "$dns" ]; then
            : > $RESOLV_CONF-$$
            for i in $dns ; do
                echo "nameserver $i" >> $RESOLV_CONF-$$
            done
            mv $RESOLV_CONF-$$ $RESOLV_CONF
        fi
        ;;
esac

exit $RET
