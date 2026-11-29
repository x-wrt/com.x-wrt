#!/bin/sh

TO="timeout"
command -v timeout &>/dev/null && timeout -t1 pwd &>/dev/null && TO="timeout -t"

WGET=/usr/bin/wget
test -x $WGET || WGET=/bin/wget
if readlink $WGET | grep -q busybox; then
	WGET=/bin/uclient-fetch
fi

WGET61="$TO 61 $WGET"
WGET181="$TO 181 $WGET"

PID=$$
DEV=/dev/natcap_ctl
LOCKDIR=/tmp/natcapd.lck

natcapd_service_enabled() {
	[ "$(uci -q get natcapd.default.service_enabled)" = 1 ]
}

natcapd_worker_pid() {
	local marker pid
	for marker in "$LOCKDIR"/[0-9]*; do
		[ -f "$marker" ] || continue
		pid=${marker##*/}
		case "$pid" in *[!0-9]*) continue ;; esac
		[ "$(tr '\0' ' ' 2>/dev/null </proc/"$pid"/cmdline)" = '/bin/sh /usr/sbin/natcapd start ' ] || continue
		printf '%s\n' "$pid"
		return 0
	done
	pgrep -o -f '^/bin/sh /usr/sbin/natcapd start$'
}

natcapd_clear_runtime() {
	rm -rf "$LOCKDIR"
	rm -f /tmp/trigger_natcapd_update.fifo /tmp/trigger_gfwlist_update.fifo /tmp/natcapd.running
}

case "$1" in
	running) natcapd_worker_pid >/dev/null; exit $? ;;
	start) natcapd_service_enabled || exit 0 ;;
	stop_daemon)
		worker=$(natcapd_worker_pid) || { natcapd_clear_runtime; exit $?; }
		read -r _ _ _ parent group session _ </proc/"$worker"/stat || exit 1
		# The init script starts NATCAPD in its own session. Stop its workers too.
		target=$worker
		if [ "$group" = "$session" ] && { [ "$parent" = 1 ] || [ "$group" = "$worker" ]; }; then
			target=-$group
		fi
		rm -f "$LOCKDIR/$worker"
		kill -TERM "$target" 2>/dev/null
		for attempt in 1 2 3 4 5; do
			kill -0 "$target" 2>/dev/null || break
			sleep 1
		done
		if kill -0 "$target" 2>/dev/null; then
			kill -KILL "$target" 2>/dev/null
			sleep 1
		fi
		natcapd_worker_pid >/dev/null && exit 1
		natcapd_clear_runtime || exit 1
		test -c "$DEV" || exit 0
		set -- stop
		;;
esac

natcapd_lock() {
	lock /var/run/natcapd.lock
	#LOG debug "$1 $2 (lock)"
}

natcapd_unlock() {
	#LOG debug "$1 $2 (unlock)"
	lock -u /var/run/natcapd.lock
}

# mytimeout [Time] [cmd]
mytimeout() {
	local to=$1
	local T=0
	local I=30
	if test $to -le $I; then
		I=$to
	fi
	shift
	if command -v timeout &>/dev/null; then
		while test -f $LOCKDIR/$PID; do
			if $TO $I $@ 2>/dev/null; then
				return 0
			else
				T=$((T+I))
				if test $T -ge $to; then
					return 0
				fi
			fi
		done
		return 1
	else
		sh -c "$@"
		return $?
	fi
}

natcapd_trigger()
{
	local path=$1
	local cmd=$2

	if command -v timeout &>/dev/null; then
		$TO 5 sh -c "echo $cmd >$path" 2>/dev/null
	else
		sh -c "echo $cmd >$path"
	fi
	return $?
}

natcapd_stop()
{
	echo stop
	echo clean >>$DEV
	#never stop kmod
	echo disabled=0 >>$DEV
	echo cn_domain_clean >>$DEV
	echo server1_use_peer=0 >$DEV

	ipset destroy natcap_proxy_iplist >/dev/null 2>&1
	ipset destroy localiplist >/dev/null 2>&1

	debug=$(uci get natcapd.default.debug 2>/dev/null || echo 3)
	udp_seq_lock=$(uci get natcapd.default.udp_seq_lock 2>/dev/null || echo 0)
	echo debug=$debug >>$DEV
	echo udp_seq_lock=$udp_seq_lock >>$DEV

	rm -f /tmp/dnsmasq*.d/accelerated-domains.gfwlist.dnsmasq.conf \
	/tmp/dnsmasq*.d/accelerated-domains.cnlist.dnsmasq.conf \
	/tmp/dnsmasq*.d/custom-domains.gfwlist.dnsmasq.conf \
	/tmp/dnsmasq*.d/custom-domains.bypasslist.dnsmasq.conf
	/etc/init.d/dnsmasq restart

	rm -f /tmp/natcapd.running
	return 0
}

b64encode() {
	base64 | tr -d '\n' | tr '=' '_'
}

txrx_vals_dump() {
	local tx1 rx1 tx2 rx2 tx rx

	[ -f /tmp/natcapd.txrx ] || echo "0 0" >/tmp/natcapd.txrx

	read tx1 rx1 < /tmp/natcapd.txrx

	set -- $(awk -F= '/flow_total_/ { print $2 }' "$DEV")
	tx2=$1
	rx2=$2

	tx1=$((tx1+0))
	rx1=$((rx1+0))
	tx2=$((tx2+0))
	rx2=$((rx2+0))

	tx=$((tx2 - tx1))
	rx=$((rx2 - rx1))

	if [ $tx2 -lt $tx1 ] || [ $rx2 -lt $rx1 ]; then
		tx=0
		rx=0
	fi

	echo "$tx $rx"
}

test -c $DEV || exit 1

natcapd_boot() {
	board_mac_addr=$(lua /usr/share/natcapd/board_mac.lua 2>/dev/null)
	if [ -n "$board_mac_addr" ]; then
		echo "default_mac_addr=$board_mac_addr" >"$DEV"
	fi

	client_mac=$board_mac_addr

	if [ -z "$client_mac" ]; then
		client_mac=$(awk -F= '/default_mac_addr/ { print $2 }' "$DEV")

		if [ "$client_mac" = "00:00:00:00:00:00" ] || [ -z "$client_mac" ]; then
			client_mac=$(uci get natcapd.default.default_mac_addr 2>/dev/null)

			for iface in eth0 eth1; do
				[ -z "$client_mac" ] && read client_mac <"/sys/class/net/$iface/address" 2>/dev/null
			done

			if [ -z "$client_mac" ]; then
				client_mac=$(head -c6 /dev/urandom | hexdump -e '/1 "%02X:"' | head -c17)
			fi

			if [ -n "$client_mac" ]; then
				uci set natcapd.default.default_mac_addr="$client_mac"
				uci commit natcapd
				echo "default_mac_addr=$client_mac" >"$DEV"
			fi
		fi

		if read eth_mac < /sys/class/net/eth0/address 2>/dev/null; then
			eth_mac=$(echo "$eth_mac" | tr a-f A-F)
			if [ "$client_mac" != "$eth_mac" ]; then
				client_mac=$eth_mac
				echo "default_mac_addr=$client_mac" >"$DEV"
			fi
		fi
	fi
}

[ x$1 = xboot ] && {
	natcapd_lock
	natcapd_boot
	natcapd_unlock
	exit 0
}

natcapd_lock
enabled="$(uci get natcapd.default.enabled 2>/dev/null || echo 0)"
[ "$1" = stop ] && enabled=0
led="$(uci get natcapd.default.led 2>/dev/null)"

client_mac=$(awk -F= '/default_mac_addr/ { print $2 }' "$DEV")
account="$(uci get natcapd.default.account 2>/dev/null)"
uhash=$(echo -n $client_mac$account | cksum | awk '{print $1}')
u_hash=$(uci get natcapd.default.u_hash 2>/dev/null || echo 0)
u_hash=$((u_hash))
[ "x$u_hash" = "x0" ] && u_hash=$uhash
echo u_hash=${u_hash} >>$DEV

u_mask=$(uci get natcapd.default.u_mask 2>/dev/null || echo 0)
u_mask=$((u_mask))
echo u_mask=${u_mask} >>$DEV

