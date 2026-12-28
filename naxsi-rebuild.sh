#!/bin/sh
#
# naxsi-rebuild - build naxsi as a dynamic module for the installed nginx
# (Debian or nginx.org packages) and point nginx at it.
# FreeBSD version: https://github.com/stylersnico/naxsi-freebsd-rebuild
#
# nginx loads naxsi through a symlink (see 50-mod-http-naxsi.conf):
#   load_module /usr/local/lib/nginx-naxsi/ngx_http_naxsi_module.so;
# which points to our build for the installed nginx version.
#
# Usage:
#   naxsi-rebuild            build if needed, switch the symlink, and move
#                            the running nginx to it (binary upgrade, or a
#                            restart when systemd loses track of nginx)
#   naxsi-rebuild prebuild   APT DPkg::Pre-Install-Pkgs hook: reads the .deb
#                            files about to be installed on stdin and, when
#                            one of them is nginx, builds the module for its
#                            version and switches the symlink *before* dpkg
#                            installs it (its postinst upgrades nginx)
#   naxsi-rebuild apt        APT DPkg::Post-Invoke hook: same as without
#                            argument, but silent when nothing has to change
#   naxsi-rebuild check      exit 0 if nginx runs our build for the installed
#                            version, 1 otherwise (monitoring)
#
# See README.md for installation. Logs to syslog, tag naxsi-rebuild.

set -eu
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export PATH

ETC=/etc/naxsi-build
WORK=/var/lib/naxsi-build
LINKDIR=/usr/local/lib/nginx-naxsi
LINK=$LINKDIR/ngx_http_naxsi_module.so
NGINX=/usr/sbin/nginx
PIDFILE=/run/nginx.pid
ERRLOG=/var/log/nginx/error.log
UNIT=nginx.service
LOCK=/run/naxsi-rebuild.lock

. "$ETC/naxsi-build.conf"
# Source archive of naxsi. Configurations without NAXSI_URL keep building the
# upstream release.
: "${NAXSI_URL:=https://github.com/wargio/naxsi/releases/download/$NAXSI_VERSION/naxsi-$NAXSI_VERSION-src-with-deps.tar.gz}"

log() { logger -t naxsi-rebuild -- "$*"; echo "naxsi-rebuild: $*"; }
err() { logger -p daemon.err -t naxsi-rebuild -- "ERROR: $*"; echo "naxsi-rebuild: ERROR: $*" >&2; }

ngx_version() { "$NGINX" -v 2>&1 | sed -n 's|^nginx version: nginx/||p'; }

