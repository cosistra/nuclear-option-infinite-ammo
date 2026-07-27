# Changelog

All notable changes to Infinite Ammo. Versions are the `PluginVersion` in `InfiniteAmmoPlugin.cs`
(the single source of truth); each release is published via `release.ps1`.

## 1.3.0

- **Fixes the mod being completely dead on Nuclear Option v0.34.0.** The patch changed
  `WeaponStation.Rearm()` to `WeaponStation.Rearm(int ammoToRearm)`. The old compiled call site
  referenced an overload that no longer exists, so Mono threw `MissingMethodException` on entry to
  `Update()` — which aborted the *entire* update body. That is why weapons, countermeasures **and**
  fuel all stopped at once rather than just ammo. It was invisible in `LogOutput.log` because
  BepInEx's `WriteUnityLog` defaults to `false`, so the exception never reached the file.
  The new argument is a **quantity to add**, not a target, and the belt-gun path does
  `ammo + ammoToRearm` with no clamp — so we pass the deficit (`FullAmmo - Ammo`). Passing
  `FullAmmo` would overfill any station that was not already empty.
- **Dropped cargo (ammo boxes / pods) is now restored.** Cargo stations were previously skipped
  outright. `MountedCargo.Rearm` re-enables the jettisoned object and restores the hardpoint's
  mass, drag and RCS. Jettisoned drop *tanks* are unaffected — they are `FuelTank` components, not
  weapon stations, and are gone once released; the fuel path refills the tanks that remain.
- **No longer constructs a phantom `Unit` every frame.** `Unit` is a `NetworkBehaviour`, so
  `new Unit { ... }` produced a component with no GameObject — Unity logged a "created using the
  'new' keyword" warning each frame and handed the game an object its own null checks treat *as*
  null. The player's own aircraft (an `Aircraft`, which derives from `Unit`) is now the instigator.
- **The scene gate can no longer silently kill the mod.** `Update()` previously returned early
  unless a flag set by `sceneLoaded` matched `"GameWorld"`, and that flag was reassigned on *every*
  scene load. v0.34.0's `MapLoader` returns `AlreadyLoaded` and fires no `sceneLoaded` event when
  switching missions in-world, which would strand the flag. The scene hook now only clears stale
  reload deadlines; `GameManager.GetLocalAircraft` is the real gate, as it already returns false
  outside a flight. Fail-soft instead of fail-dead.

## 1.1.0

- **Rearms ALL weapon stations, not just the currently selected one.** Previously, linked guns on
  multi-weapon mounts and any station not currently selected by the player would run dry and never
  refill. Now every station on `aircraft.weaponStations` is checked and rearmed when empty. This
  also covers AI-gunner stations on multi-crew aircraft — the gunner's gun now refills even though
  the player never selects it.
- **Rearms ALL countermeasure dispensers.** The original implementation only rearmed the active
  countermeasure. All dispensers (via `GetComponentsInChildren<Countermeasure>`) now refill
  individually when empty.
- **Switched entry point to `GameManager.GetLocalAircraft`.** Replaced the brittle
  `GameObject.Find("Player(Clone)")` + `GetComponent<Player>()` chain with the MP-aware
  `GameManager.GetLocalAircraft(out Aircraft aircraft)` call — this is the correct API for
  accessing the local player's aircraft and is null-safe across scene transitions.
- **Added `KeepConsumablesTopped` toggle** (`General/KeepConsumablesTopped`, default `false`).
  When enabled, all stations and countermeasures are topped up the moment any ammo drops below
  full, rather than waiting for zero. Useful for sustained fire drills.
- **Louder singleplayer-only messaging.** The load log now reads:
  `"Infinite Ammo v1.1.0 loaded — SINGLEPLAYER ONLY. Rearm/refuel writes are ignored on multiplayer servers."`

## 1.0.0

- Initial faithful BepInEx 5 port of DaBlackPantha's MelonLoader "Infinite Ammo" mod.
- Config: `InfiniteWeapons`, `InfiniteCountermeasures`, `InfiniteFuel`, `FuelThreshold`,
  `FuelRefillTarget`, `VerboseLogging`.
- Fixed the fuel-refill trigger: the original compared the wrong value (`fuelLevel` setpoint
  instead of `GetFuelLevel()` actual ratio), so tanks never topped up after spawn. This port
  uses `GetFuelLevel()` as the trigger and writes `fuelLevel` as the refill target.