protocol=$(uci get natcapd.default.protocol 2>/dev/null || echo 0)
echo protocol=$protocol >>$DEV

# si_mask default 0xff000000
si_mask=$(uci get natcapd.default.si_mask 2>/dev/null || echo 0xff000000)
si_mask=$((si_mask))
echo si_mask=${si_mask} >>$DEV

# ni_mask default 0x00800000
ni_mask=$(uci get natcapd.default.ni_mask 2>/dev/null || echo 0x00800000)
ni_mask=$((ni_mask))
echo ni_mask=${ni_mask} >>$DEV
natcapd_unlock

ACC="$account"
CLI=$(echo $client_mac | tr a-f: A-F-)
MOD=$(grep '"id":' /etc/board.json | awk -F\" '{print $4}')

. /etc/openwrt_release
TAR=$(echo $DISTRIB_TARGET | sed 's/\//-/g')
VER=$(echo -n "$DISTRIB_ID-$DISTRIB_RELEASE-$DISTRIB_REVISION-$DISTRIB_CODENAME" | b64encode)

natcapd_get_flows()
{
	local IDX="$1"
	local TXRX=$(txrx_vals_dump | b64encode)
	URI="/router-update.cgi?cmd=getflows&acc=$ACC&cli=$CLI&idx=$IDX&txrx=$TXRX&mod=$MOD&tar=$TAR"
	$WGET181 --timeout=180 --ca-certificate=/tmp/cacert.pem -qO- "https://router-sh.ptpt52.com$URI"
}

natcapd_get_flows_last_30()
{
	local TXRX=$(txrx_vals_dump | b64encode)
	URI="/router-update.cgi?cmd=getflows_last_30&acc=$ACC&cli=$CLI&txrx=$TXRX&mod=$MOD&tar=$TAR"
	$WGET181 --timeout=180 --ca-certificate=/tmp/cacert.pem -qO- "https://router-sh.ptpt52.com$URI"
}

natcapd_get_flows_last_bill()
{
	local IDX="$1"
	local TXRX=$(txrx_vals_dump | b64encode)
	URI="/router-update.cgi?cmd=getflows_last_bill&acc=$ACC&cli=$CLI&idx=$IDX&txrx=$TXRX&mod=$MOD&tar=$TAR"
	$WGET181 --timeout=180 --ca-certificate=/tmp/cacert.pem -qO- "https://router-sh.ptpt52.com$URI"
}

activation_sn()
{
	local SN="$1"
	if $WGET61 --timeout=60 --ca-certificate=/tmp/cacert.pem -qO /tmp/yy.sn.json \
		"https://sdwan.ptpt52.com/v1/iot/dev/active?mac=$CLI&sn=$SN"; then
		lua /usr/share/natcapd/yy.sn.json.lua
	else
		echo "Network Fail!"
	fi
	test -e $LOCKDIR/debug || rm -f /tmp/yy.sn.json
}

[ x$1 = xget_flows0 ] && {
	natcapd_get_flows 0 || echo "Get data failed!"
	exit 0
}
[ x$1 = xget_flows1 ] && {
	natcapd_get_flows 1 || echo "Get data failed!"
	exit 0
}
[ x$1 = xget_flows_last_30 ] && {
	natcapd_get_flows_last_30 || echo "Get data failed!"
	exit 0
}
[ x$1 = xget_flows_last_bill ] && {
	natcapd_get_flows_last_bill $2 || echo "Get data failed!"
	exit 0
}

[ x$1 = xactivation_sn ] && {
	if [ "x$ACC" = "xdubai" ]; then
		activation_sn "$2"
	fi
	exit 0
}

natcap_setup_firewall()
{
	block_dns6="$(uci get natcapd.default.block_dns6 2>/dev/null || echo 0)"
	if [ "x$block_dns6" = "x1" ] && [ "$enabled" = "1" ]; then
		uci get firewall.natcap_dns1 &>/dev/null || {
			uci set firewall.natcap_dns1=rule
			uci set firewall.natcap_dns1.enabled='1'
			uci set firewall.natcap_dns1.name='IPV6 DNS OUTPUT'
			uci set firewall.natcap_dns1.family='ipv6'
			uci set firewall.natcap_dns1.dest_port='53'
			uci set firewall.natcap_dns1.target='DROP'
			uci set firewall.natcap_dns1.dest='wan'
			uci set firewall.natcap_dns2=rule
			uci set firewall.natcap_dns2.enabled='1'
			uci set firewall.natcap_dns2.name='IPV6 DNS FORWARD'
			uci set firewall.natcap_dns2.family='ipv6'
			uci set firewall.natcap_dns2.src='lan'
			uci set firewall.natcap_dns2.dest='wan'
			uci set firewall.natcap_dns2.dest_port='53'
			uci set firewall.natcap_dns2.target='DROP'
			uci commit firewall
			/etc/init.d/firewall reload
		}
	else
		uci delete firewall.natcap_dns1 &>/dev/null && {
			uci delete firewall.natcap_dns2 &>/dev/null
			uci commit firewall
			/etc/init.d/firewall reload
		}
	fi
}

cone_wan_ip() {
	full_cone_nat=$(uci get natcapd.default.full_cone_nat 2>/dev/null || echo 0)

	# Full-cone NAT also runs when the NATCAPD daemon is stopped.
	if ! natcapd_service_enabled; then
		if [ "$full_cone_nat" = 1 ]; then
			echo disabled=0 >"$DEV"
		else
			echo disabled=1 >"$DEV"
		fi
	fi

	if [ "$full_cone_nat" = "0" ]; then
		ipset destroy cone_wan_ip 2>/dev/null
		return
	fi

	ipset create cone_wan_ip hash:ip hashsize 32 maxelem 256 -exist
	ipset flush cone_wan_ip

	for dev in $(ip route show default | sed -n 's/.* dev \([[:alnum:]:.-]\+\).*/\1/p'); do
		for ip in $(ip -4 addr show dev "$dev" | awk '/inet /{print $2}' | cut -d/ -f1); do
			ipset add cone_wan_ip "$ip" -exist
		done
	done
}

[ x$1 = xcone_wan_ip ] && {
	cone_wan_ip
	exit 0
}

natcap_connected()
{
	local set_name="${1:-cniplist}"
	ipset list -n "$set_name" &>/dev/null || return 0
	for connected_network_v4 in $(ip route | awk '{print $1}' | egrep '[0-9]{1,3}(\.[0-9]{1,3}){3}'); do
		ipset -! add "$set_name" "$connected_network_v4" &>/dev/null
	done
}

[ x$1 = xnatcap_connected ] && {
	natcap_connected
	exit 0
}

natcap_setup_firewall
[ "$1" = stop ] && {
	natcapd_stop
	natcapd_service_enabled || cone_wan_ip
	exit 0
}
[ x$1 = xkill ] && natcapd_stop && {
	rm -rf $LOCKDIR
	sleep 1
	kill -TERM $(pgrep -f "^cat /tmp/trigger_gfwlist_update.fifo") > /dev/null 2>&1
	sleep 1
	kill -KILL $(pgrep -f "^cat /tmp/trigger_gfwlist_update.fifo") > /dev/null 2>&1
	exit 0
}

[ x$1 = xstart ] || {
	echo "usage: $0 start|stop"
	exit 0
}

gfw0_dns_magic_server=$(uci get natcapd.default.gfw0_dns_magic_server 2>/dev/null || echo 8.8.8.8)
gfw1_dns_magic_server=$(uci get natcapd.default.gfw1_dns_magic_server 2>/dev/null || echo 8.8.8.8)

add_server () {
	local server=$1
	local opt=$2
	local enc_mode=$3

	if echo $server | grep -q '\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)$'; then
		echo server 0 $server:0-$opt-$enc_mode >$DEV
	elif echo $server | grep -q '\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\):[0-9]\{1,5\}$'; then
		echo server 0 $server-$opt-$enc_mode >$DEV
	elif echo $server | grep -q '\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\):[0-9]\{1,5\}-[eo]$'; then
		echo server 0 $server-$enc_mode >$DEV
	elif echo $server | grep -q '\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\):[0-9]\{1,5\}-[eo]-[TU]-[UT]$'; then
		echo server 0 $server >$DEV
	fi
}

add_server1 () {
	local server=$1
	local opt=$2
	local enc_mode=$3

	if echo $server | grep -q '\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)$'; then
		echo server 1 $server:0-$opt-$enc_mode >$DEV
	elif echo $server | grep -q '\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\):[0-9]\{1,5\}$'; then
		echo server 1 $server-$opt-$enc_mode >$DEV
	elif echo $server | grep -q '\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\):[0-9]\{1,5\}-[eo]$'; then
		echo server 1 $server-$enc_mode >$DEV
	elif echo $server | grep -q '\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\):[0-9]\{1,5\}-[eo]-[TU]-[UT]$'; then
		echo server 1 $server >$DEV
	fi
}

# add_list_begin <0|1> <listname>
add_list_begin () {
	if [ "$1" == "0" ]; then
		ipset -n list $2 &>/dev/null || ipset -! create $2 nethash hashsize 1024 maxelem 65536
	else
		ipset destroy $2 2>/dev/null
		ipset -! create $2 nethash hashsize 1024 maxelem 65536
	fi
	ipset save $2 | grep "^add " >/tmp/add_${2}.${PID}.set
}
# add_list <listname> <item>
add_list () {
	echo add $1 $2 >>/tmp/add_${1}.${PID}.set
}
# add_list_file <listname> <file>
add_list_file () {
	for ip in $(cat "$2"); do
		echo add $1 $ip >>/tmp/add_${1}.${PID}.set
	done
}
# add_list_commit <0|1> <listname>
add_list_commit () {
	cat /tmp/add_${2}.${PID}.set | sort | uniq >/tmp/add_${2}.${PID}.set.tmp
	if [ "$1" == "0" ]; then
		ipset flush ${2} &>/dev/null
		ipset restore -f /tmp/add_${2}.${PID}.set.tmp
	else
		if grep -q "^add " /tmp/add_${2}.${PID}.set.tmp 2>/dev/null; then
			ipset flush ${2} &>/dev/null
			ipset restore -f /tmp/add_${2}.${PID}.set.tmp
		else
			ipset destroy ${2}
		fi
	fi
	rm -f /tmp/add_${2}.${PID}.set /tmp/add_${2}.${PID}.set.tmp
}

add_gfw_udp_port_list () {
	ipset -! add gfw_udp_port_list0 $1
}
add_app_list () {
	ipset -! add app_list0 $1
}
add_knocklist () {
	ipset -! add knocklist $1
}
add_gfwlist_domain () {
	echo server=/$1/$gfw0_dns_magic_server >>/tmp/dnsmasq.d/custom-domains.gfwlist.dnsmasq.conf
	echo ipset=/$1/gfwlist0 >>/tmp/dnsmasq.d/custom-domains.gfwlist.dnsmasq.conf
}

add_gfwlist1_domain () {
	echo server=/$1/$gfw1_dns_magic_server >>/tmp/dnsmasq.d/custom-domains.gfwlist.dnsmasq.conf
	echo ipset=/$1/gfwlist1 >>/tmp/dnsmasq.d/custom-domains.gfwlist.dnsmasq.conf
}

_reload_natcapd() {
	_restart_natcapd() {
		local bin=$1
		local uci_key=$2
		local dev_key=$3

		if command -v "$bin" &>/dev/null; then
			local port
			port=$(uci get "natcapd.default.${uci_key}" 2>/dev/null || echo 0)

			killall "$bin" &>/dev/null
			sleep 2

			if [ "$port" -gt 0 ] && [ "$port" -lt 65535 ]; then
				echo "${dev_key}=$port" >"$DEV"
				(
					"$bin" -I -l"$port" -t 900 &>/dev/null
					echo "${dev_key}=0" >"$DEV"
				) &
			fi
		fi
	}

	_restart_natcapd natcapd-server natcap_redirect_port natcap_redirect_port
	_restart_natcapd natcapd-client natcap_client_redirect_port natcap_client_redirect_port
}

# maps the 1st parameter so it only uses the bits allowed by the bitmask (2nd parameter)
# which means spreading the bits of the 1st parameter to only use the bits that are set to 1 in the 2nd parameter
# 0 0 0 0 0 1 0 1 (0x05) 1st parameter
# 1 0 1 0 1 0 1 0 (0xAA) 2nd parameter
#	 1   0   1		  result
natcap_id2mask() {
	local bit_msk bit_val result
	bit_val=0
	result=0
	for bit_msk in $(seq 0 31); do
		if [ $((($2>>bit_msk)&1)) = "1" ]; then
			if [ $((($1>>bit_val)&1)) = "1" ]; then
				result=$((result|(1<<bit_msk)))
			fi
			bit_val=$((bit_val+1))
		fi
	done
	printf "0x%x" $result
}

natcap_target2idx() {
	awk -v target="server 0 $1" '
	/^server 0 / {
		idx++
		if ($0 == target) {
			print idx
			found = 1
			exit
		}
	}
	END {
		if (!found) print 0
	}' "$DEV"
}

_clean_natcap_rules() {
	iptables-save -t mangle | awk '/comment natcap-rule/ && sub(/^-A /, "") { print }' | while read line; do
		iptables -t mangle -D $line
	done
}

_setup_natcap_rules() {
	local si_mask=$(uci get natcapd.default.si_mask 2>/dev/null || echo $((0xff000000)))
	si_mask=$((si_mask))
	if test $si_mask -eq 0; then
		return
	fi
	idx_mask=$(printf "0x%x" $si_mask)

	local id=0
	while uci get natcapd.@ruleset[$id].dst &>/dev/null; do
		local src target idx
		dst=$(uci get natcapd.@ruleset[$id].dst)
		src=$(uci get natcapd.@ruleset[$id].src)
		target=$(uci get natcapd.@ruleset[$id].target)
		echo "$target" | grep -q : || target="$target:65535-e-T-U"
		idx=$(natcap_target2idx $target)
		if test $idx -ne 0; then
			ipset -n list $dst &>/dev/null || {
				ipset destroy $dst &>/dev/null
				ipset create $dst hash:net family inet hashsize 1024 maxelem 16384
			}
			idx=$(natcap_id2mask $idx $idx_mask)
			if echo $src | grep -q '\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)'; then
				iptables -t mangle -A PREROUTING -m mark --mark 0x0/$idx_mask -m conntrack --ctstate NEW -s $src --match set --match-set $dst dst -m comment --comment "natcap-rule" -j MARK --set-xmark $idx/$idx_mask
			else
				iptables -t mangle -A PREROUTING -m mark --mark 0x0/$idx_mask -m conntrack --ctstate NEW -m mac --mac-source $src --match set --match-set $dst dst -m comment --comment "natcap-rule" -j MARK --set-xmark $idx/$idx_mask
			fi
		fi
		id=$((id+1))
	done

	local id=0
	while uci get natcapd.@rule[$id].src &>/dev/null; do
		local src target idx
		src=$(uci get natcapd.@rule[$id].src)
		target=$(uci get natcapd.@rule[$id].target)
		echo "$target" | grep -q : || target="$target:65535-e-T-U"
		idx=$(natcap_target2idx $target)
		if test $idx -ne 0; then
			idx=$(natcap_id2mask $idx $idx_mask)
			if echo $src | grep -q '\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)'; then
				iptables -t mangle -A PREROUTING -m mark --mark 0x0/$idx_mask -m conntrack --ctstate NEW -s $src -m comment --comment "natcap-rule" -j MARK --set-xmark $idx/$idx_mask
			else
				iptables -t mangle -A PREROUTING -m mark --mark 0x0/$idx_mask -m conntrack --ctstate NEW -m mac --mac-source $src -m comment --comment "natcap-rule" -j MARK --set-xmark $idx/$idx_mask
			fi
		fi
		id=$((id+1))
	done
}

get_rate_data()
{
	local cnt num unit
	echo -n $1 | grep -qi "bps$" || {
		num=$1
		echo -n $((num)) # assume num B/s
		return
	}
	cnt=$(echo -n $1 | wc -c || echo 0)
	test $cnt -le 4 && echo -n 0 && return # assume 0 B/s

	num=$(echo -n $1 | cut -c0-$((cnt-4)))
	unit=$(echo -n $1 | cut -c$((cnt-3))-$cnt | tr KMGBPS kmgbps)
	case $unit in
		"kbps")
			num=$((num*128))
		;;
		"mbps")
			num=$((num*128*1024))
		;;
		"gbps")
			num=$((num*128*1024*1024))
		;;
		*)
			num=$((num/8))
		;;
	esac
	echo -n $num # assume num bps
}

