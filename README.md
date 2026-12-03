# Network Diagnostics

**Observe-only.** The mod never sends, blocks or changes anything in the game. It only reads state and writes logs.

SuperBLT mod for PAYDAY 2 that records what happens during lobby joins, heist loads and disconnects. When a join stalls, or you lose the connection, it writes a snapshot of the session: each peer's connection and loading state, which outfit assets are still streaming, and the recent network traffic.

## Requirements

- [SuperBLT](https://superblt.znix.xyz/)

## Installation

Extract to `PAYDAY 2/mods/`. The folder name does not matter.

Optional: bind **Save network snapshot** under Options → Mod Keybinds, and press it whenever you're stuck.

## Output

`mods/Network Diagnostics/logs/<date>_<time>.log`, one file per game launch. The file survives menu/heist transitions. The 20 most recent files are kept.

Nothing is shown in game. Set `NOTIFY_IN_CHAT = true` in `lua/core.lua` for a local chat line when an incident is saved.

### Sending logs

Type `!netlogs` in chat (`/netlogs` works too, unless another chat-command mod takes `/` first), or press the **Send logs (open folder)** key. The command is never sent to the lobby. The mod writes `mods/Network Diagnostics/PD2 network logs.txt`, which holds the newest session logs (newest first, up to 6 sessions and 9 MB, under Discord's 10 MB limit). The header has the Steam name and the PC's UTC offset, so the times can be lined up with other players' logs. A folder window then opens with the file selected, ready to drag into Discord. The file is overwritten each time. The logs include player names, Steam IDs and the game's dialogs.

### Timeline

Written as it happens:

- Lobby: room joins, member status changes (left, kicked, lost Steam connection), leave/destroy (with call stack)
- Join: request sent, host reply (`OK`, `GAME_STARTED`, ...), final result, including vanilla's silent 20 s `FAILED_CONNECT`
- Connection RPCs sent and received: `join_request_reply`, `peer_handshake`, `set_loading_state`, `ok_to_load_level`, `set_member_ready`, `set_dropin`, `kick_peer`, `set_peer_left`, `report_dead_connection`, ...
- Level/lobby loading, load complete, peer sync complete, drop-in pauses
- Outfit loads per peer, with duration
- Peers removed (reason: `left`, `lost`, `kicked`, `removed_dead`, `auth_fail`), network stop and session close (with call stack)
- Game state transitions
- Every dialog the game shows (title and text)

Background traffic (`sanity_check_network_status`, hidden chat messages used by mod networking, `sync_player_installed_mod`, `dropin_progress`) is kept in memory. It is written only with the next incident.

### Incidents

An incident writes a snapshot block. Triggers:

| Trigger | Threshold |
| --- | --- |
| Join request not answered by host | 12 s |
| Host asked "are your outfits loaded?", not answered yet | 15 s |
| A peer's outfit assets still streaming | 20 s |
| In `ingame_waiting_for_players` / `ingame_waiting_for_spawn_allowed` | 60 s |
| Nothing received from host | 4 s |
| Join failed (any result other than joined) | immediate |
| Host removed, you were kicked, Steam disconnected | immediate |
| Entered `server_left`, `disconnected` or `kicked` state | immediate |
| Keybind | immediate |

Each trigger fires once until its condition clears. Incidents within 3 s of each other share one snapshot.

Thresholds are at the top of `lua/core.lua`.

### Snapshot contents

- Game state and how long it has been active
- Session type, host session state, load counter, pending join request, pending outfit confirmation (request id, expected vs. current outfit versions)
- Per peer: `ip_verified`, `in_lobby`, `loading`, `loaded`, `synched`, `ready`, drop-in progress, streaming status
- Per peer outfit: loaded, loading duration, version, equipped items (mask, weapons and skins, melee, suit and variation, gloves, armor), assets still streaming
- Per peer connection: QoS (ping), seconds since last packet, send queue, handshakes, mod count
- Last time each traced RPC was sent/received, with counts
- Ping and silence samples every 5 s for the last 2 minutes
- Background traffic since the previous incident

## Reading a stuck join

After a heist load, the client stays in limbo until the host drops it in. The host only does that once every client has confirmed that it has loaded all other players' outfits (`set_member_ready` mode 3 in reply to mode 4). In the snapshot:

- `host asked for outfit confirmation Ns ago` plus a peer with `loading_assets=Y`: your client is still loading that peer's outfit. `still streaming` lists the asset slots (`unit.mask`, `unit.primary`, ...), and `wears` shows the item ids behind them.
- No pending confirmation, but no `set_dropin` / `set_peer_synched` received: the host is waiting on another client, or never got your messages. Check the `-> set_member_ready` and `-> set_loading_state` lines and the host's `silent` time.
- `Nothing received from host`: connection problem, not a loading problem.

## Loadout ownership check

Every host runs a cheat check on joiners (`NetworkPeer:_verify_outfit_data`): mask and mask parts, both weapons, their mods and color skins, and the melee weapon must exist in the game data and belong to a DLC your Steam account owns. A failure shows "invalid weapon or weapon mod" / "invalid mask" in the host's chat and auto-kicks you if the host has auto-kick enabled.

DLC unlocker mods make DLC items equippable locally but do not change what Steam reports to the host. The mod runs the same check on your equipped loadout against your real ownership (`Distribution:is_product_owned`, which unlockers do not touch), whenever the loadout changes. Failing items are logged and announced in chat, for example `primary mod wpn_fps_...: needs DLC gage_pack_jobs`. Snapshots include the list.

Tradable weapon skins are verified separately against your Steam inventory. A failed skin is silently removed by the host, not kicked, and is not covered here.

## Client-to-client connections

Every player connects directly to every other player, not only to the host. When the host introduces a player (`peer_handshake`), each client opens its own connection, confirms it to the host (`connection_established`), and the host exchanges info between the pair (`peer_exchange_info`, `mutual_connection`). The host will not drop anyone in until every pair is connected.

Logged for each pair:

- `p2p: host introduced X ... -> opened connection: <protocol> <id>`, or `NO connection opened by us: host link protocol A != matchmaking protocol B`. The game only opens a connection to another client when the protocol of the host link equals the matchmaking protocol; otherwise it waits for the other side.
- `p2p: connection object`, `ip_verified`, `add peer`, `cannot confirm connection ... no connection object`
- Host side: `host: handshake P -> peer Q = asked / exchanging_info / true`, and each client's connection report
- Environment at startup and after each join: matchmaking and network protocol, platform flags, and the Network options `net_forwarding` (relays traffic through the host when two clients cannot connect directly), `net_packet_throttling`, `net_use_compression`

Link traces: every peer, the host included, is sampled every second for its first 90 s: seconds since the last received packet, ping, loss, pending, unacknowledged, up/down kbps, window, send queue, `ip_verified`. The first received packet is logged with its delay. If nothing has been received after 15 s, a `Direct link to X never came up` block is written with the whole trace and a verdict:

| Verdict | Meaning |
| --- | --- |
| no connection object | This game never opened a connection to them. See the `host introduced` line |
| packets are queued but not leaving | The connection never got established: NAT traversal or relay failed |
| we are sending but nothing arrives | Traffic leaves this machine; nothing comes back |
| no traffic either way | Connection object exists, idle |

The most useful data comes from both sides: if the other player (or the host) also runs the mod, their log shows whether your packets ever reached them.

`logs/engine_api.txt` lists the method names of `Network`, `SystemInfo`, `DistributionMatchmaking`, `Steam` and a connection object, written once per launch. Names only, nothing is called.

### Link attempts and retries

Each link is an attempt, remembered across lobby rejoins by the player's user id. When a link closes without a single received packet (player removed, or you left the lobby), the log gets a `link: GAVE UP on X after Ns without a packet` line with the verdict and the last samples, even if you left before the 15 s report. If you rejoin and the next link to the same player (within 10 minutes) works, the log says:

```
link: RETRY WORKED with 2:X: attempt 2 connected after 10.9s. Attempt 1 waited 13s with no packet and ended 24s before this one began. Connection conn1 -> conn2 (new connection object)
```

Samples also include the engine's own ping for the connection (`rpc_ping`), and each link logs its connection object id, to tell whether a retry really opened a new connection.

## Hosting: stuck joiners

When you host a heist in progress, every player who joins mid-game is tracked until they spawn. After 30 s (`HOST_JOIN_STUCK`), the mod writes a snapshot with the cause. It checks what the host itself waits for before a drop-in:

| Cause | Meaning |
| --- | --- |
| still loading the level | Joiner's loading screen, with drop-in % |
| A and B are not connected to each other | Two clients never established their direct connection. Vanilla waits for this indefinitely |
| you are still loading outfits of ... | Your game is still streaming someone's mask/weapons |
| X has not confirmed loading everyone's outfits | That client is still loading, or its outfit list does not match yours |
| X has not confirmed the drop-in pause | That client has not acknowledged the pause for the joiner |
| held by your drop-in setting | Drop-in option "hold" (2), or "hold during stealth" (3) while in stealth: the player waits until you let them in |

Before any of that, the host must send the joiner a login ticket (`request_join_auth`), which the game first asks the account service for and waits on with no timeout. The `auth:` lines log when the ticket was asked for and when it arrived (normally well under a second). `still waiting for the login ticket ... after 5s` or `never arrived` means the joiner was stuck on your side: they keep re-sending `request_join` every 2 s until their game gives up.

## Performance

- No per-frame work beyond adding `dt` to a counter. The watchdog runs once per second and reads at most 4 peers.
- Outgoing packets pass through one table lookup. Only connection RPCs, which are rare, are formatted.
- Incoming RPCs: only the connection handlers listed in `NetDiag.RPC` are wrapped. Unit and gameplay handlers are untouched.
- The file is opened, appended and closed per timeline line. Snapshots are written in one call.

## Limitations

- Only sees what your client sees. If the host is waiting on a different client's outfit, you will see yourself as done and not receiving `set_dropin`.
- Outfit asset names are logged as Idstring hashes. Use the `wears` line to match them to items.
- Nothing runs during a loading screen. Stalls there show up as a gap in the timeline, followed by whatever comes after.

## License

MIT, see `LICENSE`.
