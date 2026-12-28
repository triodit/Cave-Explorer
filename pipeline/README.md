# Cave processing pipeline

This turns a big raw lidar scan of a cave into a small 3D model the game can load.
Heavy work happens once, on the build PC. Players only ever download the small result.

## What you need

Everything is already installed on the build PC (see `D:\CaveGame\SETUP-NOTES.txt`).
The script runs in the "cave" Python environment:

    D:\CaveGame\tools\envs\cave\python.exe

## Adding a new cave (one command)

1. Put the scan somewhere, for example `D:\CaveGame\caves\_incoming\my-cave\scan.laz`.
   Works with point clouds (`.las`, `.laz`, `.e57`, `.ply`), text point files (`.txt`, `.xyz`, `.pts`,
   columns x y z [intensity] [r g b]) and finished meshes (`.glb`/`.gltf` with textures, `.obj`, `.stl`;
   points are scattered over the surface first).
   Put a `SOURCE.txt` next to it saying who made it and the licence (it gets copied along).
2. Open PowerShell and run (one line):

       D:\CaveGame\tools\envs\cave\python.exe D:\CaveGame\repo\pipeline\process_cave.py "D:\CaveGame\caves\_incoming\my-cave\scan.laz" --id my-cave --name "My Cave" --credit "Who scanned it" --license "CC BY 4.0" --source-url "https://..."

3. Start the game. The new cave shows up in the menu by itself.

`--id` is the folder name (short, no spaces). `--name`, `--credit` and `--license` are shown
on the cave's menu card. If the cave comes out lying on its side, run it again with `--up y`.

`convert_cave.py` runs these steps for the separate program Cave Level Creator, which needs no command line
(see [creator/README.md](../creator/README.md)).

## What it makes

    D:\CaveGame\caves\my-cave\
        raw\                 untouched copy of your scan (+ SOURCE.txt)
        master\cave.copc.laz cleaned and thinned point cloud (for re-processing later)
        game\cave.glb        the model the game loads (this is what players download)
        thumb.png            picture for the menu (top-down view)
        cave.json            name, credit, licence, sizes, start position

## What the steps do

1. **Clean (PDAL).** Thins the scan to one point per 1–2 cm cube, removes stray noise points,
   and moves the cave so its middle is at 0,0,0.
2. **Surface (Open3D).** Works out which way each bit of wall faces, pointing it towards the open
   cave so you see the walls from inside. Wraps a surface over the points (Poisson reconstruction),
   then cuts away the parts Poisson invents where there was no scan data.
   Big caves are split into chunks of about 600,000 points so each one can be surfaced at
   close to scan resolution (1–2 cm).
3. **Detail levels.** Colours each chunk from the scan (or uses intensity as grey if there is no
   colour) and keeps 3 versions of it: full detail, a quarter and a sixteenth of the triangles.
   The game shows full detail nearby and the lighter versions further away.
4. **Package.** Writes all chunks into one `.glb` (nodes `c000_l0`, `c000_l1`, ... with the switch
   distances in `cave.json` as `lod_ranges`), makes the thumbnail and picks a starting spot out in
   the open passage. Files stay under about 1 GB even for the biggest caves.

## Options

| option | what it does |
|---|---|
| `--voxel 0.02` | thinning size in metres (default picks 1–2 cm based on scan size) |
| `--up y` | use when the scan has Y pointing up instead of Z (glTF meshes are always Y-up). Tip: the up axis is usually the one with the smallest range in `pdal info --summary` |
| `--reuse-master` | skip the slow cleaning step and rebuild from `master\cave.copc.laz` (minutes instead of tens of minutes on big scans) |
| `--caves-root PATH` | where caves are written (default: the `caves` folder next to the repo folder, e.g. `D:\CaveGame\caves`) |

## Known limits (prototype)

- Models are not compressed. Godot 4.8 cannot load quantized (`KHR_mesh_quantization`) or
  meshopt-compressed glTF at runtime (tested), so gltfpack is no longer used; about 25 bytes per triangle.
- At most 20 million points go into surfacing; bigger scans are thinned to that first.
- The thumbnail is a shaded top-down map, not a view from inside.
- Cleaning a 300+ million point scan takes about 20 minutes, mostly reading the LAZ file on one CPU core.
- Scans without colour (XYZ only) come out plain grey; scans with only intensity get a grey from the intensity.

## Sharing caves: .cave files and the catalog

Each cave becomes one `.cave` file (a zip with `cave.json`, the model, the thumbnail and
`CREDITS.txt`; never raw or master data):

    D:\CaveGame\tools\envs\cave\python.exe package_cave.py mescla joint-mitnor     (or --all)

