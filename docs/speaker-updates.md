# Speaker firmware updates

How a controller checks for and installs speaker firmware over UPnP, researched in December 2026, and what Soffos does.

## What Soffos does

Soffos checks every speaker (stereo pair halves and home theater satellites included) once it finds them after launch
and whenever Settings > Sonos opens. That tab lists the speakers that can be updated. "Update Speakers..." starts each
speaker's update with `BeginSoftwareUpdate` and the arguments the Sonos app sends: the speaker's own target URL from
the manifest, `Flags` `2`, and `ExtraOptions` `system_version=<manifest system_version>,updateID=<ManifestRevision>`.
It then polls each speaker's device description until it reports the new version, for up to 30 minutes, and checks
again.

- A speaker that was sent the call, including one whose call timed out or lost its connection, is recorded in
  `settings.json`, written to disk before the call, and shown as updating while Soffos polls it, also while it
  restarts and drops out of the room list. It is never sent the
  call again until it reports the new version or 30 minutes have passed, across relaunches too. If the record can't
  be written, the call isn't sent. A speaker that answers with a SOAP fault refused the update and can be tried
  again.
- Manifests are fetched, and firmware URLs passed to speakers, only from `update.sonos.com` and
  `update-firmware.sonos.com`: the manifest URL comes from any device on the local network that answers as a speaker.
  A manifest request follows a redirect only to HTTPS on one of those hosts.
- A speaker is offered an update only when its device description's `swGen` and the manifest's `swgen` name the same
  software generation. The `UpdateItem`'s `Swgen` describes the household's offer, not the speaker's installed
  software, so it isn't used. A speaker without `swGen` is reported as one Soffos can't tell about, not as up to date.
- Bridges and Boosts aren't in the room list, so they aren't updated.

## Checking

`ZoneGroupTopology#CheckForUpdate(UpdateType, CachedOnly, Version)` is read-only. It returns the household's
`UpdateItem`: `Version`, `UpdateURL`, `ManifestURL`, `ManifestRevision` and `Swgen`. `CachedOnly=0` makes the speaker
ask the update server; `1` reports what it already knows.

The `UpdateItem` describes the household's update, not the speaker's. Each speaker's target comes from the manifest
(`update.upm` at `ManifestURL`): the last `<image>` entry for its model whose `fromver_min`/`fromver_max` range
includes its current version, otherwise the manifest's `default_version` if the model is in the `model_list` for the
manifest's `swgen`. The model and submodel are the second and third parts of the device description's
`hardwareVersion` (`1.20.1.6-2.1` is model 20, submodel 1).

Example: in December 2026 a Play:1 (model 20) on 86.12-83150 was offered household version 98.1-83231, but the
manifest's model-20 entry (`fromver_min="54.2-71230" version="86.12-83150"`) keeps it on 86.12: it is up to date.
Comparing the speaker's version with the `UpdateItem` version alone would wrongly report an update.

## Installing

`ZoneGroupTopology#BeginSoftwareUpdate(UpdateURL, Flags, ExtraOptions)`. `Flags` is a `ui4` bitmask and
`ExtraOptions` a string. Neither is documented by Sonos. What others send:

| Source | Flags | ExtraOptions | UpdateURL |
| --- | --- | --- | --- |
| Official Sonos controller, observed on the network by a SoCo reviewer | `2` | `system_version=<manifest system_version>,updateID=<ManifestRevision>` | not shown |
| SoCo 0.33.0 (`begin_software_update`, written by a Sonos employee, tested on S1 and S2 including a Play:1) | `0x40` | empty | the speaker's target URL from the manifest |
| CR100-Bridge (emulates speakers for old CR100 controllers) | expects `2` | empty | |
| Manual flashing gist for 1st-gen ZonePlayers | `0` | not sent | a local HTTP server |
| LoxBerry-Sonos (Loxone plugin) | the string `ui4` (a bug) | empty | the household `UpdateURL` |

Known bits: `0x40` makes the speaker report progress on TCP port 4444 (`STATUS?phase=...;percent-complete=...`,
`ERROR?...` lines; S2 only, an S1 speaker installs without reporting). `0x2` is what the SoCo reviewer saw Sonos's
controllers send; its meaning is unknown.

Sources:

- SoCo PR with the implementation, review and the observed official request: https://github.com/SoCo/SoCo/pull/1030
- SoCo code: https://github.com/SoCo/SoCo/blob/master/soco/update.py
- CR100-Bridge: https://github.com/DanielDavis05/Cr100-Bridge
- ZonePlayer flashing gist: https://gist.github.com/flexyneat/f9030c18de197ab3febd4b8581449e19
- LoxBerry-Sonos: https://github.com/Liver64/LoxBerry-Sonos

## Risks

- No public report found of a speaker bricked by `BeginSoftwareUpdate`. Forum reports of "bricked" systems after
  official updates turn out to be app or network problems.
- The speaker verifies the whole package's signature before it writes anything to flash; `Flags` and `ExtraOptions`
  values do not get past that check (reverse-engineering notes: https://github.com/Dicklesworthstone/frankensonos).
- Losing power while the speaker writes the new firmware is the known way to brick one.
- Repeated `BeginSoftwareUpdate` calls can leave the speaker's update manager stuck (it answers 200 and does nothing)
  until it is power-cycled.
- Picking the target by "last image entry wins" can move a speaker that was deliberately downgraded to S1 back to S2.
  Honour the speaker's own software generation (`swGen` in the device description).
