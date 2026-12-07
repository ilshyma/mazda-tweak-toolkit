#!/bin/sh

##########################################################################
# Set wifi address
#if [ ! -f /lib/firmware/ti-connectivity/wl1271-nvs.bin ]; then 
#    echo !!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!
#    echo !!!! Calibrating Wifi. This will take a while. !!!!
#    echo !!!!! This should happen only on the first boot! !!!!
#    echo !!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!
#
#    ETH_ADDR=06:$(($RANDOM%10))$(($RANDOM%10)):$(($RANDOM%10))$(($RANDOM%10)):$(($RANDOM%10))$(($RANDOM%10)):$(($RANDOM%10))$(($RANDOM%10)):$(($RANDOM%10))$(($RANDOM%10))
#
#    # Run the WiFi calibration - NOTE it loads all needed modules 
#    /usr/sbin/wifi-calibrate.sh $ETH_ADDR
#
#else
#
#    #_mod_list="rfkill compat cfg80211 mac80211 wl12xx wl12xx_sdio"
#
#    #echo "Loading WLAN modules..."
#    #for _mod in ${_mod_list}; do
#    #    _is_loaded=$(grep -c ^"${_mod} " /proc/modules)
#    #    if [[ "${_is_loaded}" == "0" ]]; then
#    #        echo "  Loading ${_mod}..."
#    #        modprobe ${_mod}
#    #    fi
#    #done
#    #echo "done"
#
#    #rfkill should be loaded before
#    # insmod /lib/modules/3.0.35/kernel/net/rfkill/rfkill.ko
##########################################################################

TESTMODEFILE='/data_persist/testmode.conf'

MODEVALUE_TESTMODE='TDE_TRIG_TEST_MODE'

MODEVALUE=''
if [[ -f $TESTMODEFILE ]] ; then
    MODEVALUE=`cat $TESTMODEFILE`
fi

# Load the WIFI modules
insmod /lib/modules/3.0.35/kernel/compat/compat.ko
insmod /lib/modules/3.0.35/kernel/net/wireless/cfg80211.ko
insmod /lib/modules/3.0.35/kernel/net/mac80211/mac80211.ko
insmod /lib/modules/3.0.35/kernel/drivers/net/wireless/wl12xx/wl12xx.ko
insmod /lib/modules/3.0.35/kernel/drivers/net/wireless/wl12xx/wl12xx_sdio.ko

case $MODEVALUE in
    $MODEVALUE_TESTMODE)
    echo TestMode
    ;;
    *)
    echo NotTestMode
    # Disable the IPv6
    echo 1 > /proc/sys/net/ipv6/conf/wlan0/disable_ipv6
    ;;
esac

# Bring the interface up
ifconfig wlan0 up

# Variable to indicate that wifi is ready
touch /var/run/start_wifi_ready

