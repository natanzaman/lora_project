# Location policy: combined draft (Natan's to edit)

Status: **draft, waiting on Natan's edits.** Once he's done, the hub writes the 2E brief from this file (group 2E, Wave 2, alongside 2B). The policy will be adopted by both the MeshKit demo and festy.

How to edit: change any row in place, add rows, or strike them out. Rows marked *new* are the hub's suggestions and are not in either current policy. When you're done, set Status to `ready` (or just tell the hub).

Sources: festy's `festy_app/App/Mesh/MyLocationDirector.swift` (its current policy) and MeshKit's `Sources/MeshKit/Location/LocationSourceSelector.swift` (the demo's). 2A flagged that the selector ignores accuracy (F40-2A-1).

| Rule | Draft |
|---|---|
| Default at launch | Phone GPS (festy) |
| Phone → radio | Radio connected, crew matches, radio position fresh, 60 s since the last switch (festy), and the radio position is accurate enough (*new*: MeshKit's selector ignores accuracy today, the gap 2A flagged) |
| "Fresh" | Under about 5 min (festy). Could be tightened to about 4 min, since the radio sends every 2 min (*new*, optional) |
| Radio → phone | At once when any condition fails (festy). The last radio position keeps showing, marked as aging, until the phone's first fix arrives, so the map never goes blank (*new*) |
| Map arrow or finder open | Phone (festy) |
| After a reconnect | 30 s grace before giving up on the radio (festy) |
| Where it lives | One shared, pure policy in MeshKit (`Sources/MeshKit/Location/`), used by both the demo and festy (fix where the bug lives). festy's own copy is deleted when it moves to 0.4.0 |

## Natan's changes

(Write here, or edit the table above.)

## Fixed by the plan (not part of the policy)

- 2E edits only `Sources/MeshKit/Location/*` and its tests, so it runs beside 2B without touching 2B's files. `MeshClient` does not own the selector (2B design Q1); hosts build it from `currentSession()`.
- Wiring the demo onto the new policy waits until 2B has ported the demo onto `MeshClient` (2B edits those demo files). festy adopts it in the festy phase after `0.4.0`.
