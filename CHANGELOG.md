# Changelog

All notable changes to Infinite Ammo. Versions are the `PluginVersion` in `InfiniteAmmoPlugin.cs`
(the single source of truth); each release is published via `release.ps1`.

## Unreleased

- **Fixes the mod being completely dead on Nuclear Option v0.35.** v0.35 renamed `MountedCargo`
  to `MountedUnit`, so `Update` referenced a type that no longer exists and threw a
  `TypeLoadException` every frame, disabling every feature
  ([#2](https://github.com/cosistra/nuclear-option-infinite-ammo/issues/2)). Pod stations are now
  detected by their `MountedUnit` weapons rather than `WeaponStation.Cargo`, which v0.35 uses
  for internal cargo bays. `MountedUnit.Rearm` now restores the pod's `ammo` itself, so the
  manual fix-up is gone; the `weaponIndex` rewind is still needed.
- **Internal cargo bays refill.** v0.35's new `UnitCargo` bays (vehicles and containers deployed
  off a ramp or airdropped) inherit the empty `Weapon.Rearm`, so they never came back. Once a bay is
  empty and `CargoReloadDelay` has passed, it is rebuilt from its own loadout list, which the
  game keeps after deploying, and can drop again indefinitely.
- **ECM capacitor reads exactly 100% again.** v0.35 added `extraCapacitance`, and the gauge reads
  `charge / (maxCharge + extraCapacitance)`, but `SetFullyCharged` only fills `maxCharge`. The
  patch now fills to the full capacity, which is the same ceiling the game itself clamps to, so
  lasers and other electrical systems get no more than a full vanilla capacitor would give.

## 1.4.0

- **New `InfiniteECM` toggle (default on): the capacitor stays pinned at exactly 100%.** The ECM
  jammer is a `Countermeasure`, but its `ammo` is a constant 1 and it never overrides
  `Countermeasure.Rearm`, so the rearm loop was a no-op for it. What actually runs down is the
  shared electrical capacitor — `RadarJammer.Fire()` draws from it every frame it is held, and
  `PowerSupply.GetPowerAvailable` curves off as charge falls, fading the jamming. Implemented as a
  Harmony prefix on `PowerSupply.FixedUpdate` rather than a call from `Update`: the cockpit
  CAPACITOR gauge only refreshes on `onChargeChanged`, which fires from inside `FixedUpdate` after
  that step's draw, so topping up anywhere else leaves the readout flickering at 98–99% while
  jamming. Scoped by reference to the local aircraft, so AI keep their normal power budget.
  (Harmony ships with BepInEx 5 — no new dependency.)
- **Dropped cargo can be released more than once.** 1.3.1 restored the pods and their ammo count but
  they still would not drop again. `WeaponStation.LaunchMount` fires `Weapons[weaponIndex]` then
  increments, and returns immediately once `weaponIndex >= Weapons.Count`; `WeaponStation.Rearm`
  only rewinds that cursor inside its `MountedMissile` branch, and cargo takes the other branch. The
  cursor stayed parked past the end forever. It is private, so it is now rewound by reflection after
  a cargo rearm, with a load-time warning if the field ever disappears.
- **Cargo no longer respawns into the path of the pod behind it.** Cargo reappears *on the pylon*,
  so replenishing a station the moment it emptied could put a pod back in the way of one still
  queued to drop — release B, B respawns, release A, A strikes B on the way out and damages the
  aircraft. Cargo now waits until **every** cargo station on the airframe is clear (pods are often
  one-per-station, so a per-station check was not enough), then waits out the new
  **`CargoReloadDelay`** (default 1s) so the last one falling away has separated. Cargo also ignores
  `KeepConsumablesTopped` outright — instant top-up is precisely the collision case. An explicit
  per-type entry in `WeaponReloadTimers` still overrides the delay.

## 1.3.1

- **No more "Refueled by …" spam on the HUD.** `Aircraft.SetFuelLevel` only prints the action
  report when the refueler is non-null, so we now pass `null` — the same call the game itself makes
  when setting fuel at spawn. Tanks still fill; the message is gone entirely.
- **Fixed the perpetual refuel loop.** If `FuelRefillTarget` sat at or barely above `FuelThreshold`,
  the tanks refilled to exactly the trigger point and re-triggered on the next frame — refueling
  every frame forever. The refill target is now floored at `FuelThreshold + 5%`.
- **Dropped cargo can actually be used again.** 1.3.0 restored cargo visually but it stayed
  unusable. `MountedCargo.Fire()` sets `ammo = 0`, and `MountedCargo.Rearm` never puts it back — it
  only re-enables the GameObject and restores mass/drag/RCS. `WeaponStation.AccountAmmo()` sums the
  raw `ammo` field, so the station still reported `Ammo == 0`, and `WeaponStation.Ready()` requires
  `Ammo > 0` — the pod reappeared on the pylon and could never be dropped again. `GetAmmoLoaded()`
  *is* overridden correctly (`fired ? 0 : 1`), so the field is now re-derived from it after rearm.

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
