# LAN inventory status file

`http://pub.lan/status/lan-inventory.json` carries LAN inventory **counts only**
for epigaea#674's Lab Status Networks lens ([#167](https://github.com/lentago/betula/issues/167)).
No names, MACs or IPs ever appear in it: pub.lan is LAN-readable.

Produced by `scripts/lan_inventory_status.sh` on the Firewalla, hourly at :22
(`cron/user_crontab`). It reads the same redis `host:mac:*` inventory as the
Loki collector and does not change what that collector captures.

## Fields

```json
{
  "schema": 1,
  "generated_at": "2026-12-09T05:04:22Z",
  "online_window_seconds": 900,
  "new_window_seconds": 86400,
  "segments": {
    "LAN-1": { "devices_total": 200, "devices_online": 98, "new_24h": 0 },
    "IoT":   { "devices_total": 14,  "devices_online": 2,  "new_24h": 0 }
  },
  "totals": { "devices_total": 214, "devices_online": 100, "new_24h": 0 }
}
```

| Field | Meaning |
|---|---|
| `schema` | Always `1`. |
| `generated_at` | ISO-8601 UTC time the counts were computed. Refreshed hourly. |
| `online_window_seconds` | A device is *online* if its `lastActiveTimestamp` is within this window (default 900). |
| `new_window_seconds` | A device is *new* if its `firstFoundTimestamp` is within this window (default 86400). |
| `segments.<name>` | One entry per segment. `LAN-1` is `br0` (192.168.139.0/24), `IoT` is `br1` (192.168.1.0/24). A segment with no devices is absent; devices whose interface cannot be resolved go under `unknown`. |
| `devices_total` | Devices Firewalla has ever recorded on that segment (known inventory). |
| `devices_online` | Devices seen active within `online_window_seconds`. |
| `new_24h` | Devices first seen by Firewalla within `new_window_seconds`. This is the "new or unknown" count: Firewalla treats a never-before-seen MAC as new. |
| `totals` | Sums across segments. |

Segment labels come from `SEGMENT_MAP` (default `br0=LAN-1,br1=IoT`); an
unmapped interface is reported under its own interface name.

## Delivery route

The NAS already exports `/volume1/lentago` to the LAN over NFS (`sec=sys`,
`all_squash`), so **no new credential exists on the Firewalla or the NAS**. Each
run mounts `192.168.139.6:/volume1/lentago/web` transiently (`sudo mount -t nfs`,
NFSv3, `nolock,soft`; the box has no `mount.nfs` helper, hence the explicit
`addr=`/`mountaddr=` options), writes `status/.lan-inventory.json.tmp`, renames it
to `status/lan-inventory.json`, and unmounts. Nothing stays mounted. A dead NAS
makes the run fail rather than hang: the mount, copy and rename each run under
`timeout 30`, a `flock` lock stops runs stacking, and the script refuses to
publish if more than 5% of redis device reads fail (the old file then goes
stale instead of being replaced by a skewed one). A leftover temp file is
removed on exit. A failed run leaves the
previous file in place, so consumers see it go stale rather than vanish.

**Integrity dependency:** the export is LAN-open (`192.168.139.0/24`,
`all_squash`), so any LAN host could overwrite this file and mislead the
Networks lens. The lens's trust in the file is only as strong as that export;
tightening NFS exports to specific hosts (homelab known pending work) would
close it, and the Firewalla's address would need to stay on the allowlist.

**Device dependencies:** beyond `jq` and `redis-cli`, the script uses `sudo`,
`mount`, `mountpoint`, `timeout` and `flock`, all present on the Firewalla
(checked 2026-12-09), and the kernel NFS client.

## Deploy and verify

Merging to `main` is the deploy: `gitops-sync.sh` pulls the script, and the
crontab entry is applied by `update_crontab.sh` (see README § GitOps).

```bash
DRY_RUN=1 /home/pi/.firewalla/betula/scripts/lan_inventory_status.sh   # print JSON, write nothing
tail /home/pi/.firewalla/config/lan_inventory.log
curl -s http://pub.lan/status/lan-inventory.json
```
