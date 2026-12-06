# Field Queue (FS25_FieldQueue)

Works through a list of fields on its own: **AutoDrive** drives to each field, **Courseplay** works
it, then on to the next. Plan it once on the map, press Start.

Requires [Courseplay](https://github.com/Courseplay/Courseplay_FS25) and
[AutoDrive](https://github.com/Stephan-S/FS25_AutoDrive), with an AutoDrive destination at each field.
English and German.

**Download:** the mod zip is attached to each [release](https://github.com/Dr-House1337/FS25_FieldQueue/releases).

## Use

1. **Alt+Q** opens the menu on the map page.
2. Pick the vehicle (the one you sit in, or **N**).
3. Click a field, **X** adds it. Repeat. **G** sorts by distance.
4. **Enter** starts. Missing courses are generated first.

## Modes

| Mode | For | How it runs |
| --- | --- | --- |
| Fieldwork | cultivating, sowing, mowing, harvesting | drive there, work the field, next |
| Forage wagon | tools that fill up while working | unload when full, come back, carry on |
| Fertilize | tools that run empty: spreader, sprayer, seeder | refill, work, refill again until done |
| Supplier | an AutoDrive hauler for a vehicle you drive yourself | **Alt+N** next field, **Alt+B** back |

## Also

- **Unloaders for harvesters (experimental):** pick AutoDrive vehicles as a combine's or chopper's
  crew (**U**); they follow it from field to field. They can get stuck or block a field entrance.
- **Contracts:** on a field with a running contract the vehicle stops once the contract is done
  (100 %), or works the whole field if you choose so.
- Your own Courseplay courses can be used; single player syncs them, multiplayer has upload and
  download buttons.
- Merged fields are recognised from their course and worked once ("12+13").
- A crop per field when a seeder is attached.
- **Return at the end:** after the last field the vehicle drives there.
- Saved lists, a fleet page with every vehicle's queue, a course library page.
- A stopped queue continues where it was, also after loading a savegame.
- Multiplayer and dedicated servers.

Console: `fqDebug` (status), `fqVerbose` (detailed log), `fqFields`, `fqCourses`.

Author: DrHouse. Thanks to the Courseplay and AutoDrive teams.
