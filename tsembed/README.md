# tsembed — embedded tailnet node

`libtsembed` is a cgo `c-archive` built on [tsnet](https://pkg.go.dev/tailscale.com/tsnet)
(the same mechanism as [libtailscale](https://github.com/tailscale/libtailscale)). It lets the
macOS host join the tailnet as its own userspace node, for Macs whose tailnet comes from a
userspace client (for example Surge's built-in Tailscale) that offers no system `100.x`
interface, CLI or LocalAPI.

It covers what TailRemote otherwise asks of the `tailscale` CLI:

| Need | System client | Embedded |
| --- | --- | --- |
| Node / peer status | `tailscale status --json` | `tsembed_status_json` (same document) |
| HTTPS signaling on `:7443` | `tailscale serve` | `tsembed_serve_https` (tailnet cert + reverse proxy, `X-Forwarded-For` set) |
| WebRTC media UDP | OS routes `100.x` to the socket | `tsembed_udp_relay_start`: tailnet UDP on the media port, one loopback socket per viewer |

In embedded mode the offer's remote candidates are dropped and the viewer is learned as a
peer-reflexive candidate through the relay; `tailscale_only` is off because the relayed
source is loopback.

## Build

```bash
tsembed/build.sh            # -> tsembed/.build/<arch>/libtsembed.a
```

`macos/Package.swift` links the archive and defines `TAILREMOTE_TSEMBED` only when it
exists; without it the app builds and behaves as upstream.

## Use

```bash
tailremote tailnet embedded --hostname <name>   # then restart the host
tailremote status                               # first run prints the login URL
tailremote tailnet system                       # back to the system client
```

State lives in `~/Library/Application Support/TailRemote/tailnet/` (node key, `tsnet.log`).
`TAILREMOTE_TS_AUTHKEY` logs in with an auth key instead of the URL. The tailnet needs
MagicDNS and HTTPS Certificates enabled.

## Keeping up with upstream

Everything fork-specific lives in `tsembed/`, `macos/Sources/CTSEmbed/` and
`macos/Sources/TailRemote/EmbeddedTailnet.swift`. Upstream files carry only one-line hooks,
each marked `// fork:`, plus the conditional link in `macos/Package.swift` and the media relay
in `TailRTCBackend.swift`:

| File | Hook |
| --- | --- |
| `TSAccess.swift` | `executable()` returns `EmbeddedTailnet.cliPath`; `run()` hands that path's commands to `EmbeddedTailnet.run` |
| `TailscaleProxyPeer.swift` | in embedded mode the only trusted loopback proxy is this process (the in-process HTTPS proxy) |
| `Updater.swift` | the manifest is the fork's own `latest.json` on GitHub Releases (td builds) |
| `App.swift` | `tailremote tailnet …` is handled before the upstream CLI |
| `Media/TailRTCBackend.swift` | start / stop the UDP relay, strip remote candidates, `tailscale_only` off |
| `Package.swift` | link `libtsembed.a` and define `TAILREMOTE_TSEMBED` when it exists |

`EmbeddedTailnet.run` answers the only CLI commands TSAccess issues (`status --json`,
`serve status --json`, `serve --bg --https=N URL`), so upstream changes to how TSAccess uses
them need no fork change as long as the commands stay the same.

Only when an upstream release is worth having (the fork does not track every release):

```bash
git fetch upstream --tags
git merge vX.Y.Z                                   # conflicts are only ever in the hooks above
git grep -n 'fork:' macos/Sources                  # every hook still present
tsembed/build.sh && macos/build.sh
TAILREMOTE_SETTINGS_PATH=$(mktemp) swift test --package-path macos   # upstream suite, system mode
```

Run the tests with a throwaway settings file: on a Mac where embedded mode is on, the real
settings make the updater and loopback-proxy tests take the embedded branches.

## td releases

The fork's updater reads
`https://github.com/davidfuzju/tailremote/releases/latest/download/latest.json`, so updates
come only from this fork's GitHub Releases, never from updates.tailremote.com.

```bash
tsembed/release.sh 2.3.2.1             # build macos/dist/v2.3.2.1-td: .tar.xz (updater), .dmg, latest.json
PUBLISH=1 tsembed/release.sh 2.3.2.1   # also create GitHub release v2.3.2.1-td (HEAD must be pushed)
```

td version = `<upstream version>.<td revision>`, shown as `2.3.2.1-td`. The updater drops the
`-td` suffix and compares the four numbers, so bump the last one for a fork-only change and
restart at 1 after merging a new upstream release.

The app is signed with whatever `macos/build.sh` picks (the installed app's identity, else
Developer ID, else Apple Development, else ad-hoc) unless `SIGN_IDENTITY` is set. Once the
installed app has a Team ID, the updater only accepts updates signed by the same team.
