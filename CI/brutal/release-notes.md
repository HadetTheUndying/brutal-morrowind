## Combat animations and first-person view

- Fixed clinch entry desynchronization: arm movement, weapon grips and camera motion now start together, without freezing and restarting the arms.
- Restored camera motion and tracking of the opponent during the clinch struggle.
- Fixed detached shoulders and visible gaps between the arms and body during dual-dagger clinches, including at wider fields of view.
- Fixed NPCs standing up or moving during a ground finisher started just before they recover. Victims stay prone throughout the execution, and surviving victims are released if it is interrupted.
- Fixed robes and bulky cuirasses protruding into the first-person view when looking up or crouching in Dark Messiah animation mode.
- Sprint and falling attacks follow Dark Messiah's charged-attack controls. Spear and halberd sprint attacks preserve momentum.
- Fixed kicks: lethal hits immediately carry the kick's momentum into ragdoll without slow motion, and close-range archer kicks require contact.

## Balance

- Melee attacks now spend fatigue based on weapon weight and charge. Repeated quick attacks gradually cost more, especially into an active block.
- Fatigue does not regenerate during attacks or held charges. Exhausted attacks are weaker, cannot stagger and do not drain the defender's fatigue on block.
- Melee NPCs pursue retreating or circling targets more effectively and flank more smoothly.
- NPC blocks cost 15% less fatigue. NPCs counter exhausted players and resist light-attack stun locks.
- Shield users react to aimed missiles after a short delay. Spellcasters use combat magic and keep their distance.

## Movement and magic

- Hoptoad and other Jump effects add their full magical bonus to the kinetic Acrobatics jump, without a separate magic-bonus cap. Ordinary jumps retain their existing curve.
- Levitation speed respects effect strength, Speed and encumbrance. First-person legs hold an airborne pose with gentle independent sway instead of running in midair.

## Stability

- Changing animation sets, teleporting or becoming paralyzed no longer leaves the affected special attack or finisher active.

## Updating

To update from **0.3.3** or **0.3.2**, replace the Linux package or run the Windows installer. This release uses import recipe **38** and reuses your existing Dark Messiah import. No reimport is required. Saves and settings carry over.