test -c /dev/natcap_peer_ctl && {
	peer_mode=$(uci get natcapd.default.peer_mode 2>/dev/null || echo 0)
	peer_max_pmtu=$(uci get natcapd.default.peer_max_pmtu 2>/dev/null || echo 1440)
	peer_sni_ban=$(uci get natcapd.default.peer_sni_ban 2>/dev/null || echo 0)
	peer_subtype=$(uci get natcapd.default.peer_subtype 2>/dev/null || echo 0)
	peer_dns_server=$(uci get natcapd.default.peer_dns_server 2>/dev/null || echo 0)
	echo peer_mode=${peer_mode} >/dev/natcap_peer_ctl
	echo peer_max_pmtu=${peer_max_pmtu} >/dev/natcap_peer_ctl
	echo peer_sni_ban=${peer_sni_ban} >/dev/natcap_peer_ctl
	echo peer_subtype=${peer_subtype} >/dev/natcap_peer_ctl
	echo peer_dns_server=${peer_dns_server} >/dev/natcap_peer_ctl
}

dns_proxy_server_reload () {
	dns_proxy_server=$(uci get natcapd.default.dns_proxy_server 2>/dev/null || echo 0.0.0.0:0-o-T-T)
	echo dns_proxy_server=$dns_proxy_server >>$DEV
}

