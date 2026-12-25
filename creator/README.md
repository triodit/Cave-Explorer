# Cave Level Creator

A Windows program for people who make caves for Cave Explorer: pick a scan, build it, fly through it to set
the start and place tags, and export one `.cave` file. Players never see it. It is a Godot project of its own,
so nothing of it can end up in the player's game, and settings and files of the two never mix.

What users are told is in the [guide](../docs/level-creator.md) and [README-download.txt](README-download.txt).

## How it is put together

| | |
|---|---|
| `creator/` | the program: `creator.gd` switches between `home.gd`, `new_cave.gd`, `build_view.gd` and `editor.gd` |
| `scripts/`, `shaders/` | copies of the game's own, made by `sync.ps1` and not in git. Change them in `game/`, never here |
| `../pipeline/convert_cave.py` | the converter: runs the usual pipeline steps and reports to `build/status.json` |
| `bundle_converter.py` | copies the Python, PDAL and Open3D the converter needs out of the pipeline's conda environment |
| `stand_in_dll.py` | writes an empty `spatialite.dll`: the usual one has GPL parts, and the converter does not use it |
| `licences/`, `godot_licences.gd` | notices and licence texts that go into the download |
| `build.ps1` | makes the folder people download |

The editor (`editor.gd`) is the game's `cave_view.gd` with a panel, so authors see what players get.

Each cave is a folder in `%USERPROFILE%\Cave Level Creator`: the inside of a `.cave` file, plus `creator.json`
(which scan, how far the build is), `master/` (the cleaned scan) and `build/` (log, in-between files).
`cave_packer.gd` exports only the files it names, so none of those go out.

## Tags

An optional key in `cave.json`, in game coordinates (metres, Y up):

    "tags": [{"text": "Big formation", "pos": [1.2, -0.4, 3.0]}]

The game shows them in the cave and on the map, in another colour than the player's own pins, which are kept
elsewhere (`game/scripts/cave_tags.gd`). Cave Explorer 0.6.0 and newer show them; older versions ignore the key. The start is `start_position` and
`start_look`, which those versions read already.

## Run from source

    .\sync.ps1
    Godot --path creator

It then uses the Python in `<folder above the repository>/tools/envs/cave`, or `-- --converter=FOLDER`.

## Build the download

    .\build.ps1 -Godot ...\Godot_v4.8-stable_win64_console.exe -Env ...\envs\cave -Python ...\python.exe -To ...\new-folder

`-Python` is one with `pefile`. The converter carries the Godot editor program, because only that has the
texture compressor. The result is about 1.1 GB unpacked.

## Tests

`creator/creator_tests.gd` works the real screens with real key presses; its first lines list the options. Give it a
projects folder of its own, for example:

    CaveLevelCreator.exe --resolution 1600x900 -- --test=all --scan=FILE --out=FOLDER --projects=FOLDER

## Measured

On an 8-core PC with 32 GB, other builds running at the same time:

| Points | Time | Most memory | `.cave` |
|---|---|---|---|
| 0.1 million | 0.5 min | 0.7 GB | 1.6 MB |
| 2.9 million | 7 min | 4.3 GB | 32 MB |
| 20 million | 24 min | 7.9 GB | 52 MB |

The warnings about memory and the expected time in `scan_info.gd` come from these.
