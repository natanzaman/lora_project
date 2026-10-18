# Location policy: combined draft (Natan's to edit)

Status: **implemented (P2E, MeshKit 0.5.0)**, from the version Natan marked ready (2026-10-17, chat 12: "The location policy draft is ready."); brief `docs/briefs/fable40-p2e.md`. The demo adopted it in P2E; festy adopts it in Task 2. Sections below that say 0.4.1 are the plan as written before the 0.5.0 verdict.

How to edit: change any cell in place, add rows, or strike them out, or write under "Natan's changes". The **Recommended** column is the hub's suggestion; it becomes the policy unless you change it. When you're done, set Status to `ready` (or just tell the hub).

Sources, read 2026-10-17: festy `main` at `214e9e9` (`Sources/FestyCore/MyLocationPolicy.swift`, `App/Mesh/MyLocationDirector.swift`, `Sources/FestyCore/MeshFix.swift`, `Sources/FestyCore/MeshSupport.swift`, `App/CrewModel.swift`) and MeshKit `main` at `03adffc` (`Sources/MeshKit/Location/LocationSourceSelector.swift`, `NodeLocationSource.swift`, `NodePosition.swift`, `Sources/MeshKit/NodeConfig/NodeConfigPlan.swift`).

Facts the rules rest on:
- festy as shipped always uses the phone's GPS: the radio is used only with the setting `mesh.nodeIsPrimaryLocation` on (default off; `-meshNodePrimary` turns it on for one DEBUG run).
- MeshKit's selector (used by the demo) uses the radio's GPS whenever the radio is connected, and checks nothing else.
- MeshKit sets up the radio to take a GPS fix every 120 s and broadcast every 120 s (sooner after 25 m of movement, "smart broadcast"). The crew channel's position precision is 32 bits (full).

## How switching works (recommended)

```
                 all of A–G true, and ≥ 60 s since the last switch
  [PHONE GPS] ───────────────────────────────────────────────▶ [RADIO GPS]
   (at launch)                                                     │
       ▲                                                           │
       └──────────────── any of A–G false (at once) ───────────────┘
          the last radio position stays on the map, marked "aging",
          until the phone's first fix; after 15 min it reads "last seen <time>" (rule 15)

  A  setting on (rule 1)       E  radio's own fix ≤ 5 min old (rules 4, 10)
  B  radio paired              F  radio fix accuracy ≤ 60 m (rule 6)
  C  radio connected           G  arrow / finder not open on screen (rule 8, except rule 14)
  D  radio on this crew
```

The policy is checked on every input change and every 15 s (rule 11). The two GPS sources never run at the same time (rule 13).

## Rules: today vs recommended

