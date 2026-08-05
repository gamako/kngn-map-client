# Tile fetch visualiser — intent

Status: intent only. No design, no API, no file layout decided.
Audience: whoever (human or agent) takes this to a design and then an implementation.

This document records **what is wanted and why**, and the constraints that are already
settled. It deliberately does not choose module boundaries, types, or function
signatures. Where a constraint is fixed, it says so and gives the reason; where it is
open, it says so in §11.

---

## 1. Purpose and scope

**The goal is to prove that an external HTTPS call works from a KNGN app, and to make
that proof watchable.**

Two things must both hold at the end:

1. A request to a public HTTPS endpoint completes, and the bytes it returns become
   pixels on screen.
2. A viewer, watching the screen, can see the requests happening — one at a time, in
   order, with the arrival of each one visible as an event.

The subject of the app is **the fetching**, not the map. Map tiles are the payload
because they are convenient (public, keyless, PNG, and already useful once decoded),
not because a map viewer is wanted. A finished map tells you nothing about how it
arrived; that gap is the whole content of this app.

Out of scope: being a usable map viewer. Panning exists only to create demand for
tiles.

### Hot-path declaration

Per frame: at most 20 tile blits at 128×128, one spinner arc, one in-flight sprite.
The only full-area write is the background clear, which goes through
`pixelops.fill32`. PNG decode and all network work happen off the frame loop; the
frame loop receives an already-decoded `[]u32` and blits it. No allocation in the
frame loop — tile slots are a fixed array sized to the grid at comptime, and the
queue has a fixed capacity.

---

## 2. What is being verified

The app is also the test. A headless run must be able to assert:

- a real TLS connection was established and an HTTP response was received
- the response body was decoded and reached the framebuffer
- the requests happened in the order they were queued

The two assertions that matter are "the network call completed" and "the bytes became
pixels". Everything else in the app exists to make those two visible.

---

## 3. Subject: why raster map tiles

Considered and rejected, with reasons, so nobody re-opens these without new
information:

| Subject | Why not |
|---|---|
| Weather (single point time series) | No spatial dimension, so nothing to sequence. One request, one curve. Verifies HTTPS but has no content beyond that. |
| Earthquake feed over a static basemap | Also one request. Good as a first smoke test, but there is no queue to watch. |
| Elevation tiles with per-pixel terrain shading | Strong on its own merits and worth keeping as a later direction, but the per-pixel work becomes the subject and displaces the fetching. |
| Reprojection | Same problem, more so. The interesting part is the inverse mapping, not the transport. |
| TLS / HTTP internals visualiser | Correct subject, but requires driving `std.crypto.tls.Client` directly and teeing the wire bytes. Too much work for a first app. |

Raster tiles win because **demand is naturally plural and ordered**. Moving the view
creates several needed tiles at once, which is what makes a queue exist and therefore
what makes the sequencing visible.

---

## 4. Fetch discipline: strictly serial

**Decision: one request in flight at a time, FIFO.**

The reason is not only simplicity. Serial plus FIFO means the Nth tile requested is
the Nth tile to arrive. Network variance becomes *duration only*, never *reordering*.
Consequences:

- a snapshot taken at a given frame index is stable without modelling latency
- no seeded latency injection is needed to make the animation reproducible
- there is no scheduling policy to design, and therefore none to explain

Cost accepted: this is not how a real map client behaves. Real clients run several
connections, prefetch, cancel, and fall back to parent tiles. The app is a teaching
instrument, not a reference client, and the honest framing in any accompanying text
should say so.

---

## 5. Screen

Fits the default 780×600 window.

| Region | Size | Notes |
|---|---|---|
| Tile grid | 5 cols × 4 rows at 128px = 640×512 | 128px is a 256px tile drawn at half scale |
| Viewport frame | centre 3 cols × 2 rows = 384×256 | drawn as an outline over the grid |
| Queue strip | 640×70, below the grid | horizontal, head at the left |
| Counters | 140 wide, to the right | plain numbers, no chrome |

**The frame is a rule, not decoration.** Inside the frame, tiles are fetched. Outside
it, they are never fetched and stay empty. The ring of empty slots outside the frame
is there so the viewer can see *where demand will appear next*. When a pan crosses the
frame edge, a spinner appears in a slot that was empty a moment ago — that visible
moment is the point of showing the outside at all.

Prefetching the ring would destroy this. See §8.

---

## 6. Tile states

| State | Meaning | Appearance requirement |
|---|---|---|
| empty | outside the frame, or inside but not yet noticed | clearly not a tile; must not read as "loading" |
| queued | needed, waiting its turn | spinner |
| in flight | the single request currently open | spinner, plus a distinction from queued |
| ready | decoded and blitted | the tile image, no ornament |
| failed | request or decode failed | distinct from every state above |

