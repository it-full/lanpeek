#!/bin/ash

# Удаление lanpeek с OpenWrt / BusyBox ash.
#
# На роутере:
#   wget -O /tmp/lanpeek-uninstall.sh \
#     https://raw.githubusercontent.com/it-full/lanpeek/main/uninstall.sh \
#     && tail -n1 /tmp/lanpeek-uninstall.sh | grep -qx '# LANPEEK-UNINSTALL-EOF' \
#     && sh /tmp/lanpeek-uninstall.sh
#
# Скрипт снимает /usr/bin/lanpeek, таблицу inet lanpeek_capture и файлы
# /tmp/lanpeek.*. Если сбор оборвался, возвращает dnsmasq logqueries.
# Про tcpdump-mini спрашивает отдельно: пакет мог быть нужен не только lanpeek.

TARGET="${TARGET:-/usr/bin/lanpeek}"
TCPDUMP_PKG="tcpdump-mini"
NFT_TABLE="lanpeek_capture"
PREV_FILE="/tmp/lanpeek.logqueries.prev"

# Версию не дублируем: её пишет сам lanpeek в LANPEEK_VERSION, оттуда и читаем,
# пока файл ещё на месте.
VERSION=""
if [ -f "$TARGET" ]; then
	VERSION="$(grep -m1 '^LANPEEK_VERSION=' "$TARGET" 2>/dev/null | cut -d'"' -f2)"
fi

if [ -n "$VERSION" ]; then
	echo "Удаление lanpeek $VERSION"
else
	echo "Удаление lanpeek"
fi
echo

ask_yes() {
	printf '%s [y/N]: ' "$1"
	if [ -r /dev/tty ]; then
		read -r ANSWER < /dev/tty
	elif [ -t 0 ]; then
		read -r ANSWER
	else
		echo
		echo "Терминал недоступен, оставляю как есть."
		return 1
	fi
	case "$ANSWER" in
		y|Y|yes|YES|д|Д|да|Да|ДА) return 0 ;;
		*) return 1 ;;
	esac
}

pkg_installed() {
	if command -v apk >/dev/null 2>&1; then
		apk info -e "$1" >/dev/null 2>&1
	elif command -v opkg >/dev/null 2>&1; then
		opkg list-installed "$1" 2>/dev/null | grep -q .
	else
		return 1
	fi
}

pkg_remove() {
	if command -v apk >/dev/null 2>&1; then
		apk del "$1"
	elif command -v opkg >/dev/null 2>&1; then
		opkg remove "$1"
	else
		echo "Не найден ни apk, ни opkg, пакет не снят."
		return 1
	fi
}

stop_pid_file() {
	[ -s "$1" ] || return 0
	kill "$(cat "$1")" 2>/dev/null
	echo "Остановлен процесс из $1."
}

# Сбор мог остаться висеть. Сначала гасим сам lanpeek: его trap снимет
# правила и вернёт logqueries, ниже это же делается повторно на случай,
# если процесс уже умер, а таблица или uci - нет.
stop_running() {
	stop_pid_file /tmp/lanpeek.tcpdump.pid
	stop_pid_file /tmp/lanpeek.tick.pid
	stop_pid_file /tmp/lanpeek.logread.pid

	ps w 2>/dev/null | awk -v self="$$" -v target="$TARGET" '
		function token(s, t,    n, i, a) {
			n = split(s, a, " ")
			for (i = 1; i <= n; i++) if (a[i] == t) return 1
			return 0
		}
		$1 ~ /^[0-9]+$/ && $1 != self && (token($0, target) || token($0, "lanpeek")) {
			print $1
		}
	' | while read -r PID; do
		[ -n "$PID" ] || continue
		kill "$PID" 2>/dev/null && echo "Остановлен lanpeek ($PID)."
	done
	sleep 1
}

remove_nft() {
	command -v nft >/dev/null 2>&1 || return 0
	nft list table inet "$NFT_TABLE" >/dev/null 2>&1 || return 0
	if nft delete table inet "$NFT_TABLE" 2>/dev/null; then
		echo "Снята таблица inet $NFT_TABLE."
	else
		echo "Не удалось снять таблицу inet $NFT_TABLE."
		echo "Вручную: nft delete table inet $NFT_TABLE"
	fi
}

