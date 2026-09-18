# Field Queue (FS25_FieldQueue)

Build a list of field jobs that run **back-to-back, fully automatic**, by combining
**Courseplay** (the field work) and **AutoDrive** (the driving between fields). Set up your
jobs once, press **Start**, and walk away.

> ⚠️ **Requires [Courseplay](https://github.com/Courseplay/Courseplay_FS25) and
> [AutoDrive](https://github.com/Stephan-S/FS25_AutoDrive).**
> Field Queue does nothing on its own — it orchestrates these two mods. Both must be installed
> and configured (AD routes + CP courses) for the map you play.

The interface is available in **English and German** (Deutsch).

## Features

- Queue any number of jobs. Each job = an **AutoDrive destination** + a **Courseplay course**.
- Five job modes:
  - **Fieldwork** – CP works the field, AD drives there (and optionally back).
  - **Forage Wagon** – CP and AD cooperate to unload a full wagon mid-field and continue.
  - **Fertilize** – refill at a fill point, AD to the field, CP spreads, repeat until done.
  - **Combine Unloader** – an AD-driven unloader waits at a wait point, then serves the harvester (and dumps when full) once it starts cutting; one unloader per job.
  - **Supplier** – an AD-driven hauler shuttles a fill type from a source to a field you work manually; advance it field-to-field with a hotkey.
- Filter AD destinations by group and CP courses by folder.
- Name, **save, load and delete** queues (stored per savegame).
- Integrated directly into the in-game menu — no extra window.
- **Multiplayer / dedicated-server** support.

## Installation

1. Install Courseplay and AutoDrive.
2. Copy `FS25_FieldQueue.zip` into your `mods` folder.
3. Enable all three mods for your savegame.

## Usage

1. Get into the vehicle you want to automate.
2. Open the in-game menu (**Esc**) → **Field Queue** tab.
3. On the **Add Job** tab: pick the mode, an AD destination and a CP course (plus a fill point /
   unload point / return point if the mode needs one), then **Add Job** (footer button).
4. Repeat for as many fields as you like; reorder the selected job with **Page Up / Page Down**.
5. Press **Start**. The vehicle drives to each field, works it, and moves on to the next.

### Keybinds

All rebindable under *Options → Controls*.

- **Continue queue (CP running)** — default **Left Alt + C**. Hand a manually-started Courseplay job
  back to the queue (continues from the selected job once CP finishes).
- **Supplier → next field** — default **Left Alt + N**. Sends every supplier paired to your current
  AD target on to its next field (see *Supplier* below).
- **Supplier return / end** — default **Left Alt + B**. Sends those suppliers to their return marker.

### Saved queues

The **Saved Queues** tab lets you **Save / Load** named queues (footer buttons) and **delete** the
selected one with the **Delete** key. They are stored under
`modSettings/FS25_FieldQueue/<map>/<savegame>/`.

### Combine Unloader

An unloader serves **one harvester** across its fields, so its queue holds a **single job** — adding
another replaces it.

1. **On the harvester** (its Fieldwork jobs): optionally set an **Unloader Wait** marker — a parking
   spot where the unloader waits until the harvester is actually cutting. It can sit **off the field**
   (beside it, on a field track, anywhere with AutoDrive access) and is **reusable**: one wait spot set
   on any of the harvester's fields is used for them all. The **Unloader Wait** field only appears
   while you're seated in a harvester. *(No wait marker set? The unloader just drives to the field and
   waits there instead.)*
2. **On the unloader:** add a **Combine Unloader** job with the harvester's **field** as the AD
   destination (this is how AutoDrive pairs them) and a **dump** point (where AutoDrive empties a full
   trailer).
3. Press **Start** on the unloader. It pre-stages at the wait point (parked, not yet unloading); once
   the harvester starts cutting that field, AutoDrive takes over serving, dumping and the return.
   Between fields it pulls back to the wait point, then re-engages at the next field.

For **two unloaders** on one harvester, enable AutoDrive's *"call next unloader at X % fill"* so the
spare is brought in before the active one is full — AutoDrive handles the hand-off and parks the spare
on the field. Put the field's AD destination on a **cleared entry/headland** so the spare waits on cut
ground rather than in standing crop.

### Supplier

A support vehicle (e.g. a slurry tanker) shuttles material from a **source** to a **field** while you
drive the worker (the spreader) **manually** — AutoDrive does the hauling, you do the field work.

1. **In the supplier** (the hauling vehicle): pick **Supplier** mode and add a job per field — set the
   **AD destination** to the delivery field (this is the **pairing key**), a **fill type** (what to load
   at the source), the **source** (pickup point), and an optional **return**. Press **Start**; it shuttles
   source → field via AutoDrive's *PickupAndDeliver* and keeps the field supplied on its own.
2. **In the worker:** set the worker's **AutoDrive target** to the field you're working — the supplier
   delivering there is now paired to you. Drive the field manually and refill from the supplier.
3. **Move on:** when a field is done, the two hotkeys (pressed *in the worker*) drive the supply:
   - **Supplier → next field** (**Left Alt + N**) — sends every supplier paired to your current target
     on to its next field, and moves your own AD target along with it.
   - **Supplier return / end** (**Left Alt + B**) — sends those suppliers to their return marker.

One supplier can cover several fields (one job each); multiple suppliers delivering to the same field
all advance together. Pairing is by AutoDrive target, so it works wherever the supplier currently is.

## Multiplayer / dedicated servers

Field Queue works on dedicated servers, with one caveat about Courseplay courses:

- Courseplay course files live on the **client** that created them, not on the server. The first
  time a queue needs a given course on a dedicated server, a **client that has that course must be
  connected** so the course can sync across.
- In practice: keep a player with the courses connected while queues run. Once a course has been
  used during a session it stays available on the server for the rest of that session.

## Configuration

Field Queue has no settings of its own. **Field exit follows AutoDrive's own per-vehicle "Exit
field" setting** — set it on the vehicle in AutoDrive's settings and Field Queue's between-field
hops respect it (*closest* uses a plain drive leg; *default* / *after start* use the designated
field exit).

## Console commands

Type these in the in-game console (the vehicle you are currently in is the target):

| Command | Description |
| --- | --- |
| `fqStart` / `fqStop` | Start / stop the queue. |
| `fqContinue <jobNr>` | Continue from a job while CP is already running. |
| `fqSave <name>` / `fqLoad <name>` / `fqQueues` | Manage saved queues. |
| `fqClear` | Empty the current queue. |
| `fqVerbose` | Toggle verbose logging (off by default). On a dedicated server, run it from a client — the server forwards its log lines to **your** game's console/log only (per-client; it won't spam other players). Run it again to stop. |
| `fqDebug` | Print status, AD markers, CP courses and jobs. |

## Known limitations

- **Combine Unloader** (setup above) is the most involved mode — constant monitoring needed
- **Dedicated-server course loading** needs a connected client with the course (see above).
- **Forage Wagon / Fertilize resume:** after loading a savegame mid-field in these cycle modes,
  the field is restarted from the beginning rather than resumed at the exact spot.

## Credits

- The **Courseplay** and **AutoDrive** teams — Field Queue builds directly on their work.
- Author: **DrHouse**

