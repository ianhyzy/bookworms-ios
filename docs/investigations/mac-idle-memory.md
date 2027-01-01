# Idle memory of the Mac app

Investigated on 2026-12-30, on the TestFlight copy of 1.1.1 (35), which is `main` at `dbabf8e6`. The app had run for 22 hours and was not generating.

## What was seen

Activity Monitor's **Memory** column showed Bookworms at 1.13 GB. The question was whether the local spine model stays loaded between generations.

## What it is

The model was not loaded. `BookwormsLocalSpineModel` unloads the weights and clears the MLX buffer cache 60 seconds after the last request (`idleUnloadDelay`), and the process agreed:

- `footprint <pid>` reported a peak of 5.1 GB and a current footprint of 1.16 GB, so the model's memory had gone back to the system.
- The **neural** category held 656 KB, and `heap -s <pid>` listed no model weights.

Activity Monitor's column counts compressed and swapped memory. Resident memory was 23 MB (`ps -o rss`), and `vmmap -summary <pid>` showed nearly all of the 1.16 GB swapped out.

The 1.16 GB is the app's own state:

- About 400 MB of drawn graphics: CoreAnimation layers, Core Graphics raster data, IOSurfaces, and Metal resources.
- About 240 MB in about 2,100 small unmapped buffers of 16 KB to 624 KB each, which is the size of decoded covers and spine images.
- About 410 MB of heap. The largest named parts were 86 MB in 586 `Data` buffers, 30 MB of Observation registrar storage, 27 MB in seven byte arrays, and 10 MB of `FontAtlas` glyph tables.

The image caches found in the code are bounded: `CoverStore` and the spine edge cache at 96 MB each, and `BoundBook` at 16 entries.

## Where it comes from

A scratch Debug copy of `main`, built with `SWIFT_OPTIMIZATION_LEVEL=-O` as [Check the Mac toolbar for a layout loop](../../README-AI.md#check-the-mac-toolbar-for-a-layout-loop) describes, read the same library with `-BookwormsPreviewFolder` and `-GeneratesWhileCharging NO`. `footprint <pid>` 45 seconds after launch read:

| Launch | Footprint |
| --- | --- |
| `-BookwormsTab share` | 159 MB |
| `-BookwormsTab spines` | 181 MB |
| `-BookwormsTab library` | 211 MB |
| `-BookwormsTab desk` | 473 MB |
| `-BookwormsTab desk -BookwormsPileFrame lifetime` | 654 MB |

So the 1.16 GB is not the app's floor. It builds up with use:

- **Desk.** The pile adds about 260 MB, and about 450 MB with **All Time**, mostly Metal resources. One copy launched on Library and then moved through Desk, Share, Spines, and Library by its **Go** menu rose by about 400 MB on Desk and stayed there on every later tab, because a hidden pile kept its books until macOS reported memory pressure.
- **Generation.** `FontAtlas.shared` and its glyph tables, about 31 MB, stayed for the life of the process once anything read them.
- **The rest of the heap.** The toured copy's heap held none of the 86 MB of `Data` buffers or the 30 MB of Observation registrar storage, so those grow with generation, syncs, or time.

## What freeing the books returns

Freeing a hidden pile's books alone returned no graphics memory: the count of `AGXG16GFamilyTexture` objects in `heap <pid>` stayed at about 590 for an **All Time** pile, and fell to about 65 only once RealityKit's engine stepped again. With the engine stepped after the release and the desk's view taken down (`DeskScenes.releaseBooks()`, `WindowSight`), an **All Time** pile's 727 MB fell to 466 MB with the window closed, 549 MB in another tab, and 602 MB with the app hidden. About 170 MB of graphics memory stays after any release: RealityKit's renderer keeps it once Desk has drawn.

## How the footprint moves over a day

A TestFlight copy of 1.1.1 (36), which has the hidden-scene release, ran for 18 hours while a loop logged `footprint <pid>` every 10 minutes. The Mac slept for parts of the night, so the log has gaps.

| Time after launch | Footprint |
| --- | --- |
| At launch | 265 MB |
| 20 minutes, idle | 205 MB |
| 1 hour | 444 MB, unchanged for the next 13 hours |
| 14 hours | 378 MB to 387 MB |
| 15 hours | 724 MB, then 642 MB 20 minutes later |
| 15.5 to 18.5 hours | 642 MB to 648 MB |

The footprint moves in steps and then holds, so the growth is not a slow leak. What the reader did at each step wasn't recorded. The app quit after the last sample without a crash report, before any `footprint`, `vmmap -summary`, or `heap -s` capture, so the log doesn't show which memory each step added.

## Not checked

- Which memory each step in the day-long log added. Capture `footprint`, `vmmap -summary`, and `heap -s` at each step, not once at the end, because the app may quit first.
- What owns the `Data` buffers and the Observation registrar storage. The TestFlight copy quit before a reference trace, and the scratch copy ran no generation and no sync. `leaks <pid> --trace=<address>` on a copy that has run for a day would name the owners.
- The 2,100 small unmapped buffers, which no scratch launch reproduced.
- Why hiding the app returns less than closing the window.
- Whether RealityKit's renderer can give back the 170 MB it keeps.
- The iPhone, which has no local model.