test -c $DEV && {
	natcap_max_pmtu=$(uci get natcapd.default.max_pmtu 2>/dev/null || echo 1440)
	echo natcap_max_pmtu=${natcap_max_pmtu} >$DEV

	dns_proxy_server_reload

	ignorelist_file=$(uci get natcapd.default.ignorelist_file 2>/dev/null)
	ignorelist=$(uci get natcapd.default.ignorelist 2>/dev/null)
	add_list_begin 1 ignorelist
	for g in $ignorelist; do
		add_list ignorelist $g
	done
	for g in $ignorelist_file; do
		add_list_file ignorelist $g
	done
	add_list_commit 1 ignorelist

	ni_forward=$(uci get natcapd.default.ni_forward 2>/dev/null || echo 0)
	ni_forward=$((ni_forward))
	echo ni_forward=${ni_forward} >>$DEV
}

cn_domain_setup() {
	local memtotal=$(awk '/MemTotal/ {print $2}' /proc/meminfo)
	local retry=2
	#local URL=https://github.com/ptpt52/natcap/raw/master/accelerated-domains.china.raw.build.gz
	local URL=https://downloads.x-wrt.com/rom/cn_domain/v1/accelerated-domains.china.raw.build.gz

	#mem less than 64M
	if test $memtotal -le 65536; then
		return
	fi

	lock /var/run/natcapd.cn_domain.lock
	while :; do
	ping -q -W3 -c1 8.8.8.8 || ping -q -W3 -c1 119.29.29.29 || ping -q -W3 -c1 1.1.1.1 || { sleep 11 && continue; }
	$WGET181 --timeout=180 --no-check-certificate -qO /tmp/cn_domain.raw.build.gz \
		"$URL" && {
			gzip -d /tmp/cn_domain.raw.build.gz
			echo cn_domain_raw=/tmp/cn_domain.raw.build >>$DEV
			sleep 1
			rm -f /tmp/cn_domain.raw.build
			logger -t "natcapd" "cn_domain_raw reload success"
			break
		}
	retry=$((retry-1))
	URL=https://github.com/ptpt52/natcap/raw/master/accelerated-domains.china.raw.build.gz
	test $retry -eq 0 && {
		logger -t "natcapd" "cn_domain_raw reload failed"
		break
	}
	done
	lock -u /var/run/natcapd.cn_domain.lock
}

ipset -n list wechat_iplist &>/dev/null || ipset -! create wechat_iplist iphash hashsize 1024 maxelem 65536

test -n "$led" && echo "$enabled" >>"$led"

if [ "x$enabled" = "x0" ] && test -c $DEV; then
	natcapd_lock
	natcapd_stop
	rm -f /tmp/natcapd_to_cn

	_reload_natcapd
	natcapd_unlock