| # | Rule | festy today | MeshKit today | Recommended | Why |
|---|---|---|---|---|---|
| 1 | On/off setting | `mesh.nodeIsPrimaryLocation`, off by default | None; the host decides whether to build the selector at all | An "allowed" input to the shared policy. festy keeps it off until hardware check B passes | Safety: an unproven path can't silently replace GPS that works |
| 2 | Source at launch | Phone | None; radio as soon as it connects; phone after 15 s without a connection; phone at once if no radio was ever paired | Phone | Speed: the phone gets a fix in seconds; the radio may have none yet |
| 3 | Switch phone → radio | Needs: setting on, paired, connected, crew matches, arrow/finder closed, fix ≤ 5 min old, ≥ 60 s since the last switch | Needs: radio connected. Nothing else | festy's conditions plus rule 6 (A–G above) | Battery: save the phone's GPS only when the radio's position is actually usable |
| 4 | "Fresh" radio fix | ≤ 5 min | No age check. A connected radio with no GPS lock (indoors) stays the source and the phone's GPS stays off: "my location" stops updating. **MeshKit bug** | 5 min | Stability: with a fix every 120 s, 4 min allows only one missed fix before switching back and forth |
| 5 | Switch radio → phone | At once when any condition fails | Only after the radio has been disconnected for 15 s; never because of a stale fix | At once | Accuracy: no gap in my position; the phone's GPS needs a few seconds to its first fix anyway |
| 6 | Accuracy check | None (a ± estimate is computed for display only) | None; `accuracyM` is filled from precision bits but never checked | Reject a radio fix less accurate than 60 m (precision under 19 bits); full precision (no accuracy value) passes | Safety net: the crew channel is set to full precision, so this triggers only on a misconfigured radio. 19 bits ≈ 59 m, 18 bits ≈ 118 m. The radio's real GPS quality (HDOP) is not read |
| 7 | Hold between switches | 60 s since the last switch, checked only before phone → radio | None | 60 s, phone → radio only | Stability: stops switching back and forth on Bluetooth blips, without delaying the safe direction |
| 8 | Arrow / finder open | Phone | Not an input | Phone | Speed: the phone updates every second, the radio every 120 s |
| 9 | Grace after connecting | 30 s: while already on the radio, a missing or stale fix is tolerated for 30 s after connecting. A disconnect switches to the phone at once | None | **Remove** | Almost never applies: getting onto the radio already needs a fresh fix. The old draft's wording ("30 s before giving up on the radio after a reconnect") did not match the code |
| 10 | Trusting the fix's timestamp | The radio's stamp is clamped to between arrival − 15 min and min(arrival, now) + 60 s. Own positions from the radio's stored node list must be ≤ 10 min old | Drops a fix with no trusted time, or one not newer than the last. No guard against a radio clock running ahead | festy's clamp, in the shared policy. Keep in 0.4.1; delete in a later release if the phone tests show position stamps are always GPS time (Natan, 2026-10-17). For crew markers a GPS stamp from 2023-01-01 on is trusted however old; the 15 min lower bound covers only the send time (Fable review RV-3, 2026-10-17) | Safety: a fast radio clock must not make an old fix look fresh. With rule 17 and a crew of festy-set-up radios it should rarely fire; it stays because the firmware's stamping is not verified on hardware |
| 11 | When the policy re-checks | Every runtime change, plus every 15 s | Only on connect / disconnect | Both | Rules 4, 10 and 15 depend on age, so they need a timer |
| 12 | Map during a switch | Starts or stops the phone's GPS; the last shared position stays, unmarked | Clears `latest()` on every switch: blank until the new source's first fix | Keep the last fix, marked "aging", until the new source's first fix | Accuracy: the map never goes blank |
| 13 | Both GPS sources at once | Never | Never | Never | Battery |
| 14 | *new:* phone location permission denied, or location off | Not handled | Not handled | Radio allowed even with arrow/finder open (G is skipped); A–F still apply | Accuracy: otherwise someone with a working radio but no phone permission has no "my location" at all |
| 15 | *new:* old positions (mine and every crew member's) | No marker | No marker | Never hide an old position. After 15 min, label it plainly: "last seen <time>". A richer style can come later (Natan, 2026-10-17) | Clarity: people stay findable from their last position, and nobody mistakes it for a live one. 15 min matches festy's oldest-stamp limit (rule 10). Crew members' markers are drawn by festy's map, so that part is festy's change |
| 16 | *new:* lag while moving | Not handled | Not handled | Accept it; no rule. Shorten the radio's 120 s fix interval only if the phone tests show a problem | A "fresh" radio fix can be up to 120 s old: about 170 m behind at walking pace (1.4 m/s). Rule 8 already gives the phone's GPS where it matters; a shorter interval costs radio battery |
| 17 | *new:* set the radio's clock on connect | Not done | Not done (Meshtastic's admin `set_time_only` is in MeshKit's protos, unused) | On every connect, MeshKit sends the phone's clock (UTC seconds) to the paired radio. Keep rule 10 as well (Natan, 2026-10-17) | Accuracy: fixes the cause of wrong stamps on my radio. Rule 10 still catches stamps written before the clock was set (the radio's stored list) and stamps from crew radios whose own phone never set them. Phone clock, not Firebase: works offline. Not verified: whether firmware accepts it while the radio has GPS time |

## To add (in the rules above)

1. **Rule 1, on/off setting as a policy input.** Why: festy's flag is the reason it uses the phone today, and the shared policy must keep that switch.
2. **Rule 14, phone permission denied.** Why: no "my location" at all otherwise, even with a working radio.
3. **Rule 15, old positions stay, labelled "last seen <time>" after 15 min.** Why: an old position is still useful for finding someone, but must not look live.
4. **Rule 16, lag while moving: accepted, measured on phones.** Why: a known cost of the radio's GPS, so it's a decision, not a surprise.
5. **Rule 17, set the radio's clock on connect (and keep rule 10).** Why: radios without a GPS lock have no correct time; this fixes my own radio's clock at the source, and rule 10 covers what it can't.

## To remove or improve

1. **Remove rule 9 (30 s connect grace).** Why: it almost never applies, and the old draft described it wrongly.
2. **Replace MeshKit's radio-first default and 15 s delay** (rules 2, 3, 5) with the shared policy. Why: it ignores freshness, crew and accuracy, and causes the frozen "my location" bug (rule 4).
3. **Fix MeshKit clearing `latest()` on every switch** (rule 12). Why: the map goes blank between sources.
4. **festy: share a radio fix with its ± estimate, not accuracy `-1`** (`CrewModel.publishNodeFix`). Why: crew members see "unknown accuracy" for every radio position today. (festy's change, in the festy 0.4.1 adoption task.)
5. **Move festy's timestamp clamp into MeshKit** (rule 10). Why: a fast radio clock is a MeshKit input problem; fix where the bug lives.

## Natan's changes

(Write here, or edit the table above.)

## Fixed by the plan (not part of the policy)

- One shared, pure policy in MeshKit (`Sources/MeshKit/Location/`), with one test per rule; `LocationSourceSelector` uses it. 2E edits `Sources/MeshKit/Location/*` and its tests (whether the demo's wiring is in 2E's scope is for the 2E brief; the 0.4.1 plan doesn't say). `MeshClient` does not own the selector (2B design Q1); hosts build it from `currentSession()`.
- Stays 0.4.1 (no breaking change): the aging flag is a new property or stream, not a new `Active` case; new `LocationSourceSelector.init` parameters have defaults. Behaviour changes (rules 2–7) go in the release notes.
- festy deletes its own `MyLocationPolicy` when it adopts 0.4.1 (Task 2 of the 0.4.1 plan).
- Not verified on hardware, on the phone-test list (Task 3): whether the radio sends its own position to the phone on every 120 s fix or only when it broadcasts; whether a position's timestamp is always the GPS fix time (never the send time), and what a radio without GPS lock sends (decides whether rule 10 can go); whether firmware accepts the phone's time (rule 17) while it has GPS time.