Files go to `dist\caves\`. Players open them with **Open cave file...**, by drag-and-drop, or
by putting them in `Documents\Cave Explorer\caves`. Bump `"version"` in a cave's `cave.json`
when you rebuild it so players see "Update available".

**Password protection** (optional): add `--password`. You are asked for the password (or set the
`CAVE_PASSWORD` environment variable). Add `--public-thumbnail` to still show the picture before
unlocking. The game asks for the password and decrypts the cave in memory only. A forgotten
password cannot be recovered: package the cave again from its folder.

**Catalog** (the list the game downloads from):

    D:\CaveGame\tools\envs\cave\python.exe make_catalog.py

writes `dist\catalog.json` with download links under `base_url` from `release.json`.
For the public beta: upload `dist\caves\*.cave` and `*-thumb.png` to the `caves-v1` GitHub release
and commit `dist\catalog.json` as `catalog\catalog.json`.
For local testing: `python -m http.server 8765` in `dist\` and
`make_catalog.py --base-url http://127.0.0.1:8765/caves/`, then start the game with
`-- --catalog=http://127.0.0.1:8765/catalog.json`.

## Long caves: streamed tiles (experimental): tile_cave.py

    python tile_cave.py <cave-id>

Turns a processed cave (game\cave.glb) into the streamed tile format: game\tiles.json and
game\tiles.bin next to the model. Each tile gets three detail levels chosen by how far the
shape may drift from the scan (about 2 cm, 6 cm and 18 cm) instead of fixed triangle counts.
Scan colour and the fine bumps are baked into WebP textures, so the meshes can be much lighter.

When a cave folder has tiles.json the game streams it: nearby tiles in full detail, far ones
coarser, loaded in the background within a video-memory budget, so a long cave costs about the
same memory and frame rate as a short one. Start the game with `-- --no-tiles` to compare with
the old model, or `-- --test-fly=<id> --path=points.txt` to time a fly-through.

Before packing for players, make GPU-ready textures (exported games cannot block-compress
textures themselves; without this a cave takes several times the video memory):

    Godot_v4.8-stable_win64_console.exe --headless --script tiles_to_gpu.gd -- D:\CaveGame\caves\<id>

This writes game\tiles.gpu.json + tiles.gpu.bin (BC1 textures with mipmaps, about 2x the WebP
size). `package_cave.py --tiles` packs those when present, then
`make_catalog.py --packs caves-tiles --out ..\catalog\catalog-v2.json` lists them.

    python package_cave.py <cave-id> --tiles [--password]

packs the tile format into dist\caves-tiles\ (kept apart from the published packs).

A pack can be any size. It is an ordinary ZIP (ZIP64 above 4 GB) with tiles.bin stored in one uncompressed
piece, and the game (`game/scripts/cave_zip.gd`) copies it out a few megabytes at a time, so unpacking takes
little memory. Packs above 2 GB need Cave Explorer 0.8 or newer: older versions refuse them, or show an empty
cave. Unpacking needs as much free disk space again as the pack. With `--password` the limit is 2 GB, because
the game keeps a protected cave in memory.

## Base maps for cavers: make_map.py

Makes clean, true-scale base maps from a processed cave, meant to be finished by hand
(names, symbols, notes) in Inkscape or Illustrator. Plain passage fill, crisp walls, a
simple scale bar (feet and metres) and north arrow, and one SVG layer per element:
fill, walls, levels (stacked passages), slice, context, section-lines, sections,
centreline, grid, scalebar, north, caption. Also PDF (print), PNG and DXF (CAD).

    python make_map.py joint-mitnor                       # the whole set with defaults
    python make_map.py elaphes --sheets plan              # whole cave, all levels in one plan
    python make_map.py elaphes --sheets plan --band -12:-8   # only passage between -12 m and -8 m
    python make_map.py elaphes --sheets slice --slice-at -10 --thickness 0.05   # thin horizontal cut
    python make_map.py elaphes --sheets slice --slice-at -10 --thickness 2      # 2 m thick slab
    python make_map.py elaphes --sheets profile --section-every 10   # projected + extended profile, sections
    python make_map.py elaphes --sheets cut --cut 0,0,90 --thickness 1.0      # vertical cut E,N,bearing
    python make_map.py elaphes --sheets cut --cut -30,2,40,4                  # vertical cut between 2 points

Options: --units feet|metres (default feet), --transparent (PNG without background),
--png-dpi, --no-grid, --paper A4..A1/letter/tabloid, --scale 250 (1:250; default the
largest that fits), --lod (model detail used), --out. Heights given to --band and
--slice-at are metres from the top of the scan (0 = highest point, negative = down);
north is the scan's grid north (not verified). --style technical gives the older
depth-coloured sheets. Output goes to D:\CaveGame\maps\<id>\. Maps follow the cave's
licence and privacy rules: maps of a private cave are private too.