elif test -c $DEV; then
	natcapd_lock
	echo disabled=0 >>$DEV
	touch /tmp/natcapd.running
	udp_seq_lock=$(uci get natcapd.default.udp_seq_lock 2>/dev/null || echo 0)
	debug=$(uci get natcapd.default.debug 2>/dev/null || echo 3)
	enable_encryption=$(uci get natcapd.default.enable_encryption 2>/dev/null || echo 1)
	server_persist_timeout=$(uci get natcapd.default.server_persist_timeout 2>/dev/null || echo 300)
	server_persist_lock=$(uci get natcapd.default.server_persist_lock 2>/dev/null || echo 0)
	dns_proxy_drop=$(uci get natcapd.default.dns_proxy_drop 2>/dev/null || echo 0)
	peer_multipath=$(uci get natcapd.default.peer_multipath 2>/dev/null || echo 0)
	tx_speed_limit=$(uci get natcapd.default.tx_speed_limit 2>/dev/null || echo 0)
	rx_speed_limit=$(uci get natcapd.default.rx_speed_limit 2>/dev/null || echo 0)
	tx_pkts_threshold=$(uci get natcapd.default.tx_pkts_threshold 2>/dev/null || echo 128)
	rx_pkts_threshold=$(uci get natcapd.default.rx_pkts_threshold 2>/dev/null || echo 512)
	touch_timeout=$(uci get natcapd.default.touch_timeout 2>/dev/null || echo 32)
	servers=$(uci get natcapd.default.server 2>/dev/null)
	servers1=$(uci get natcapd.default.server1 2>/dev/null)
	dns_server=$(uci get natcapd.default.dns_server 2>/dev/null)
	knocklist=$(uci get natcapd.default.knocklist 2>/dev/null)
	dnsdroplist=$(uci get natcapd.default.dnsdroplist 2>/dev/null)
	gfwlist_domain=$(uci get natcapd.default.gfwlist_domain 2>/dev/null)
	gfwlist1_domain=$(uci get natcapd.default.gfwlist1_domain 2>/dev/null)
	gfwlist1_host=$(uci get natcapd.default.gfwlist1_host 2>/dev/null)
	gfwlist_host=$(uci get natcapd.default.gfwlist_host 2>/dev/null)
	gfwlist_file=$(uci get natcapd.default.gfwlist_file 2>/dev/null)
	gfwlist=$(uci get natcapd.default.gfwlist 2>/dev/null)
	gfwlist=$(uci get natcapd.default.gfwlist 2>/dev/null)
	gfwlist1_file=$(uci get natcapd.default.gfwlist1_file 2>/dev/null)
	gfwlist1=$(uci get natcapd.default.gfwlist1 2>/dev/null)
	gfw_udp_port_list=$(uci get natcapd.default.gfw_udp_port_list 2>/dev/null)
	bypasslist_domain_file=$(uci get natcapd.default.bypasslist_domain_file 2>/dev/null)
	bypasslist_domain=$(uci get natcapd.default.bypasslist_domain 2>/dev/null)
	bypasslist=$(uci get natcapd.default.bypasslist 2>/dev/null)
	app_bypass_list=$(uci get natcapd.default.app_bypass_list 2>/dev/null)
	app_list=$(uci get natcapd.default.app_list 2>/dev/null)
	encode_mode=$(uci get natcapd.default.encode_mode 2>/dev/null || echo 0)
	udp_encode_mode=$(uci get natcapd.default.udp_encode_mode 2>/dev/null || echo 0)
	sproxy=$(uci get natcapd.default.sproxy 2>/dev/null || echo 0)
	access_to_cn=$(uci get natcapd.default.access_to_cn 2>/dev/null || echo 0)
	full_proxy=$(uci get natcapd.default.full_proxy 2>/dev/null || echo 0)
	server1_use_peer=$(uci get natcapd.default.server1_use_peer 2>/dev/null || echo 0) #use 11
	cn_domain_enabled=$(uci get natcapd.default.cn_domain_enabled 2>/dev/null || echo 1)
	[ x$encode_mode = x0 ] && encode_mode=T
	[ x$encode_mode = x1 ] && encode_mode=U
	[ x$udp_encode_mode = x0 ] && udp_encode_mode=U
	[ x$udp_encode_mode = x1 ] && udp_encode_mode=T

	tx_speed_limit=$(get_rate_data "$tx_speed_limit")
	rx_speed_limit=$(get_rate_data "$rx_speed_limit")

	encode_http_only=$(uci get natcapd.default.encode_http_only 2>/dev/null || echo 0)
	http_confusion=$(uci get natcapd.default.http_confusion 2>/dev/null || echo 0)
	htp_confusion_host=$(uci get natcapd.default.htp_confusion_host 2>/dev/null || echo bing.com)
	cnipwhitelist_mode=$(uci get natcapd.default.cnipwhitelist_mode 2>/dev/null || echo 0)

	macfilter=$(uci get natcapd.default.macfilter 2>/dev/null)
	maclist=$(uci get natcapd.default.maclist 2>/dev/null)
	ipfilter=$(uci get natcapd.default.ipfilter 2>/dev/null)
	iplist=$(uci get natcapd.default.iplist 2>/dev/null)
	proxy_iplist=$(uci get natcapd.default.proxy_iplist 2>/dev/null)

	cniplist_set=/usr/share/natcapd/cniplist.set
	if [ x$access_to_cn = x1 ]; then
		cnipwhitelist_mode=1
		cniplist_set=/usr/share/natcapd/C_cniplist.set
		rm /tmp/dnsmasq*.d/accelerated-domains.gfwlist.dnsmasq.conf 2>/dev/null && \
		/etc/init.d/dnsmasq restart
		rm -f $LOCKDIR/gfwlist
	fi
	if [ x$full_proxy = x1 ]; then
		cnipwhitelist_mode=1
		cniplist_set=/usr/share/natcapd/local.set
	fi

	if [ x$cnipwhitelist_mode = x2 ]; then
		cniplist_set=/usr/share/natcapd/local.set
	fi

	ipset destroy dnsdroplist &>/dev/null
	if test -n "$dnsdroplist"; then
		ipset -n list dnsdroplist &>/dev/null || ipset -! create dnsdroplist nethash hashsize 64 maxelem 1024
		for d in $dnsdroplist; do
			ipset -! add dnsdroplist $d
		done
	fi

	ipset destroy gfw_udp_port_list0 &>/dev/null
	if test -n "$gfw_udp_port_list"; then
		ipset -n list gfw_udp_port_list0 &>/dev/null || ipset -! create gfw_udp_port_list0 bitmap:port range 0-65535
	fi

	ipset destroy app_list0 &>/dev/null
	if test -n "$app_list"; then
		ipset -n list app_list0 &>/dev/null || ipset -! create app_list0 hash:net,port hashsize 1024 maxelem 65536
	fi

	ipset destroy app_bypass_list &>/dev/null
	if test -n "$app_bypass_list"; then
		ipset -n list app_bypass_list &>/dev/null || ipset -! create app_bypass_list hash:net,port hashsize 1024 maxelem 65536
		for a in $app_bypass_list; do
			ipset -! add app_bypass_list $a
		done
	fi

	ipset -n list knocklist &>/dev/null || ipset -! create knocklist iphash hashsize 64 maxelem 1024
	ipset -n list bypasslist &>/dev/null || ipset -! create bypasslist nethash hashsize 1024 maxelem 65536
	for d in $bypasslist; do
		ipset -! add bypasslist $d
	done

	ipset destroy natcap_proxy_iplist >/dev/null 2>&1
	ipset destroy localiplist >/dev/null 2>&1
	if test -n "$proxy_iplist"; then
		ipset -! create natcap_proxy_iplist nethash hashsize 64 maxelem 1024
		for n in $proxy_iplist; do
			ipset -! add natcap_proxy_iplist "$n"
		done
	fi

	if ipset -n list natcap_proxy_iplist >/dev/null 2>&1; then
		echo 'create localiplist hash:net family inet hashsize 4096 maxelem 65536' >/tmp/localiplist.set
		(ip route | grep -o '\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)/[0-9]\{1,2\}'; \
		cat /usr/share/natcapd/local.set) | sort | uniq | sed 's/^/add localiplist /' >>/tmp/localiplist.set
		ipset restore -f /tmp/localiplist.set
		rm -f /tmp/localiplist.set
		natcap_connected localiplist
	fi

	ipset destroy cniplist &>/dev/null
	echo 'create cniplist hash:net family inet hashsize 4096 maxelem 65536' >/tmp/cniplist.set
	(ip route | grep -o '\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)/[0-9]\{1,2\}'; \
	cat "$cniplist_set") | sort | uniq | sed 's/^/add cniplist /' >>/tmp/cniplist.set
	ipset restore -f /tmp/cniplist.set
	rm -f /tmp/cniplist.set
	natcap_connected

	echo debug=$debug >>$DEV
	echo clean >>$DEV
	echo udp_seq_lock=$udp_seq_lock >>$DEV
	echo server_persist_timeout=$server_persist_timeout >>$DEV
	echo server_persist_lock=$server_persist_lock >>$DEV
	echo dns_proxy_drop=$dns_proxy_drop >>$DEV
	echo peer_multipath=$peer_multipath >>$DEV
	echo tx_speed_limit=$tx_speed_limit >>$DEV
	echo rx_speed_limit=$rx_speed_limit >>$DEV
	echo tx_pkts_threshold=$tx_pkts_threshold >>$DEV
	echo rx_pkts_threshold=$rx_pkts_threshold >>$DEV
	echo natcap_touch_timeout=$touch_timeout >>$DEV
	echo sproxy=$sproxy >$DEV
	echo server1_use_peer=$server1_use_peer >$DEV
	test -n "$dns_server" && echo dns_server=$dns_server >$DEV

	echo encode_http_only=$encode_http_only >>$DEV
	echo http_confusion=$http_confusion >>$DEV
	echo htp_confusion_host=$htp_confusion_host >>$DEV
	echo cnipwhitelist_mode=$cnipwhitelist_mode >>$DEV

	test -n "$maclist" && {
		ipset -n list natcap_maclist &>/dev/null || ipset -! create natcap_maclist machash hashsize 64 maxelem 1024
		ipset flush natcap_maclist
		for m in $maclist; do
			ipset -! add natcap_maclist $m
		done
	}
	if [ x"$macfilter" == xallow ]; then
		echo macfilter=1 >>$DEV
	elif [ x"$macfilter" == xdeny ]; then
		echo macfilter=2 >>$DEV
	else
		echo macfilter=0 >>$DEV
		ipset destroy natcap_maclist &>/dev/null
	fi

	test -n "$iplist" && {
		ipset -n list natcap_iplist &>/dev/null || ipset -! create natcap_iplist nethash hashsize 64 maxelem 1024
		ipset flush natcap_iplist
		for n in $iplist; do
			ipset -! add natcap_iplist $n
		done
	}
	if [ x"$ipfilter" == xallow ]; then
		echo ipfilter=1 >>$DEV
	elif [ x"$ipfilter" == xdeny ]; then
		echo ipfilter=2 >>$DEV
	else
		echo ipfilter=0 >>$DEV
		ipset destroy natcap_iplist &>/dev/null
	fi

	opt="o"
	[ "x$enable_encryption" = x1 ] && opt='e'
	for server in $servers; do
		add_server $server $opt $encode_mode-$udp_encode_mode
		g="${server%%:*}"
		add_knocklist $g
	done

	for server in $(cat /tmp/natcapd_extra_servers 2>/dev/null); do
		add_server $server $opt $encode_mode-$udp_encode_mode
	done

	for server in $servers1; do
		add_server1 $server $opt $encode_mode-$udp_encode_mode
		g="${server%%:*}"
		add_knocklist $g
	done

	for k in $knocklist; do
		add_knocklist $k
	done

	add_list_begin 0 gfwlist0
	for g in $gfwlist; do
		add_list gfwlist0 $g
	done
	for g in $gfwlist_file; do
		add_list_file gfwlist0 $g
	done
	add_list_commit 0 gfwlist0

	add_list_begin 1 gfwlist1
	for g in $gfwlist1; do
		add_list gfwlist1 $g
	done
	for g in $gfwlist1_file; do
		add_list_file gfwlist1 $g
	done
	add_list_commit 1 gfwlist1

	for g in $gfw_udp_port_list; do
		add_gfw_udp_port_list $g
	done
	for a in $app_list; do
		add_app_list $a
	done

	rm -f /tmp/dnsmasq*.d/custom-domains.bypasslist.dnsmasq.conf
	mkdir -p /tmp/dnsmasq.d
	touch /tmp/dnsmasq.d/custom-domains.bypasslist.dnsmasq.conf
	if [ -f "$bypasslist_domain_file" ]; then
		awk '{print "ipset=/"$1"/bypasslist"}' "$bypasslist_domain_file" >>/tmp/dnsmasq.d/custom-domains.bypasslist.dnsmasq.conf
	fi
	for d in $bypasslist_domain; do
		echo ipset=/$d/bypasslist >>/tmp/dnsmasq.d/custom-domains.bypasslist.dnsmasq.conf
	done

	rm -f /tmp/dnsmasq*.d/custom-domains.gfwlist.dnsmasq.conf
	mkdir -p /tmp/dnsmasq.d
	touch /tmp/dnsmasq.d/custom-domains.gfwlist.dnsmasq.conf
	for d in $gfwlist_domain; do
		add_gfwlist_domain $d
	done
	for h in $gfwlist_host; do
		if [ -f "$h" ]; then
			awk -v srv="$gfw0_dns_magic_server" '{print "server=/"$1"/"srv"\nipset=/"$1"/gfwlist0"}' "$h" >>/tmp/dnsmasq.d/custom-domains.gfwlist.dnsmasq.conf
		fi
	done

	for d in $gfwlist1_domain; do
		add_gfwlist1_domain $d
	done
	for h in $gfwlist1_host; do
		if [ -f "$h" ]; then
			awk -v srv="$gfw1_dns_magic_server" '{print "server=/"$1"/"srv"\nipset=/"$1"/gfwlist1"}' "$h" >>/tmp/dnsmasq.d/custom-domains.gfwlist.dnsmasq.conf
		fi
	done

	#reload dnsmasq
	if test -p /tmp/trigger_gfwlist_update.fifo; then
		natcapd_trigger '/tmp/trigger_gfwlist_update.fifo' all
	fi

	_reload_natcapd

	_clean_natcap_rules
	_setup_natcap_rules

	if [ $cn_domain_enabled = 1 ]; then
		[ x$full_proxy != x1 -a x$cnipwhitelist_mode != x2 ] && \
		cn_domain_setup &
	fi
	natcapd_unlock
