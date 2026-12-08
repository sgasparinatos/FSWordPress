# CIS exceptions (PLAN.md §5.4)

Deliberate deviations from the CIS Debian Linux Benchmark, Level 1 Server, and why.

| Control | What we do instead | Why |
|---|---|---|
| Disable the `overlay` filesystem module | `overlay` stays loadable | Docker's storage driver needs it. |
| Disable `fuse` | Left loadable | Fallback for fuse-overlayfs; not needed on kernel ≥ 5.11. |
| Restrict user namespaces | `user.max_user_namespaces = 28633` | Rootless Docker is built on user namespaces. |
| AIDE covers the whole filesystem | Excludes `BASE_DIR/docker`, `mysql`, `redis`, `wp-content/uploads`, `state`, `~wpsvc/.local/share/docker` | Image layers and data change constantly. Plugins and themes stay covered. |
| `noexec` on data mounts | `BASE_DIR` (LV `data`) is `nodev,nosuid` only | Container binaries run from Docker's data root. `wp-content` keeps `noexec`. |
| Sudo always re-authenticates | `fsops ALL=(wpsvc) NOPASSWD: /usr/local/sbin/fswp-export` | Unattended backups from the host. One command, as `wpsvc`, not root; the fsops SSH key is forced to a fixed command and only accepted from the host. Every other sudo use still asks for a password. |

`net.ipv4.ip_forward` stays 0: rootless Docker forwards inside its own network namespace, so the CIS rule holds.

## debian-cis check names
`vm/cis/exceptions.list` names the debian-cis checks to switch off. It ships empty:
the check names differ between debian-cis versions and have to be confirmed on a test VM.
After the first `harden` run, read `/var/log/fswp/cis-apply.log` and list any check that
disables `overlay`/`fuse`, restricts user namespaces, or adds `noexec` to `/srv`.
`harden` re-applies the FSWordPress sysctl and SSH settings after debian-cis runs, so a
check that overrides them is undone, but it is cleaner to disable it.