PHASH=$(cat "$ETC"/patches/*.patch 2>/dev/null | sha256sum | cut -c1-12)
# Shown by check when patches/ adds local patches to the naxsi source.
LOCAL=""
[ -z "$(ls "$ETC"/patches/*.patch 2>/dev/null)" ] || LOCAL=" + local patches ($PHASH)"
module_for() { echo "$WORK/modules/nginx-$1-naxsi-$NAXSI_VERSION-$PHASH.so"; }

current_target() { readlink "$LINK" 2>/dev/null || true; }

master_pid() {
	pid=$(cat "$PIDFILE" 2>/dev/null || true)
	[ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && echo "$pid" || true
}

# Real path of the naxsi module mapped in the running master.
loaded_module() {
	pid=$(master_pid); [ -n "$pid" ] || return 0
	grep -o '/[^ ]*naxsi[^ ]*\.so' "/proc/$pid/maps" 2>/dev/null | head -1
}

# True when the running master does not run the installed binary (dpkg
# replaced /usr/sbin/nginx and the master was not upgraded). Compares the
# inode of the master's executable with the installed file.
master_outdated() {
	pid=$(master_pid); [ -n "$pid" ] || return 1
	[ "$(stat -L -c %i "/proc/$pid/exe" 2>/dev/null)" != "$(stat -c %i "$NGINX")" ]
}

has_unit() { systemctl cat "$UNIT" >/dev/null 2>&1; }

if [ "${1:-}" = "check" ]; then
	if [ "$(id -u)" -ne 0 ]; then
		echo "naxsi-rebuild: NOT OK: check must run as root to inspect the nginx master"
		exit 1
	fi
	NGX_VER=$(ngx_version)
	OUT=$(module_for "$NGX_VER")
	t=$(current_target)
	if [ "$t" != "$OUT" ] || [ ! -f "$OUT" ]; then
		echo "naxsi-rebuild: NOT OK: $LINK -> ${t:-missing}, expected $OUT"
		exit 1
	fi
	if master_outdated; then
		echo "naxsi-rebuild: NOT OK: nginx master runs an older binary than $NGX_VER"
		exit 1
	fi
	if [ -n "$(master_pid)" ] && [ "$(loaded_module)" != "$OUT" ]; then
		echo "naxsi-rebuild: NOT OK: nginx master runs $(loaded_module), expected $OUT"
		exit 1
	fi
	echo "naxsi-rebuild: OK: nginx $NGX_VER with naxsi $NAXSI_VERSION$LOCAL"
	exit 0
fi

# One run at a time (APT hooks may overlap with a manual run).
if [ "${NAXSI_REBUILD_LOCKED:-}" != 1 ]; then
	NAXSI_REBUILD_LOCKED=1 exec flock -w 1800 "$LOCK" "$0" "$@"
fi

mkdir -p "$WORK/dist" "$WORK/modules" "$LINKDIR"

# build <nginx version>: build the module for that nginx version into
# $(module_for <version>). Does not need that version to be installed.
build() {
	v=$1; out=$(module_for "$v")
	src=$WORK/src/nginx-$v; rm -rf "$src"; mkdir -p "$src"
	ntar=$WORK/dist/nginx-$v.tar.gz
	xtar=$WORK/dist/naxsi-$NAXSI_VERSION.tar.gz

	# nginx source: verified with the nginx.org signing keys (keyring pinned
	# in $ETC). The cached copy is verified again on every run.
	[ -f "$ntar" ] || curl -fsSL -o "$ntar.part" "https://nginx.org/download/nginx-$v.tar.gz"
	[ -f "$ntar.part" ] && mv "$ntar.part" "$ntar"
	curl -fsSL -o "$ntar.asc" "https://nginx.org/download/nginx-$v.tar.gz.asc"
	if ! gpgv --keyring "$ETC/nginx-keyring.gpg" "$ntar.asc" "$ntar" >/dev/null 2>&1; then
		rm -f "$ntar" "$ntar.asc"
		err "bad or missing PGP signature for nginx-$v.tar.gz"; return 1
	fi

	# naxsi source: SHA-256 pinned in naxsi-build.conf.
	[ -f "$xtar" ] || curl -fsSL -o "$xtar.part" "$NAXSI_URL"
	[ -f "$xtar.part" ] && mv "$xtar.part" "$xtar"
	if [ "$(sha256sum "$xtar" | cut -d' ' -f1)" != "$NAXSI_SHA256" ]; then
		rm -f "$xtar"
		err "SHA-256 mismatch for $NAXSI_URL"; return 1
	fi

	tar -xzf "$ntar" -C "$src"
	mkdir -p "$src/naxsi"; tar -xzf "$xtar" -C "$src/naxsi"
	xdir=$(dirname "$(find "$src/naxsi" -type d -name naxsi_src | head -1)")
	[ -d "$xdir/naxsi_src" ] || { err "naxsi_src not found in the naxsi archive"; return 1; }
	for p in "$ETC"/patches/*.patch; do
		[ -f "$p" ] || continue
		patch -s -p1 -d "$xdir" < "$p" || { err "patch $(basename "$p") does not apply"; return 1; }
	done

	# Only --with-compat matters for binary compatibility of a dynamic
	# module (Debian and nginx.org packages are built with it); pcre is
	# needed by naxsi.
	( cd "$src/nginx-$v" &&
	  ./configure --with-compat --with-pcre --with-cc-opt="-Wno-error" \
		--add-dynamic-module="$xdir/naxsi_src" > "$src/configure.log" 2>&1 ) \
		|| { err "configure failed, see $src/configure.log"; return 1; }
	make -C "$src/nginx-$v" -j"$(nproc)" modules > "$src/make.log" 2>&1 \
		|| { err "build failed, see $src/make.log"; return 1; }
	install -m 0644 "$src/nginx-$v/objs/ngx_http_naxsi_module.so" "$out.tmp"
	mv "$out.tmp" "$out"
	rm -rf "$WORK/src"
	log "built naxsi $NAXSI_VERSION$LOCAL for nginx $v"
}

switch_to() {
	ln -sfn "$1" "$LINK.new" && mv -T "$LINK.new" "$LINK"
}

# APT hook: runs before dpkg unpacks anything. Never fails the APT run.
if [ "${1:-}" = "prebuild" ]; then
	newver=""
	while read -r deb; do
		case "$deb" in *.deb) ;; *) continue ;; esac
		[ -f "$deb" ] || continue
		if dpkg-deb -c "$deb" 2>/dev/null | grep -q ' \./usr/sbin/nginx$'; then
			# 1:1.26.3-3+deb13u12 -> 1.26.3, 1.30.1-1~trixie -> 1.30.1
			newver=$(dpkg-deb -f "$deb" Version | sed 's/^[0-9]*://; s/-[^-]*$//')
		fi
	done
	[ -n "$newver" ] || exit 0
	out=$(module_for "$newver")
	if [ ! -f "$out" ]; then
		log "nginx $newver is about to be installed, building naxsi for it"
		build "$newver" || { err "prebuild for nginx $newver failed, nginx may not restart after the upgrade"; exit 0; }
	fi
	# The running master keeps the module it has mapped; the next start,
	# upgrade or restart (the nginx postinst) uses the new one.
	[ "$(current_target)" = "$out" ] || { switch_to "$out"; log "switched to $out for nginx $newver"; }
	exit 0
fi

NGX_VER=$(ngx_version)
[ -n "$NGX_VER" ] || { err "cannot read the nginx version"; exit 1; }
OUT=$(module_for "$NGX_VER")

if [ ! -f "$OUT" ]; then
	build "$NGX_VER" || exit 1
fi
[ "$(current_target)" = "$OUT" ] || switch_to "$OUT"
if ! "$NGINX" -t >/dev/null 2>&1; then
	err "nginx -t fails with $OUT: $("$NGINX" -t 2>&1 | grep -m1 emerg || true)"
	exit 1
fi

# Binary upgrade (USR2): a new master is exec'ed and loads the modules in a
# fresh process, then the old master is stopped once the new one is healthy.
# Never use a reload (HUP) to change the naxsi module: nginx dlopen()s
# modules RTLD_GLOBAL, so a master that already has another naxsi .so
# mapped resolves the new module's symbols to the old one and every worker
# crashes (SIGSEGV loop).
ngx_upgrade() {
	old=$(master_pid)
	size=$(stat -c %s "$ERRLOG" 2>/dev/null || echo 0)
	kill -USR2 "$old" || { err "USR2 to nginx master $old failed"; return 1; }
	new=""; i=0
	while [ $i -lt 20 ]; do
		sleep 0.5; i=$((i + 1))
		if [ -f "$PIDFILE.oldbin" ]; then
			new=$(cat "$PIDFILE" 2>/dev/null || true)
			[ -n "$new" ] && [ "$new" != "$old" ] && kill -0 "$new" 2>/dev/null && break
			new=""
		fi
	done
	[ -n "$new" ] || { err "new nginx master did not start, old master $old kept"; return 1; }
	sleep 3
	if ! kill -0 "$new" 2>/dev/null || ! pgrep -P "$new" >/dev/null \
	    || tail -c +"$((size + 1))" "$ERRLOG" 2>/dev/null | grep -q "exited on signal"; then
		err "new nginx master $new unhealthy (workers crashing), stopping it and keeping $old"
		kill -TERM "$new" 2>/dev/null || true
		return 1
	fi
	kill -QUIT "$old"
	# systemd (Type=forking, PIDFile) must follow the new master once the
	# old one is gone, or it will consider nginx stopped.
	if has_unit; then
		i=0
		while [ $i -lt 20 ] && kill -0 "$old" 2>/dev/null; do sleep 0.5; i=$((i + 1)); done
		sleep 1
		if [ "$(systemctl show -p MainPID --value "$UNIT")" != "$new" ] || ! systemctl is-active --quiet "$UNIT"; then
			err "systemd lost track of nginx after the binary upgrade, restarting it"
			systemctl restart "$UNIT" || return 1
		fi
	fi
	log "nginx upgraded: master $(master_pid), naxsi $(loaded_module)"
}

rc=0
if ! "$NGINX" -T 2>/dev/null | grep -q "^[[:space:]]*load_module[[:space:]]*$LINK;"; then
	[ "${1:-}" = apt ] || log "nginx does not load $LINK yet (see README.md), nothing to upgrade"
elif [ -n "$(master_pid)" ]; then
	if master_outdated || [ "$(loaded_module)" != "$(realpath "$LINK")" ]; then
		ngx_upgrade || rc=1
	elif [ "${1:-}" != apt ]; then
		log "up to date: nginx $NGX_VER runs $(loaded_module)"
	fi
elif has_unit && systemctl is-failed --quiet "$UNIT"; then
	# The nginx postinst could not upgrade or restart it (ie. the module was
	# not built yet): start it again now that the module matches.
	log "nginx is failed, starting it with $OUT"
	systemctl restart "$UNIT" || { err "nginx does not start"; rc=1; }
fi
[ "$rc" -eq 0 ] || exit 1

# Keep only the builds of the last 3 nginx/naxsi combinations.
ls -t "$WORK"/modules/*.so 2>/dev/null | tail -n +4 | while read -r old; do
	[ "$old" = "$OUT" ] || [ "$old" = "$(realpath "$LINK")" ] || rm -f "$old"
done
ls -t "$WORK"/dist/nginx-*.tar.gz 2>/dev/null | tail -n +3 | while read -r old; do
	rm -f "$old" "$old.asc"
done
exit 0