fi

#reload cone_nat_unused
test -f /usr/share/natcapd/natcapd.cone_nat_unused.sh && sh /usr/share/natcapd/natcapd.cone_nat_unused.sh init
cone_wan_ip

cd /tmp

cleanup () {
	if rm -rf $LOCKDIR; then
		echo "Finished"
	else
		echo "Failed to remove lock directory '$LOCKDIR'"
		return 1
	fi
}

nslookup_check () {
	local domain ipaddr
	domain=${1-www.baidu.com}
	ipaddr=$(nslookup $domain 2>/dev/null | grep "$domain" -A5 | grep Address | grep -o '\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)' -m1)
	test -n "$ipaddr" || {
		ipaddr=$(nslookup $domain 119.29.29.29 2>/dev/null | grep "$domain" -A5 | grep Address | grep -o '\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)' -m1)
		test -n "$ipaddr" || {
			ipaddr=$(nslookup $domain 8.8.8.8 2>/dev/null | grep "$domain" -A5 | grep Address | grep -o '\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)' -m1)
		}
		test -n "$ipaddr" || {
			ipaddr=$(nslookup $domain 1.1.1.1 2>/dev/null | grep "$domain" -A5 | grep Address | grep -o '\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)' -m1)
		}
	}
	test -n "$ipaddr" || ipaddr=$(echo -n $domain | grep -o '\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)')
	echo "$ipaddr"
}

nslookup_check_local () {
	local domain ipaddr
	domain=${1-www.baidu.com}
	ipaddr=$(busybox nslookup $domain 2>/dev/null | grep "$domain" -A5 | grep Address | grep -o '\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)' -m1)
	test -n "$ipaddr" || {
		ipaddr=$(busybox nslookup $domain 119.29.29.29 2>/dev/null | grep "$domain" -A5 | grep Address | grep -o '\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)' -m1)
		test -n "$ipaddr" || {
			ipaddr=$(busybox nslookup $domain 8.8.8.8 2>/dev/null | grep "$domain" -A5 | grep Address | grep -o '\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)' -m1)
		}
		test -n "$ipaddr" || {
			ipaddr=$(busybox nslookup $domain 1.1.1.1 2>/dev/null | grep "$domain" -A5 | grep Address | grep -o '\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)' -m1)
		}
	}
	test -n "$ipaddr" || ipaddr=$(echo -n $domain | grep -o '\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)')
	echo "$ipaddr"
}

dns_proxy_check () {
	test -c $DEV || return
	grep -q "dns_proxy_server=[1-9]" "$DEV" || return
	#check dns
	$TO 10 nslookup $(date +%s).dev.x-wrt.com | grep ".dev.x-wrt.com" -A5 | grep Address || \
	$TO 8 nslookup $(date +%s).dev.x-wrt.com | grep ".dev.x-wrt.com" -A5 | grep Address || \
	$TO 5 nslookup $(date +%s).dev.x-wrt.com | grep ".dev.x-wrt.com" -A5 | grep Address || {
		logger -t "natcapd" "dns_proxy_server failed to lookup for x.dev.x-wrt.com"
		natcapd_lock
		test -c $DEV && echo dns_proxy_server=0.0.0.0:0-e-T-T >$DEV
		natcapd_unlock
		sleep 60
		logger -t "natcapd" "restart dns_proxy_server"
		natcapd_lock
		dns_proxy_server_reload
		natcapd_unlock
	}
}

gfwlist_update_main () {
	local cmd
	test -f /tmp/natcapd.running && sh /usr/share/natcapd/gfwlist_update.sh
	while :; do
		test -f $LOCKDIR/$PID || return 0
		test -p /tmp/trigger_gfwlist_update.fifo || { sleep 1 && continue; }
		cmd="$(mytimeout 86340 cat /tmp/trigger_gfwlist_update.fifo)"
		test -f /tmp/natcapd.running && {
			case "$cmd" in
				"gfwlist")
					sh /usr/share/natcapd/gfwlist_update.sh
				;;
				"cnlist")
					sh /usr/share/natcapd/cnlist_update.sh
				;;
				*)
					sh /usr/share/natcapd/gfwlist_update.sh
					sh /usr/share/natcapd/cnlist_update.sh
				;;
			esac
		}

		#update /etc/hosts
		output=/etc/hosts
		test -d /tmp/hosts && output=/tmp/hosts/natcapd
		res=$(nslookup_check services.googleapis.com)
		if test -n "$res"; then
			sed -i "/services.googleapis.cn/d" $output
			echo $res services.googleapis.cn >>$output
		fi
		res=$(nslookup_check google.com)
		if test -n "$res"; then
			sed -i "/google.cn/d" $output
			echo $res google.cn >>$output
		fi

		#check and limit
		FL=$(uci get natcapd.default.server_flow_limit 2>/dev/null || echo 0)
		FB=$(uci get natcapd.default.server_flow_bill 2>/dev/null || echo 1)
		test $FL -gt 0 && {
			natcapd_get_flows_last_bill $FB | tail -n1 | while read line; do
				# 2020-11-22 23:11:05,217729,721049,193223582003
				logger -t "natcapd" "FLOWS: $line"
				flows=${line##*,}
				flows=$((flows+0))
				natcapd_lock
				if test $flows -ge $FL; then
					logger -t "natcapd" "FLOWS: server_flow_stop=1"
					echo server_flow_stop=1  >$DEV
				else
					echo server_flow_stop=0  >$DEV
					logger -t "natcapd" "FLOWS: server_flow_stop=0"
				fi
				natcapd_unlock
			done
		}
	done
}

