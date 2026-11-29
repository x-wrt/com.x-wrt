#!/bin/sh

ASSETS=/usr/share/oneclick-vpn/openvpn
TA_KEY=/etc/oneclick-vpn/tls-auth.key
PORT=4911

get_option() {
	uci -q get "oneclick_vpn.main.$1"
}

vpn_domain() {
	test -x /etc/init.d/natcapd && /etc/init.d/natcapd running || return 1
	awk -F= '/^[[:space:]#]*default_mac_addr=/ {
		gsub(":", "", $2)
		if (length($2) == 12 && $2 ~ /^[0-9a-fA-F]+$/ && $2 != "000000000000")
			print tolower($2) ".dns.x-wrt.com"
		exit
	}' /dev/natcap_ctl
}

prepare_tls_auth() (
	test -s "$TA_KEY" && exit 0
	umask 077
	mkdir -p "${TA_KEY%/*}" || exit 1
	stage=$(mktemp "$TA_KEY.XXXXXX") || exit 1
	trap 'rm -f "$stage"' EXIT
	openvpn --genkey secret "$stage" && mv -f "$stage" "$TA_KEY"
)

client_config() {
	[ "$(get_option openvpn)" = 1 ] && [ -s "$TA_KEY" ] || return 1
	local proto="$1" endpoint dev_type=tun mtu=1420 asset
	case "$proto" in
		tcp4) proto=tcp-client ;;
		tcp6) [ "$(get_option ipv6)" = 1 ] || return 1; proto=tcp6-client ;;
		udp4) proto=udp ;;
		udp6) [ "$(get_option ipv6)" = 1 ] || return 1 ;;
		*) return 1 ;;
	esac
	endpoint=$(get_option endpoint)
	[ -n "$endpoint" ] || endpoint=$(vpn_domain)
	case "$endpoint" in ""|*[!A-Za-z0-9.:-]*) return 1 ;; esac
	if [ "$(get_option tap)" = 1 ]; then
		dev_type=tap
		mtu=1404
	fi
	for asset in client.conf ca.crt client.crt client.key; do
		[ -s "$ASSETS/$asset" ] && [ -r "$ASSETS/$asset" ] || return 1
	done
	sed "s/^remote .*/remote $endpoint $PORT/;s/^proto tcp$/proto $proto/;s/^dev tun$/dev $dev_type/" "$ASSETS/client.conf" || return 1
	printf 'tun-mtu %s\n<ca>\n' "$mtu"
	cat "$ASSETS/ca.crt" || return 1
	printf '</ca>\n<cert>\n'
	cat "$ASSETS/client.crt" || return 1
	printf '</cert>\n<key>\n'
	cat "$ASSETS/client.key" || return 1
	printf '</key>\n<tls-auth>\n'
	cat "$TA_KEY" || return 1
	printf '</tls-auth>\n'
}

apply_config() (
	. "$(dirname "$0")/uci.sh" || exit 1
	local enabled subnet base network lan family dev_type mtu proto id ovpnproto
	enabled=$(get_option openvpn)
	vpn_stage_uci network firewall || return 1
	lan=$(uci -q show firewall | sed -n "s/^\(firewall[.].*\)[.]name='lan'$/\1/p" | head -n1)

	if [ "$enabled" = 1 ]; then
		test -x /usr/sbin/openvpn && test -f /lib/netifd/proto/openvpn.sh || return 1
		subnet=$(get_option subnet)
		base=$(printf '%s\n' "$subnet" | awk -F '[./]' '
			NF == 5 && $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/ &&
				$1 < 256 && $2 < 256 && $3 < 255 && $4 == "0" && $5 == "24" {
					printf "%d.%d.%d", $1, $2, $3
				}')
		[ -n "$base" ] && [ -n "$lan" ] && prepare_tls_auth || return 1

		family=4
		dev_type=tun
		mtu=1420
		[ "$(get_option ipv6)" != 1 ] || family=6
		if [ "$(get_option tap)" = 1 ]; then
			dev_type=tap
			mtu=1404
		fi
	fi

	for proto in tcp udp; do
		id=oneclickvpn_$proto
		vpn_delete "network.$id" &&
			vpn_delete "firewall.$id" &&
			vpn_delete "firewall.${id}_masq" || return 1
		[ -z "$lan" ] || vpn_del_list "$lan.network" "$id" || return 1
		[ "$enabled" = 1 ] || continue
		ovpnproto=$proto$family
		network=$base.0
		if [ "$proto" = tcp ]; then
			ovpnproto=$ovpnproto-server
		else
			network=${base%.*}.$((${base##*.} + 1)).0
		fi
		vpn_set \
			"network.$id=interface" \
			"network.$id.proto=openvpn" \
			"network.$id.ovpnproto=$ovpnproto" \
			"network.$id.enabled=1" \
			"network.$id.port=$PORT" \
			"network.$id.mtu_disc=no" \
			"network.$id.multipath=off" \
			"network.$id.dev=ocvpn$proto" \
			"network.$id.dev_type=$dev_type" \
			"network.$id.tun_mtu=$mtu" \
			"network.$id.ca=$ASSETS/ca.crt" \
			"network.$id.cert=$ASSETS/server.crt" \
			"network.$id.key=$ASSETS/server.key" \
			"network.$id.dh=$ASSETS/dh2048.pem" \
			"network.$id.tls_auth=$TA_KEY 0" \
			"network.$id.server=$network 255.255.255.0" \
			"network.$id.topology=subnet" \
			"network.$id.keepalive=10 60" \
			"network.$id.persist_key=1" \
			"network.$id.persist_tun=1" \
			"network.$id.user=nobody" \
			"network.$id.duplicate_cn=1" \
			"network.$id.mode=server" \
			"network.$id.tls_server=1" \
			"network.$id.status=/tmp/oneclickvpn-$proto.log" \
			"network.$id.verb=3" \
			"network.$id.cipher=AES-256-GCM" \
			"network.$id.auth=SHA256" \
			"network.$id.client_to_client=1" \
			"firewall.$id=rule" \
			"firewall.$id.name=One-click VPN $proto" \
			"firewall.$id.src=wan" \
			"firewall.$id.proto=$proto" \
			"firewall.$id.dest_port=$PORT" \
			"firewall.$id.target=ACCEPT" \
			"firewall.${id}_masq=nat" \
			"firewall.${id}_masq.name=One-click VPN $proto LAN masquerade" \
			"firewall.${id}_masq.proto=all" \
			"firewall.${id}_masq.src=lan" \
			"firewall.${id}_masq.src_ip=$network/24" \
			"firewall.${id}_masq.target=MASQUERADE" || return 1
		vpn_uci add_list "network.$id.push=persist-key" &&
			vpn_uci add_list "network.$id.push=persist-tun" &&
			vpn_uci add_list "network.$id.push=dhcp-option DNS 8.8.8.8" &&
			vpn_uci add_list "$lan.network=$id" || return 1
		[ "$proto" != udp ] || vpn_uci set "network.$id.multihome=1" || return 1
	done

	[ -s "$VPN_UCI_DIR/network" ] || [ -s "$VPN_UCI_DIR/firewall" ] || return 0
	vpn_uci commit network && vpn_uci commit firewall &&
		/etc/init.d/network reload && /etc/init.d/firewall reload
)

case "$1" in
	domain) vpn_domain ;;
	client) client_config "$2" ;;
	apply) apply_config ;;
	*) exit 1 ;;
esac
