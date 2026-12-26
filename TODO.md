# Cave Explorer TODO

## Beta (in progress)

- [x] Finish Peristerionas rebuild (chunked, 3 detail levels, under 1 GB)
- [x] Rebuild all 7 caves in chunks with 3 detail levels (Elaphes rebuilt lighter: 577 MB, 16.7M triangles)
- [x] `.cave` single-file pack format (`pipeline/package_cave.py`)
- [x] Public catalog and release downloads for the 7 openly licensed beta caves (`caves-v1` release + `catalog/catalog.json`)
- [x] Menu downloads with progress bar, cancel, sha256 check, cache, update, delete
- [x] Open a `.cave` file directly: button, drag-and-drop, Documents drop-in folder, fully offline
- [x] Open a `.cave` passed on the command line ("Open with", future file association)
- [x] Windows beta build without caves, pre-release `v0.1.0-beta`
- [x] v0.2.0-beta: streamed tiles for all 7 caves (`caves-v2` + `catalog/catalog-v2.json`), GPU-ready textures
- [x] v0.3.0-beta: maps made in the game, smoother flying (Vulkan renderer, detail levels blend)
- [x] v0.4.0-beta: minimap and marks, rock texture for grey scans, flashlight first, short on-screen text
- [x] v0.5.0-beta: compass toggle, level gauge only in Starfighter, and `cave-denoise` as a separate download
- [x] v0.5.1-beta: level gauge on/off with L in any flight mode (starts on only in Starfighter)
- [x] v0.6.0-beta: shows the tags a cave's maker placed, in the cave and on the map
- [x] Push code to github.com/triodit/Cave-Explorer (MIT for code, caves keep their own licences)
- [ ] Double-click file association for `.cave` (needs an installer; for now use "Open with")

## Privacy and caving groups

- [x] Optional per-cave password at conversion (`package_cave.py --password`; PBKDF2-SHA256 600k + AES-256-CBC + HMAC-SHA256, decrypted in memory only, "remember on this PC" off by default)
  - Limit: anyone with the password can still extract the data.
  - A forgotten password cannot be recovered: rebuild the pack from the raw scan.
- [ ] One PRIVATE repo per caving group; group data is sacrosanct and never public
- [ ] Keep raw scans forever (archive plus a second copy off this PC)
- [ ] Strip location data (GPS, georeferenced coordinates, metadata) from packs by default
  - Partly done: game models are recentred to 0,0,0 and cave.json stores no real-world offset. Still to check: master copies, SOURCE/credits text, thumbnails.
- [ ] Trim or hide areas such as entrances on request
- [x] Game reads a list of catalog sources (setting `cave_explorer/catalog_urls` + `user://catalog_sources.txt`)
- [ ] Private catalogs per group (hosting and access, e.g. private repo release assets or a group drive)
- [x] CaveLedger sign-in, private cave list and resumable downloads, tested against the mock server (`tools/caveledger-mock`)
- [x] CaveLedger: 22 of 22 checks on Windows against its test site, through Cloudflare
- [x] CaveLedger: sign-in, downloads and deleting checked on Windows on the live site
- [ ] CaveLedger later: thumbnails, stay signed in (needs Windows protected storage)
- [ ] Get the scan owner's written permission before anything goes public
- [ ] Record per cave: owner, contact, licence or permission, what may be shared

## Level making

- [x] Cave Level Creator v0.1.0-beta, a separate program: import a scan, build, set the start, place tags, export a `.cave` (`creator/`)
- [x] Plain-language guide for it (`docs/level-creator.md`)
- [ ] Guide for getting a good scan out of common scanners and apps
- [ ] Level Creator: try it on more PCs and graphics cards, and with scans above 20M points
- [ ] Level Creator: notice damage inside `.e57` and other formats, as it does for `.laz`
- [ ] Offer cave processing as a service to groups (intake, turnaround, delivery)
- [x] One-click pipeline wrapper for non-coders (Cave Level Creator)

## In-game maps

- [x] Plan, level slider, cross-sections, side views, pins, one map sheet as SVG, PDF and DXF
- [ ] Map symbols and lettering in the game (for now: finish in Inkscape)
- [ ] Check a saved DXF in a real CAD program

## Game polish

- [ ] Store a good start point and direction per cave (some start facing a wall; Cave Level Creator can set it now)
- [ ] Allow real north per cave when the owner supplies it
- [ ] Optional hole filling for scan gaps
- [x] Qesem has no colour; the Greek caves are grey from intensity: a made-up rock texture goes on grey scans by itself (pause menu: when grey / always / never)
- [x] Minimap (N) and marks you leave while exploring (B)
- [ ] Check triangle counts on a real GTX 1650-class card (now 3-4.6M per frame in lit mode, up to 5.7M with the flashlight)
- [ ] Optional: browser version, collision mode, guided tours or points of interest