natcapd_first_boot() {
	test -e /tmp/xx.tmp.json && return 0
	mkdir $LOCKDIR/watcher.lck &>/dev/null || return 0
	local run=0
	while :; do
		ping -q -W3 -c1 119.29.29.29 &>/dev/null || \
			ping -q -W3 -c1 8.8.8.8 &>/dev/null || \
			ping -q -W3 -c1 1.1.1.1 &>/dev/null || \
			ping -q -W3 -c1 www.baidu.com &>/dev/null || \
			ping -q -W3 -c1 -t1 -s1 router-sh.ptpt52.com || {
			# restart ping after 8 secs
			sleep 8
		}
		[ x$run = x1 ] || {
			run=1
			test -p /tmp/trigger_natcapd_update.fifo && natcapd_trigger '/tmp/trigger_natcapd_update.fifo'
			sleep 5
		}
		test -f /tmp/natcapd.running || break
		test -f $LOCKDIR/gfwlist && test -f $LOCKDIR/cnlist && break
		test -f $LOCKDIR/gfwlist || {
			test -p /tmp/trigger_gfwlist_update.fifo && natcapd_trigger '/tmp/trigger_gfwlist_update.fifo' gfwlist
		}
		test -f $LOCKDIR/cnlist || {
			test -p /tmp/trigger_gfwlist_update.fifo && natcapd_trigger '/tmp/trigger_gfwlist_update.fifo' cnlist
		}
		sleep 120
	done
	rmdir $LOCKDIR/watcher.lck
}

txrx_vals() {
	local tx1 rx1 tx2 rx2 tx rx

	[ -f /tmp/natcapd.txrx ] || echo "0 0" > /tmp/natcapd.txrx

	read tx1 rx1 < /tmp/natcapd.txrx

	set -- $(awk -F= '/flow_total_/ { print $2 }' "$DEV")
	tx2=$1
	rx2=$2

	tx1=$((tx1+0))
	rx1=$((rx1+0))
	tx2=$((tx2+0))
	rx2=$((rx2+0))

	tx=$((tx2 - tx1))
	rx=$((rx2 - rx1))

	if [ "$tx2" -lt "$tx1" ] || [ "$rx2" -lt "$rx1" ]; then
		tx=0
		rx=0
	fi

	echo "$tx $rx"

	cp /tmp/natcapd.txrx /tmp/natcapd.txrx.old
	echo "$tx2 $rx2" > /tmp/natcapd.txrx
}

peer_check() {
	PINGH=$(uci get natcapd.default.peer_host)
	PINGH=$(for hh in $PINGH; do echo $hh; done | head -n1)
	test -n "$PINGH" || PINGH=ec2ns.ptpt52.com

	res=$(nslookup_check $PINGH)
	test -n "$res" || res=$(nslookup_check_local $PINGH)
	test -n "$res" && PINGH=$res

	up1=$(ping -W2 -c2 -q www.baidu.com 2>&1 | awk '/packets received/ {print $4}')
	up1=$((up1+0))
	if test $up1 -eq 2; then
		up2=$(ping -W5 -c5 -s1 -t1 -q $PINGH 2>&1 | awk '/packets received/ {print $4}')
		up2=$((up2+0))
		if test $up2 -lt 2; then
			# peer offline change mode
			peer_mode=$(grep peer_mode= /dev/natcap_peer_ctl | cut -d= -f2)
			test -n "$peer_mode" && {
				echo peer_mode=$((!peer_mode)) >/dev/natcap_peer_ctl
			}
		fi
	fi
}

peer_upstream_check() {
	local UH=$(uci get natcapd.default.peer_upstream_host)
	test -n "$UH" || UH=ec2ns.ptpt52.com
	local UHI=$(nslookup_check $UH)
	if test -n "$UHI"; then
		test -c /dev/natcap_peer_ctl && echo peer_upstream_auth_ip=$UHI >/dev/natcap_peer_ctl
	fi
}

ping_cli() {
	local idx=0
	local peer_mark_connected=1
	PING="$TO 30 ping"
	while :; do
		test -f $LOCKDIR/$PID || return 0
		dns_proxy_check &
		PINGH=$(uci get natcapd.default.peer_host 2>/dev/null)
		PINGM=$(uci get natcapd.default.peer_mark 2>/dev/null)
		PINGM=$((PINGM))
		[ "$PINGM" = "0" ] && PINGM=""
		if test -n "$PINGM"; then
			test $peer_mark_connected -eq 0 && test $((idx%2)) -eq 1 && PINGM=
		fi
		peer_mark_connected=0
		test -n "$PINGH" || PINGH=ec2ns.ptpt52.com

		IFACE6S=$(ip -6 r | awk '/default/ {for(i=1;i<=NF;i++) if($i=="dev") print $(i+1)}' | sort -u)
		LIP6=""
		for IFACE6 in $IFACE6S; do
			for lip in $(ip -6 addr list dev $IFACE6 | awk '/inet6.*scope.*global/ {print $2}'); do
				LIP6="${lip%%/*}"
				break
			done
		done
		if test -n "${LIP6}"; then
			ping6 -I ${LIP6} -t1 -s1 -w1 -q 3f99:AABB:CCDD:EEFF::
		else
			ping6 -t1 -s1 -w1 -q 3f99:AABB:CCDD:EEFF::
		fi

		if [ "$(echo $PINGH | wc -w)" = "1" ]; then
			PINGIP=$(nslookup_check_local $PINGH)
			recv1=$($PING ${PINGM:+-m $PINGM} -t1 -s25 -c25 -W1 $PINGH | awk '/packets received/ {print $4}')
			recv2=$(test -n "$PINGIP" && $PING ${PINGM:+-m $PINGM} -t1 -s25 -c25 -W1 $PINGIP | awk '/packets received/ {print $4}')
			test -n "$PINGM" && test $((recv1+recv2)) -ge 1 && peer_mark_connected=1
			sleep 1
		else
			for hh in $PINGH; do
				(
				hhip=$(nslookup_check_local $hh)
				$PING ${PINGM:+-m $PINGM} -t1 -s25 -c25 -W1 -q "$hh"
				test -n "$hhip" && \
				$PING ${PINGM:+-m $PINGM} -t1 -s25 -c25 -W1 -q "$hhip"
				) &
			done
			sleep 34
		fi
		# about every 160 secs do peer_check
		PEER_CHECK=$(uci get natcapd.default.peer_check 2>/dev/null || echo 0)
		if test $((idx%10)) -eq 2 && [ "x$PEER_CHECK" = "x1" ]; then
			peer_check &
		fi
		if test $((idx%15)) -eq 7; then
			peer_upstream_check &
		fi
		idx=$((idx+1))
	done
}

