# Gen3 Overworld Battles

Single wild and trainer battles use the current map as their backdrop and draw the
combatants using the local PokÃ©mon Mystery Dungeon Red Rescue Team sprite pack.
The battle engine supplies the commands, HP bars, effects and capture flow.
Combatants line up ahead of the trainer in 2D and Papermon, with one empty tile
between them and the same sprite scale as Wild Overworld.
The trainer can step back up to two tiles for the shot. Tight areas fall back
to regular battle positioning. Missing species use the standard
battle sprite. Double, link, facility and Safari battles use their usual scenes.

Gen3 Wild Overworld actors are hidden while the field is drawn during battle.
Its encounter logic and spawn lifetime are managed by Wild Overworld.

The field level-up effect uses rising gold sparkles over the active Pokémon.
The battle engine still presents level and stat changes.

## Installation

Import the Red Rescue Team sprite pack in Gen1Recomp. In MODS, import
the mod ZIP and enable it for Ruby, Sapphire, Emerald, FireRed or LeafGreen.

Supported battles use the regular field rendering pipeline and its camera settings.
The battle intro hides the large trainer sprite. With field placement active,
the send-out and capture balls travel from the trainer to the target tile,
using the native battle timeline and the equipped ball sprite.
Combatants hold an idle pose and use their walk cycle while attacking.
Battle particles and full-screen battle effects are hidden in the field view.

## Battle menu opacity

In the mod options, **Battle Menu Opacity** controls the background and frame
of the battle dialogue, action and move panels, plus both Pokémon info boxes. Choose 100%, 85%, 70% (default)
or 55%. Text, cursors and health bars keep their normal opacity.

## Field move effects

Tackle lunges toward the target, Water Gun travels as a projectile, and Growl
draws expanding rings. Other moves use contact, projectile or status effects
with colors based on their type. These effects use the combatants' field positions in 2D
and Papermon. Battle timing, hit checks and damage use the native battle engine.
