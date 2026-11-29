vpn_stage_uci() {
	local package
	# libuci still loads shared deltas when an alternate savedir is used.
	for package in "$@"; do
		[ -z "$(uci -q changes "$package")" ] || return 1
	done
	VPN_UCI_DIR=$(mktemp -d /tmp/oneclick-vpn-uci.XXXXXX) || return 1
	trap 'rm -rf "$VPN_UCI_DIR"' EXIT
}

vpn_uci() {
	uci -t "$VPN_UCI_DIR" "$@"
}

vpn_set() {
	local value
	for value; do
		vpn_uci set "$value" || return 1
	done
}

vpn_delete() {
	vpn_uci -q get "$1" >/dev/null || return 0
	vpn_uci delete "$1"
}

vpn_del_list() {
	case " $(vpn_uci -q get "$1") " in
		*" $2 "*) vpn_uci del_list "$1=$2" ;;
	esac
}
