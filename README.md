# naxsi rebuild for nginx on Debian

Builds [naxsi](https://github.com/wargio/naxsi) as a dynamic module for the **exact nginx version installed by apt**
(Debian or nginx.org packages), applies the patches in `patches/`, and moves nginx to it with a binary upgrade.
APT hooks keep it in step with every nginx upgrade.

FreeBSD version: [stylersnico/naxsi-freebsd-rebuild](https://github.com/stylersnico/naxsi-freebsd-rebuild).

## Why

- Debian ships no naxsi module, and upstream releases lag behind the fixes.
- Every naxsi version up to 1.8 leaks one client connection per blocked request (`0001`, see [Patches](#patches)).

## How it works

- Downloads the nginx source of the installed version (checked with `gpgv`) and the naxsi release (pinned SHA-256),
  applies `patches/*.patch`, builds with `./configure --with-compat` (Debian and nginx.org packages use it).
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
install -m 0644 patches/*.patch /etc/naxsi-build/patches/
install -m 0644 50naxsi-rebuild /etc/apt/apt.conf.d/
```

nginx source keyring: get the keys listed on <https://nginx.org/en/pgp_keys.html>, check the fingerprints, then
`gpg --no-default-keyring --keyring /etc/naxsi-build/nginx-keyring.gpg --import <key files>`.

Build, load the module, then move nginx to it:

```sh
naxsi-rebuild
install -m 0644 50-mod-http-naxsi.conf /etc/nginx/modules-enabled/   # nginx.org packages: add the load_module line on top of nginx.conf
naxsi-rebuild
naxsi-rebuild check    # OK: nginx <version> with naxsi <version> + patches (<hash>)
```

`naxsi-rebuild check` is meant for monitoring (run as root). Logs go to syslog, tag `naxsi-rebuild`. Another naxsi
release: set `NAXSI_VERSION` and `NAXSI_SHA256` in `naxsi-build.conf`, then run `naxsi-rebuild`.

## Patches

| Patch | Fix |
| --- | --- |
| `0001` | Connection leak: every blocked request kept its client connection open (upstream [PR #257](https://github.com/wargio/naxsi/pull/257)). |
| `0003` | multipart: parts with headers other than Content-Disposition were blocked by rule 13 ([#178](https://github.com/wargio/naxsi/issues/178)). |
| `0004` | JSON log: full lines flushed in text format. |

Each patch starts with its description. Changing the patches changes the build name, so `naxsi-rebuild` rebuilds.

## License

GPL-3.0, like naxsi.