restore_logqueries() {
	[ -s "$PREV_FILE" ] || return 0
	if ! command -v uci >/dev/null 2>&1; then
		echo "uci не найден, logqueries не трогаю. Файл: $PREV_FILE"
		return 0
	fi

	RESTORE_TO="$(cat "$PREV_FILE" 2>/dev/null)"
	case "$RESTORE_TO" in
		0|1|unset|on|true|yes|enabled|off|false|no|disabled) ;;
		*) RESTORE_TO="0" ;;
	esac

	CURRENT="$(uci -q get 'dhcp.@dnsmasq[0].logqueries' 2>/dev/null)"
	CURRENT="${CURRENT:-unset}"
	if [ "$CURRENT" = "$RESTORE_TO" ]; then
		echo "dnsmasq logqueries уже в исходном состоянии."
		rm -f "$PREV_FILE"
		return 0
	fi

	echo "Возвращаю dnsmasq logqueries ($CURRENT -> $RESTORE_TO)..."
	if [ "$RESTORE_TO" = "unset" ]; then
		uci -q delete 'dhcp.@dnsmasq[0].logqueries'
		if [ -n "$(uci -q get 'dhcp.@dnsmasq[0].logqueries')" ]; then
			echo "Ошибка: не удалось убрать logqueries."
			return 1
		fi
	elif ! uci set "dhcp.@dnsmasq[0].logqueries=$RESTORE_TO"; then
		echo "Ошибка: не удалось выполнить uci set."
		return 1
	fi

	if ! uci commit dhcp; then
		echo "Ошибка: не удалось выполнить uci commit dhcp."
		return 1
	fi
	if ! /etc/init.d/dnsmasq restart >/dev/null 2>&1; then
		echo "Ошибка: не удалось перезапустить dnsmasq."
		return 1
	fi
	rm -f "$PREV_FILE"
	echo "dnsmasq logqueries восстановлен."
}

remove_files() {
	if [ -e "$TARGET" ]; then
		rm -f "$TARGET" && echo "Удалён $TARGET." || echo "Не удалось удалить $TARGET."
	else
		echo "$TARGET нет."
	fi
	rm -f "$(dirname "$TARGET")/.lanpeek.new"

	rm -f \
		/tmp/lanpeek.log \
		/tmp/lanpeek.clients \
		/tmp/lanpeek.log-ips \
		/tmp/lanpeek.sni.awk \
		/tmp/lanpeek.tcpdump.pid \
		/tmp/lanpeek.tick.pid \
		/tmp/lanpeek.tcpdump.err \
		/tmp/lanpeek.logread.pid \
		/tmp/lanpeek.nft \
		/tmp/lanpeek.release \
		"$PREV_FILE"
	echo "Временные файлы /tmp/lanpeek.* удалены."
}

remove_tcpdump() {
	echo
	if ! pkg_installed "$TCPDUMP_PKG"; then
		echo "$TCPDUMP_PKG не установлен."
		return 0
	fi

	echo "$TCPDUMP_PKG ставился, чтобы читать SNI."
	echo "Если tcpdump нужен другим программам, ответьте n."
	if ! ask_yes "Удалить $TCPDUMP_PKG?"; then
		echo "$TCPDUMP_PKG оставлен."
		return 0
	fi

	if pkg_remove "$TCPDUMP_PKG"; then
		echo "$TCPDUMP_PKG удалён."
		if command -v opkg >/dev/null 2>&1 && ! command -v apk >/dev/null 2>&1; then
			echo "Зависимость libpcap opkg сам не снимает."
		fi
	else
		echo "Не удалось удалить $TCPDUMP_PKG."
		return 1
	fi
}

stop_running
remove_nft
restore_logqueries
remove_files
remove_tcpdump
RC="$?"

echo
if [ "$RC" -eq 0 ]; then
	echo "lanpeek удалён."
else
	echo "lanpeek снят, удаление $TCPDUMP_PKG не завершилось."
fi

# Скачанный на роутер установщик больше не нужен. Копию в репозитории не трогаем.
case "$0" in
	/tmp/*) rm -f "$0" ;;
esac

exit "$RC"
# LANPEEK-UNINSTALL-EOF
