# Cave Explorer

**Fly through real lidar scans of caves, right on your PC.**

![The cave menu](docs/images/menu.jpg)

![Inside Joint Mitnor Cave, lit mode](docs/images/joint-mitnor-lit.jpg)

## Download the beta

**[Cave Explorer v0.7.0-beta for Windows](https://github.com/triodit/Cave-Explorer/releases/tag/v0.7.0-beta)** (37 MB)

Unzip it anywhere and run `CaveExplorer.exe`. The game itself is small: you download only
the caves you want, from inside the game.

- Windows 10 or 11, 64-bit
- A basic dedicated graphics card (integrated graphics may struggle with the big caves).
  Making maps needs a card with Vulkan.
- Cave downloads range from 1 MB to about 815 MB (all 7 beta caves together: 1.2 GB)

New in 0.7: if you have a [CaveLedger](https://caveledger.org) account, you can sign in and download the private caves
shared with you. See [Private caves from CaveLedger](#private-caves-from-caveledger). Without an account nothing changes.

New in 0.6: caves can have tags. Whoever made a cave can name places in it, and you see those names in the cave and on
the map. Caves you already have keep working. Making caves yourself? See [Make your own cave levels](#make-your-own-cave-levels).

New in 0.5.1: the level gauge (pitch and roll) can be shown in any flight mode. L switches it on or off, and each
flight mode remembers its own choice: it starts off in Upright and on in Starfighter. It also has a button in the Esc menu.

New in 0.5: K switches the compass on and off, and the level gauge only shows in Starfighter mode. There is also
a separate, optional tool that cleans noise out of cave scans: see [Clean up a noisy scan](#clean-up-a-noisy-scan).

New in 0.4: a minimap that shows where you've been, numbered marks you can leave (B), a rock texture for
scans without colour, and less text on screen (F1 lists all controls). Caves now open with the flashlight on,
and F and G have swapped: F is the light, G the flight mode. Caves you already have keep working.

New in 0.3: the game makes a map of the cave you are in (press M), and flying is smoother. Caves you
downloaded with 0.2 keep working.

New in 0.2: caves stream in tiles as you fly, so they open in under a second and use far less
video memory. `.cave` files from 0.1 still open. The older
[v0.1.0-beta](https://github.com/triodit/Cave-Explorer/releases/tag/v0.1.0-beta) keeps working
with its own cave downloads.

This is a beta. Expect rough edges, and please tell us what you find (see "Get in touch" below).

## What you can do

- **Pick a cave** from the menu and download it with one click. A progress bar shows how far along
  it is, and you can cancel or delete it later.
- **Free-fly** through the cave in two flight modes:
  - **Upright**: you stay level, like walking with a jetpack.
  - **Starfighter**: full freedom, roll with Q and E.
- **Lit or Flashlight** (F key):
  - **Lit**: the whole cave is evenly lit in its real scan colours. Press F to switch to it.
  - **Flashlight**: dark cave and your headlamp. Caves open this way.
- **Make a map** (M key): the game draws a first map for you, with cross-sections and a side view. Move,
  flip or delete what you don't like, pick levels, add your own cuts, and save it all to scale on one page as SVG, PDF and DXF. Finish it in Inkscape or CAD:
  every part is on its own layer. Your cuts and pins are remembered per cave.
- **Compass** on screen so you always know which way is north (K switches it off), and a level gauge with pitch and roll (on in Starfighter mode; L switches it, separately for each flight mode).
- **Open `.cave` files** that someone shared with you: use the **Open cave file...** button, drag
  the file onto the window, or drop it in `Documents\Cave Explorer\caves`.
- **Play offline**: once a cave is on your PC it needs no internet. Caves opened from files
  are never uploaded or reported anywhere.

## Private caves from CaveLedger

[CaveLedger](https://caveledger.org) is a members' library where cavers share caves with the people they choose.

1. Click **Sign in to CaveLedger**. Your browser opens; sign in there and click Approve.
2. Go back to the game. The caves shared with you are in the list, marked CaveLedger.
3. Click **Download**. If the connection drops, the download carries on by itself.
   You can also close the game: sign in again later and click **Continue download**. Big caves can take an hour or more.

Good to know:

- The game never sees your password. It can only list and download caves, and only the ones your account may open.
- You sign in again each time you start the game.
- Signing out throws unfinished downloads away. Closing the game keeps them for two weeks.
- A cave you downloaded stays on your computer and works offline, also after you sign out or lose access to it.
  Anyone who uses your Windows account can open it. When you sign out you can delete these caves in one click.
- Accounts are by invitation: [ask here](https://lylewashington.com/help/?topic=caving).

## For caving groups

Have lidar scans of your cave? We can turn them into a private cave you can explore in the game.

- **Your data stays private.** Each group gets its own private repository; nothing goes public
  without your written permission.
- **Raw scans are kept forever** (archived, with a second copy).
- **Optional password per cave.** Only people you give the password to can open it.
- **Location data is stripped.** Packs contain no GPS or map coordinates.
- **Entrances or sensitive areas can be trimmed or hidden** on request.
- **Share it your way.** A cave is a single `.cave` file: email it, put it on a USB stick or a
  group drive. It works without the internet.

A password keeps casual viewers out; it is not a vault. Anyone who has the password could, with
effort, copy the cave.

**Get in touch:** email [triodit@yahoo.com](mailto:triodit@yahoo.com) or open an [issue](https://github.com/triodit/Cave-Explorer/issues).

## Clean up a noisy scan

**cave-denoise** is a small, separate Windows tool for people who scan caves. You don't need it to play the game.
Give it a `.laz` or `.las` scan and the path the scanner walked (its trajectory), and it removes stray long shots,
the hillside and trees outside the entrance, and clumps of points floating in the air. The points it keeps are
not changed or thinned, so you can carry on in CloudCompare or any other program. It copes with scans bigger than
your computer's memory.

- **Get it:** download `cave-denoise-v1.0-win64.zip` (49 MB) from the
  [release page](https://github.com/triodit/Cave-Explorer/releases/tag/v0.6.0-beta), unzip it, and drag your scan and
  trajectory onto `Drop scan here.bat`. Nothing to install. The step-by-step guide is in the zip, and
  [here](tools/cave-denoise/README.md).
- **Good to know:** it needs the trajectory to do its best work. It has been tested on one cave so far, so always check
  what it removed (it saves those points in a separate file). It does not remove noise that touches the walls or floor.

## Make your own cave levels

**Cave Level Creator** is a separate, optional Windows program for people who make caves. You don't need it to play.
Give it a laser scan, and it builds the cave. Then you fly through it, choose where players start, put tags on things
worth seeing, and save one `.cave` file to share, with a password if you like.

![Setting the start and placing tags in Cave Level Creator](docs/images/level-creator.jpg)

- **Get it:** [Cave Level Creator v0.1.0-beta](https://github.com/triodit/Cave-Explorer/releases/tag/level-creator-v0.1.0-beta).
  Unzip it and run `CaveLevelCreator.exe`. Nothing else to install.
- **How to use it:** the [step-by-step guide](docs/level-creator.md), with build times and what it can't do yet.
- Players need Cave Explorer 0.6.0 or newer to see tags. Older versions open the same files without them.

Prefer the command line? The same tools are in [`pipeline/`](pipeline/README.md).

## Beta caves and credits

These caves come from scans their authors published under open licences. Thank you!

| Cave | Scan by | Licence | Source |
|---|---|---|---|
| Creux des Élaphes (France) | EDYTEM / USMB / CNRS (S. Jaillet), via LIRIS | [Etalab Open Licence 2.0](https://www.etalab.gouv.fr/licence-ouverte-open-licence/) | [LIRIS dataset](https://dataset-dl.liris.cnrs.fr/elaphes-cave/) |
| Indian Cave (Utah, USA) | Hutchings Museum Institute | [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) | [Zenodo](https://doi.org/10.5281/zenodo.10286743) |
| Joint Mitnor Cave (Devon, UK) | D. McFarlane, G. van Rentergem, J. Lundberg | [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) | [Dryad](https://doi.org/10.5061/dryad.1jwstqjt7) |
| Megalo Kovoulu (Greece) | Bahadır Seçen, Jacek Szczygieł | [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) | [Zenodo](https://doi.org/10.5281/zenodo.24396546) |
| Mescla Cave passage | Jacek Szczygieł | [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) | [Zenodo](https://doi.org/10.5281/zenodo.15077190) |
| Peristerionas (Greece) | Bahadır Seçen, Jacek Szczygieł | [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) | [Zenodo](https://doi.org/10.5281/zenodo.24396546) |
| Qesem Cave (Israel) | T. Uthmeier, A. Gopher, R. Barkai, D. Hoffmeister | [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) | [Zenodo](https://doi.org/10.5281/zenodo.7795959) |

The game versions were made by thinning, meshing and simplifying the original scans. Each cave's
credits and licence are also on its menu card and in `CREDITS.txt` inside its `.cave` file.

## Controls

| Key | What it does |
|---|---|
| Mouse | Look around |
| W A S D | Move forward, left, back, right |
| Space | Up |
| Ctrl or C | Down |
| Shift | Faster |
| Mouse wheel | Change speed |
| Q / E | Roll (Starfighter mode) |
| F | Switch lighting (Flashlight / Lit) |
| G | Switch flight mode (Upright / Starfighter) |
| M | Map: plan, cross-sections, side views, save a map sheet |
| X | Add a cross-section where you are, square to where you look |
| P | Pin what you look at (pit, water, or your own note) |
| N | Minimap: bigger, hidden, back to small |
| Shift + N | Clear the minimap's trail of where you've been (also in the pause menu) |
| B | Leave a numbered mark where you are (Shift+B takes the nearest one away) |
| K | Compass on / off (also in the pause menu) |
| L | Level gauge (pitch, roll) on / off for the flight mode you're in; starts on only in Starfighter (also in the pause menu) |
| H | Hide the on-screen display |
| F1 | List of all controls, and the scan's full credit |
| Esc | Pause menu (rock texture, compass and level gauge settings, back to the cave list, quit) |

## Licence

- **Code** (game and pipeline): [MIT](LICENSE). Use it, change it, make a better version.
- **Cave data is not covered by the MIT licence.** Each cave keeps the licence of its scan:
  see the table above, the menu card and `CREDITS.txt` in each `.cave` file.
  Private caves made for caving groups are never published here.

## For developers

- `pipeline/`: Python (PDAL, Open3D) that turns a raw scan into a game cave: clean, mesh in chunks,
  3 detail levels, colour, thumbnail. `package_cave.py` makes `.cave` files (optionally
  password protected) and `make_catalog.py` writes the cave list the game downloads.
  See [pipeline/README.md](pipeline/README.md).
- CaveLedger sign-in: `game/scripts/cave_ledger.gd`, the interface in [docs/caveledger-api.md](docs/caveledger-api.md),
  and a stand-in server for tests in `tools/caveledger-mock/`.
- `creator/`: Cave Level Creator, a separate program for people who make caves: import a scan, set the start,
  place tags, export a `.cave`. It is not part of the game. See [creator/README.md](creator/README.md).
- `tools/cave-denoise/`: the scan cleaning tool (Python with laspy, NumPy and SciPy). `build.ps1` makes the Windows zip.
- `game/`: Godot 4.8 project (Mobile renderer, Vulkan). Open `game/project.godot` in Godot 4.8.
  The public cave list is `catalog/catalog-v2.json` (streamed tile packs, release `caves-v2`;
  `catalog/catalog.json` stays for v0.1); more lists can be added in the
  `cave_explorer/catalog_urls` setting. Private group catalogs are a planned feature.
- Scan data, cave packs and builds are never committed (see `.gitignore`).
