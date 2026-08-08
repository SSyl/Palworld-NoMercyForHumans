# No Mercy For Humans

Makes The Mercy Ring, Pal Tamer's Glasses, and the Mercy Hit passive stop working on humans. Pals still get spared exactly as before.

A human that Mercy would have spared dies instead. Anything that isn't a human is untouched, and Mercy itself is untouched.

## Where to install it

Health is decided by whoever hosts, so it has to run there.

| How you play | Where it goes |
|---|---|
| Singleplayer | Your own game |
| Hosting co-op | Your own game, friends need nothing |
| Dedicated server | The server, clients need nothing |

A client-only install does nothing and says so:

```
[NoMercyForHumans] not the authority - install this on the host or dedicated server. Nothing will change here.
```

## Install

Copy this folder into `.../UE4SS/Mods/NoMercyForHumans`. `enabled.txt` is what tells UE4SS to load it.

## Settings

`Scripts/config.lua`. Anything missing or mistyped falls back to its default and says so.

| Setting | Default | What it does |
|---|---|---|
| `KillHumans` | `true` | Humans Mercy would have spared die instead |
| `DebugLogging` | `false` | Logs one line per human finished. Errors and warnings are logged either way |

## What counts as a human

A character whose class data says it is not a pal, cross-checked against its tribe (tribe is an internal number representing different groups/pals/npcs. All humans appear to be 336). Both have to agree, so a single bad read can't get a pal killed.

Players are never touched. They read tribe 0 rather than 336, and the class test excludes them separately in case the tribe can't be read.

## What's covered

Mercy stops sparing a human when the killing blow came from:

- you, wearing the Mercy Ring or Pal Tamer's Glasses
- a pal you're riding, while you wear the ring or glasses
- any pal with the Mercy Hit passive

## What isn't

- **Your pal fighting on foot, with only the ring.** A pal inherits your ring only while you ride it. That's base game behavior, and without Mercy the human dies on its own anyway.
- **Burn and poison.** They take a different path through the game that this mod never touches, and in the base game they ignore Mercy anyway and kill humans normally. If you also run [True Mercy](https://github.com/SSyl/TrueMercy), set its `ProtectHumanNPCs` to `false` - that option exists for this, and leaves burn and poison free to finish humans while pals keep their Mercy floor.

## Checking it works

Set `DebugLogging = true`, reload, and kill a human with the ring on:

```
[NoMercyForHumans] finished BP_NPC_Hunter_C_2147299679 - BP_BlackGriffon_Normal_C_2147329607 hit it for 5959 (ridden)
```

The route is `own Mercy` when you or a Mercy Hit pal landed the blow, and `ridden` when it came
from a mount carrying your ring. If nothing is dying, that distinction is the first thing to
check.
