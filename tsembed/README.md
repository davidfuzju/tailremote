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
