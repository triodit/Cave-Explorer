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
3. **Shrink.** Colours the surface from the scan (or uses intensity as grey if there is no colour),
   then simplifies it to about 300,000 triangles.
4. **Package.** Writes the `.glb`, tidies it with gltfpack, makes the thumbnail and picks a
   starting spot out in the open passage.

## Options

| option | what it does |
|---|---|
| `--triangles 300000` | triangle budget for the model. More = more detail, bigger file |
| `--voxel 0.02` | thinning size in metres (default picks 1–2 cm based on scan size) |
| `--up y` | use when the scan has Y pointing up instead of Z (glTF meshes are always Y-up). Tip: the up axis is usually the one with the smallest range in `pdal info --summary` |
| `--reuse-master` | skip the slow cleaning step and rebuild from `master\cave.copc.laz` (minutes instead of tens of minutes on big scans) |
| `--caves-root PATH` | where caves are written (default `D:\CaveGame\caves`) |

## Known limits (prototype)

- One level of detail per cave. Big caves get coarse at 300k triangles. Next step: cut big caves
  into chunks with 2–3 detail levels each (TODO in the script).
- gltfpack runs in plain mode. Godot 4.8 cannot load quantized (`KHR_mesh_quantization`) or
  meshopt-compressed files at runtime (tested), so models are about 25 bytes per triangle.
- The thumbnail is a shaded top-down map, not a view from inside.
- Cleaning a 300+ million point scan takes about 20 minutes, mostly reading the LAZ file on one CPU core.
- Scans without colour (XYZ only) come out plain grey; scans with only intensity get a grey from the intensity.
