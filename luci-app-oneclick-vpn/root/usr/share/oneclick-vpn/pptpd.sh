#!/bin/sh

test -x /etc/init.d/pptpd || exit 0

enabled=$(uci -q get oneclick_vpn.main.pptpd)
owned=$(uci -q get pptpd.pptpd.oneclick_vpn)
[ "$enabled" = 1 ] || [ "$owned" = 1 ] || exit 0

. "$(dirname "$0")/uci.sh" || exit 1
vpn_stage_uci pptpd firewall || exit 1
lan=$(uci -q show firewall | sed -n "s/^\(firewall[.].*\)[.]name='lan'$/\1/p" | head -n1)

if [ "$enabled" = 1 ]; then
	[ -n "$lan" ] || exit 1
	# pptpd supports a single service. Leave a separately configured server alone.
	[ "$owned" = 1 ] || [ "$(uci -q get pptpd.pptpd.enabled)" != 1 ] || exit 1

	vpn_set \
		pptpd.pptpd=service \
		pptpd.pptpd.enabled=1 \
		pptpd.pptpd.oneclick_vpn=1 \
		pptpd.pptpd.localip=10.8.8.1 \
		pptpd.pptpd.remoteip=10.8.8.10-254 \
		pptpd.pptpd.logwtmp=0 || exit 1

	case " $(vpn_uci -q get "$lan.device") " in
		*" pcap+ "*) ;;
		*)
			vpn_uci add_list "$lan.device=pcap+" &&
				vpn_uci set pptpd.pptpd.oneclick_vpn_lan_device=1 || exit 1
			;;
	esac
	vpn_set \
		firewall.oneclickvpn_pptp_tcp=rule \
		"firewall.oneclickvpn_pptp_tcp.name=One-click VPN PPTP TCP" \
		firewall.oneclickvpn_pptp_tcp.src=wan \
		firewall.oneclickvpn_pptp_tcp.proto=tcp \
		firewall.oneclickvpn_pptp_tcp.dest_port=1723 \
		firewall.oneclickvpn_pptp_tcp.target=ACCEPT \
		firewall.oneclickvpn_pptp_gre=rule \
		"firewall.oneclickvpn_pptp_gre.name=One-click VPN PPTP GRE" \
		firewall.oneclickvpn_pptp_gre.src=wan \
		firewall.oneclickvpn_pptp_gre.proto=gre \
		firewall.oneclickvpn_pptp_gre.target=ACCEPT || exit 1
else
	if [ -n "$lan" ] && [ "$(vpn_uci -q get pptpd.pptpd.oneclick_vpn_lan_device)" = 1 ]; then
		vpn_del_list "$lan.device" 'pcap+' || exit 1
	fi
	vpn_uci set pptpd.pptpd.enabled=0 &&
		vpn_delete pptpd.pptpd.oneclick_vpn &&
		vpn_delete pptpd.pptpd.oneclick_vpn_lan_device &&
		vpn_delete firewall.oneclickvpn_pptp_tcp &&
		vpn_delete firewall.oneclickvpn_pptp_gre || exit 1
fi

for user in $(vpn_uci -q show pptpd | sed -n 's/^\(pptpd[.][^.]*\)[.]oneclick_vpn=.1.$/\1/p'); do
	[ "$user" = pptpd.pptpd ] || vpn_uci delete "$user" || exit 1
done

if [ "$enabled" = 1 ]; then
	index=0
	while uci -q get "oneclick_vpn.@pptpuser[$index]" >/dev/null; do
		username=$(uci -q get "oneclick_vpn.@pptpuser[$index].username") || exit 1
		password=$(uci -q get "oneclick_vpn.@pptpuser[$index].password") || exit 1
		[ -n "$username" ] && [ -n "$password" ] || exit 1
		case "$username" in *[!A-Za-z0-9_.@-]*) exit 1 ;; esac
		case "$password" in *\"*|*\\*) exit 1 ;; esac
		[ "$(printf '%s' "$password" | LC_ALL=C tr -d '\000-\037\177')" = "$password" ] || exit 1
		login=pptpd.oneclickvpn_$index
		vpn_set "$login=login" "$login.oneclick_vpn=1" \
			"$login.username=$username" "$login.password=$password" || exit 1
		index=$((index + 1))
	done
	if grep -q '^#ms-dns' /etc/ppp/options.pptpd; then
		sed -i 's/^#ms-dns.*/ms-dns 10.8.8.1/' /etc/ppp/options.pptpd || exit 1
	fi
fi

vpn_uci commit pptpd && vpn_uci commit firewall &&
	/etc/init.d/firewall reload && /etc/init.d/pptpd restart
