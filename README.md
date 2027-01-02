# naxsi rebuild for nginx on Debian

Builds [naxsi](https://github.com/wargio/naxsi) as a dynamic module for the **exact nginx version installed by apt**
(Debian or nginx.org packages) and moves nginx to it with a binary upgrade. APT hooks keep it in step with every nginx
upgrade.

**The source is [my patched fork](https://github.com/stylersnico/naxsi/tree/release-1.8-patched), until upstream is
fixed.** It is naxsi 1.8 plus the fixes listed in
[PATCHES.md](https://github.com/stylersnico/naxsi/blob/release-1.8-patched/PATCHES.md). When an upstream release has
them, `naxsi-build.conf` goes back to it.

FreeBSD version: [stylersnico/naxsi-freebsd-rebuild](https://github.com/stylersnico/naxsi-freebsd-rebuild).

## Why

- Debian ships no naxsi module.
- naxsi 1.8, the last release, has bugs that are not fixed upstream (see [Fixes and tests](#fixes-and-tests)).

## How it works

- Downloads the nginx source of the installed version (checked with `gpgv`) and the naxsi source (pinned SHA-256),
  builds with `./configure --with-compat` (Debian and nginx.org packages use it).
- nginx loads naxsi through a symlink, `/usr/local/lib/nginx-naxsi/ngx_http_naxsi_module.so`.
- **Before** dpkg installs a new nginx (APT `Pre-Install-Pkgs` hook), the module is built for that version and the
  symlink switched, so the package's own upgrade/restart loads a matching module.
- **After** dpkg (`Post-Invoke` hook), it checks that nginx runs the right binary and module, and fixes it with a
  binary upgrade (`USR2`): no downtime, systemd follows the new master. Never a reload: swapping a module with a reload
  crashes every worker (nginx `dlopen()`s modules `RTLD_GLOBAL`).

## Install

```sh
apt install build-essential libpcre2-dev zlib1g-dev gpgv curl
install -m 0755 naxsi-rebuild.sh /usr/local/sbin/naxsi-rebuild
install -d /etc/naxsi-build/patches
install -m 0644 naxsi-build.conf /etc/naxsi-build/
install -m 0644 50naxsi-rebuild /etc/apt/apt.conf.d/
```

nginx source keyring: get the keys listed on <https://nginx.org/en/pgp_keys.html>, check the fingerprints, then
`gpg --no-default-keyring --keyring /etc/naxsi-build/nginx-keyring.gpg --import <key files>`.

Build, load the module, then move nginx to it:

```sh
naxsi-rebuild
install -m 0644 50-mod-http-naxsi.conf /etc/nginx/modules-enabled/   # nginx.org packages: add the load_module line on top of nginx.conf
naxsi-rebuild
naxsi-rebuild check    # OK: nginx <version> with naxsi <version>
```

`naxsi-rebuild check` is meant for monitoring (run as root). Logs go to syslog, tag `naxsi-rebuild`. Another naxsi
version: set `NAXSI_VERSION` and `NAXSI_SHA256` in `naxsi-build.conf`, then run `naxsi-rebuild`.

## Fixes and tests

The fork is naxsi 1.8 plus 11 fixes, none merged upstream yet. Full list, severities, tests and limits:
[PATCHES.md](https://github.com/stylersnico/naxsi/blob/release-1.8-patched/PATCHES.md).

| Fixes in `1.8-p2` | |
| --- | --- |
| WAF bypasses | Body of `DELETE`/`GET`/`OPTIONS` never inspected; regex whitelists applied to every zone; JSON values checked under another key; rest of the body skipped after a JSON error (rule 15 whitelisted); multipart `filename=""` (rule 1501 whitelisted) |
| Robustness | Connection leak on blocked requests ([PR #257](https://github.com/wargio/naxsi/pull/257)); out-of-bounds read; endless loop on a regex that matches an empty string |
| Others | multipart false positive ([#178](https://github.com/wargio/naxsi/issues/178)); JSON log format; build on FreeBSD |

More requests are inspected than with 1.8: watch the naxsi log for new false positives after the switch.

- **Made with Claude Code**: I bring the machines, the logic and the tests, Claude (Opus 5.5 and 5.6, Anthropic) writes
  the code. I went over the fixes myself, and the naxsi maintainer approved them on 28 December 2026 in
  [PR #258](https://github.com/wargio/naxsi/pull/258) (all but the FreeBSD build fix, not merged yet).
- **Fixes tested** with 792 tests (760 from upstream, 32 new) on Debian 13 (gcc 14.2, ASan + UBSan, 0 reports) and on
  FreeBSD 15.1 (clang 19), nginx 1.30.9; 1.5 million fuzzed requests without a crash.
- **Script tested**: first build, `check`, local patch with a `USR2` upgrade and wrong checksum, in an isolated folder
  with nginx.org's nginx 1.30.9. The APT hooks were tested before the switch to the fork: nginx.org 1.30.8 to 1.30.9
  through apt with 995 requests during the upgrade, none failed, and Debian's nginx 1.26.3 (install and reinstall).

To add your own patches, put `*.patch` files in `/etc/naxsi-build/patches/`: they are applied on
top (`-p1`), and changing them triggers a rebuild.

## License

GPL-3.0, like naxsi.