**The queued / in-flight distinction is load-bearing.** If those two look alike, the
serial discipline is invisible and the app loses its subject. Anything that separates
them works — colour, spinner speed, a border — the requirement is only that they are
not confusable.

`failed` is included even though it complicates the state set, because a demo about
HTTPS in which failure is invisible is a demo that hides half of what it is about.

---

## 7. Timing contract

Real tile fetches complete in roughly 50–150 ms. At 60 Hz that is 3–9 frames, so the
spinner and the arrival animation would both be over before they were seen. The
animation must be slowed, and there is a right way to do it.

**Decision: the fetch is real, the presentation is padded.**

- spinner: held for a minimum number of frames, even when the bytes arrived sooner
- arrival animation: a fixed number of frames, always
- suggested starting values: 20 frames and 15 frames, to be tuned by eye

**Durations are counted in frames, not seconds.** This is the constraint that matters.
Under the harness manual clock, frame-counted animation is exactly reproducible —
`step 60` lands on the same pixels every run. A seconds-based duration reads the real
clock and loses that property, which would cost the app its verifiability for no
benefit.

---

## 8. Non-goals

Each of these was considered and excluded. They are excluded to protect the subject,
not because they are hard.

- **Concurrency.** Removes the visible ordering. See §4.
- **Prefetching the ring outside the frame.** Destroys the meaning of the frame. See §5.
- **Parent-tile fallback** (showing a stretched low-zoom tile while waiting). Fills the
  slot that the spinner needs to occupy.
- **Cancellation** of queued tiles that leave the frame during a pan. Interesting
  behaviour, but it multiplies the state transitions. Revisit only after everything
  above works.
- **Zoom**, initially. Panning is enough to create demand.
- **Being a map viewer.** No labels, no attribution UI beyond what the tile source
  requires, no geocoding, no controls beyond panning.

---

## 9. Determinism and verification

The app must remain verifiable headlessly, which means the network must be optional at
run time.

- a cache directory: responses are stored on first fetch and reused afterwards
- an offline mode: cache hits only, and a miss is an error rather than a request —
  this is what makes an unattended run deterministic
- fault injection: a way to force a failure so the `failed` state can be snapshotted

This mirrors the existing record/replay arrangement in `libs/recipe` and the harness,
and should follow whatever convention that already establishes rather than inventing a
parallel one.

The app must expose enough state through probes that a headless run can assert without
reading pixels. Illustrative only — the actual probe names and keys are a design
decision:

```
action pan 1 0
await tiles ready=6 600
digest tiles          # needed / queued / inflight / ready / failed, and the queue order
digest fb crc=...
```

The valuable assertion is the queue order, because that is what the serial discipline
guarantees and what a regression would break silently.

---

## 10. Build order

The order matters and is part of the intent.

1. **Grid, frame, states, queue, and both animations — with a fake fetch.** No network
   at all; a stub that yields a solid colour after the spinner's minimum frames. Get
   the state machine and the timing right here. `snapshot fb` should already work at
   the end of this stage.
2. **Panning.** Confirm that crossing the frame edge is what creates demand, and that
   the queue fills and drains as expected.
3. **Replace the stub with real HTTPS.** Only now does TLS, PNG decode, caching, and
   error handling enter.

Stage 3 is last **because mixing animation tuning with transport debugging stalls
both**. In stages 1 and 2 every problem is a logic problem with a visible cause. If
the order is inverted, a wrong-looking screen has two possible explanations and each
iteration costs a network round trip.

---

## 11. Open questions

To be resolved during design, not now:

1. **Tile source.** Needs to be public, keyless, PNG, TLS-compatible with the Zig
   version in use, and acceptable to use at demo volume. Attribution obligations and
   any usage policy must be checked and honoured before this is published.
2. **What the arrival animation carries.** The decoded tile image itself, or a
   placeholder that resolves into the tile on landing. The first is more honest, the
   second is cheaper.
3. **Where the animation is driven from.** The frame loop needs a notion of "this tile
   is N frames into its arrival"; whether that lives on the tile slot or in a separate
   list is a design decision.
4. **Failure policy.** Retry, or stay failed until the view moves? Staying failed is
   simpler and arguably more informative.
5. **Panning granularity.** Whole tiles per keypress is much simpler than free pixel
   panning and may be enough. Free panning makes the frame-edge moment smoother but
   introduces partial tiles at the grid boundary.
6. **Whether the queue strip shows tile coordinates.** Useful for debugging, possibly
   noise for a viewer.

---

## 12. Success condition

Someone who has never seen the app watches it for thirty seconds and can describe,
unprompted, that tiles are requested one at a time and that each one appears when its
request finishes. And a headless run asserts the same thing in under a second.