main_trigger() {
	local log=0
	local SEQ=0
	local hostip
	local built_in_server
	local crashlog=205
	crashlog="$(awk '/^# Version:/ {split($3, a, "-"); print a[1]; exit}' "$DEV")-$crashlog"
	crashlog="${crashlog#-}"
	test -e /sys/kernel/debug/crashlog || test -e /tmp/pstore || crashlog=0
	cp /usr/share/natcapd/cacert.pem /tmp/cacert.pem
	while :; do
		test -f $LOCKDIR/$PID || return 0
		test -p /tmp/trigger_natcapd_update.fifo || { sleep 1 && continue; }
		ping -q -W3 -c1 8.8.8.8 || ping -q -W3 -c1 119.29.29.29 || ping -q -W3 -c1 1.1.1.1 || { sleep 11 && continue; }
		mytimeout 660 'cat /tmp/trigger_natcapd_update.fifo' >/dev/null && {
			natcapd_service_enabled || return 0
			rm -f /tmp/xx.tmp.json
			rm -f /tmp/nohup.out
			SP=$(uci get dropbear.@dropbear[0].Port 2>/dev/null)
			HSET=$(cat /usr/share/natcapd/cniplist.set /usr/share/natcapd/C_cniplist.set /usr/share/natcapd/local.set | cksum | awk '{print $1}')
			enabled="$(uci get natcapd.default.enabled 2>/dev/null || echo 0)"
			[ "$enabled" = "0" ] && HSET="" #do not fetch HSET if not natcap enabled
			HKEY=$(cat /etc/uhttpd.crt /etc/uhttpd.key | cksum | awk '{print $1}')
			IFACES=$(ip r | awk '/default/ {for(i=1;i<=NF;i++) if($i=="dev") print $(i+1)}' | sort -u)
			LIP=""
			for IFACE in $IFACES; do
				for lip in $(ip -4 addr list dev $IFACE | awk '/inet.*scope.*global/ {print $2}'); do
					LIP="$LIP,$lip"
				done
			done
			LIP=${LIP#,}

			IFACE6S=$(ip -6 r | awk '/default/ {for(i=1;i<=NF;i++) if($i=="dev") print $(i+1)}' | sort -u)
			LIP6=""
			for IFACE6 in $IFACE6S; do
				for lip in $(ip -6 addr list dev $IFACE6 | awk '/inet6.*scope.*global/ {print $2}'); do
					LIP6="$LIP6,$lip"
				done
			done
			LIP6=${LIP6#,}

			SFS=$(grep server_flow_stop "$DEV" | cut -d= -f2)
			#checking extra run status
			UP=$(awk -F. '{print $1}' /proc/uptime)

			SRV="$(grep current_server /dev/natcap_ctl | grep -o '\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)')"
			SRV=$(echo $SRV)
			SRV=$(echo $SRV | sed 's/ /%20/g')
			TXRX=$(txrx_vals | b64encode)
			CV=$(uci get natcapd.default.config_version 2>/dev/null)
			ACC=$(uci get natcapd.default.account 2>/dev/null)
			hostip=$(nslookup_check router-sh.ptpt52.com)
			test -n "$hostip" || \
			hostip=$(nslookup_check_local router-sh.ptpt52.com)
			built_in_server=$(uci get natcapd.default._built_in_server)
			test -n "$built_in_server" || built_in_server=119.29.195.202
			test -n "$hostip" || hostip=$built_in_server
			ipset add bypasslist $built_in_server 2>/dev/null
			ipset add bypasslist $hostip 2>/dev/null
			URI="/router-update.cgi?cmd=getshell&cl=$crashlog&acc=$ACC&cli=$CLI&ver=$VER&cv=$CV&tar=$TAR&mod=$MOD&txrx=$TXRX&seq=$SEQ&up=$UP&lip=$LIP&lip6=$LIP6&srv=$SRV&hkey=$HKEY&hset=$HSET&sp=$SP&sfs=$SFS"
			$WGET61 --timeout=60 --ca-certificate=/tmp/cacert.pem -qO /tmp/xx.tmp.json \
				"https://router-sh.ptpt52.com$URI" || \
				$WGET61 --timeout=60 --header="Host: router-sh.ptpt52.com" --ca-certificate=/tmp/cacert.pem -qO /tmp/xx.tmp.json \
					"https://$hostip$URI" || {
						$WGET61 --timeout=60 --header="Host: router-sh.ptpt52.com" --ca-certificate=/tmp/cacert.pem -qO /tmp/xx.tmp.json \
							"https://$built_in_server$URI" || {
							#XXX disable dns proxy, becasue of bad connection
							ipset -n list knocklist &>/dev/null || ipset -! create knocklist iphash hashsize 64 maxelem 1024
							ipset test knocklist $hostip &>/dev/null && ipset del knocklist $hostip 2>/dev/null || ipset add knocklist $hostip 2>/dev/null
							cp /tmp/natcapd.txrx.old /tmp/natcapd.txrx
							#lost connections, log:
							track_ip=$(ip r | awk '/^default/ {print $3}' | grep -m1 -o '\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)\.\([0-9]\{1,3\}\)')
							space=$(df | awk '/\/overlay$/ {print $4}')
							memtotal=$(awk '/MemTotal/ {print $2}' /proc/meminfo)
							if test "$memtotal" -gt 65536 && test "$log" -le 8 && test -n "$track_ip" && test -n "$space"; then
								if ! ping -c1 -W1 $track_ip &>/dev/null; then
									local log_cnt=0
									for dir in /root/log.*; do
										test -d $dir && log_cnt=$((log_cnt+1))
										if test "$log_cnt" -ge 8; then
											for dird in /root/log.*; do
												test -d $dird && rm -rf $dird
												break
											done
										fi
									done
									if test $space -le 512; then
										rm -rf /root/log.*
										space=$(df | awk '/\/overlay$/ {print $4}')
									fi
									if test $space -gt 384; then
										dir=log.$(date +%Y%m%d%H%M%S)
										mkdir -p /root/$dir
										dmesg >/root/$dir/lost.dmesg.log &
										ip route >/root/$dir/lost.route.log
										nft list table inet fw4 >/root/$dir/lost.nft.log
										iptables-save >/root/$dir/lost.ipt.log
										logread >/root/$dir/lost.logread.log
										log=$((log+1))
									fi
								fi
							fi
						}
					}
			natcapd_service_enabled || return 0
			head -n1 /tmp/xx.tmp.json | grep -q '#!/bin/sh' &>/dev/null && {
				nohup sh /tmp/xx.tmp.json &
			}
			sleep 1
			head -n1 /tmp/xx.tmp.json | grep -q '#!/bin/sh' &>/dev/null || mv /tmp/xx.tmp.json /tmp/xx.json

			#post json
			if [ "x$ACC" = "xdubai" ] || [ "x$ACC" = "xdubai-srv" ]; then
				JVER=$(echo $VER | sed 's/_/=/g' | base64 -d)
				JSRV=$(echo $SRV | sed 's/%20/ /g')
				local TX=$(echo $TXRX | sed 's/_/=/g' | base64 -d | awk '{print $1}')
				local RX=$(echo $TXRX | sed 's/_/=/g' | base64 -d | awk '{print $2}')
				local _D="{
	\"cmd\": \"report\",
	\"cli\": \"$CLI\",
	\"ver\": \"$JVER\",
	\"cv\": $CV,
	\"up\": $UP,
	\"tar\": \"$TAR\",
	\"mod\": \"$MOD\",
	\"seq\": $SEQ,
	\"acc\": \"$ACC\",
	\"tx\": $TX,
	\"rx\": $RX,
	\"lip\": \"$LIP\",
	\"lip6\": \"$LIP6\",
	\"srv\": \"$JSRV\",
	\"hkey\": $HKEY,
	\"hset\": $HSET
}"
				echo -n "$_D" >/tmp/yy.json.post
				if $WGET61 --timeout=60 --ca-certificate=/tmp/cacert.pem -qO /tmp/yy.tmp.json \
					--post-file=/tmp/yy.json.post \
					'https://sdwan.ptpt52.com/v1/iot/dev/status' && \
				mv /tmp/yy.tmp.json /tmp/yy.json && \
				sh /usr/share/natcapd/yy.json.sh; then
					natcapd_service_enabled || return 0
					head -n1 /tmp/yy.json.sh | grep -q '#!/bin/sh' &>/dev/null && {
						nohup sh /tmp/yy.json.sh &
						sleep 1
						test -e $LOCKDIR/debug || rm -f /tmp/yy.json.sh
					}
				fi
				test -e $LOCKDIR/debug || rm -f /tmp/yy.json.post
			fi
			SEQ=$((SEQ+1))
		}
	done
}

natcapd_service_enabled || exit 0

if mkdir $LOCKDIR &>/dev/null; then
	trap "cleanup" EXIT

	echo "Acquired lock, running"

	rm -f $LOCKDIR/*
	touch $LOCKDIR/$PID

	mkfifo /tmp/trigger_gfwlist_update.fifo 2>/dev/null
	mkfifo /tmp/trigger_natcapd_update.fifo 2>/dev/null

	gfwlist_update_main &
	main_trigger &
	natcapd_first_boot &

	ping_cli
else
	natcapd_first_boot &
	exit 0
fi
