# Cave Level Creator: the guide

Cave Level Creator turns a laser scan of a cave into a level for Cave Explorer. It is a separate, optional program for
people who make caves. If you only want to look at caves, you need [Cave Explorer](../README.md), not this.

**Download:** [Cave Level Creator v0.1.0-beta](https://github.com/triodit/Cave-Explorer/releases/tag/level-creator-v0.1.0-beta)

## Before you start

- Windows 10 or 11, 64-bit, with a dedicated graphics card. 16 GB of memory or more is best.
- About 1.1 GB of disk space for the program, plus room for your caves.
- A scan in metres: `.las` or `.laz` works best. It also reads `.e57`, `.ply`, `.glb`, `.stl` and text files with points
  (`.xyz`, `.txt`, `.csv`, `.pts`).
- Permission from whoever made the scan, if you want to share the cave.

## Step by step

1. **Unzip** the download and run `CaveLevelCreator.exe`. Keep the `converter` folder next to it. Windows may warn about an
   unknown publisher, because the program is not signed: choose **More info**, then **Run anyway**.
2. **New cave from a scan...** Pick the scan or drag it onto the window. Fill in the name, who made the scan, and its licence.

   ![The import screen](images/level-creator-import.jpg)

3. **Build the cave.** You can keep using the PC meanwhile. You can also stop, and carry on later.
4. **Fly through it.** Click in the cave to fly, and press Esc to get the mouse back.
5. **Set the start.** Fly to where players should begin, look the way they should look first, and press **Y**. Press **U**
   to go there and check. Don't start right up against a wall: the flashlight makes it look white.
6. **Place tags.** Put the cross on something worth seeing, press **T** and type its name. In the panel you can rename,
   move or delete tags.
7. **Export .cave file...** That one file is what you share. A password is optional. If you forget it, it can't be recovered,
   but you can export again from your own copy.

Players open the file in Cave Explorer with **Open cave file...**. They need **Cave Explorer 0.6.0 or newer to see tags**.
Older versions open the same file without them.

To change a cave later, choose **Open a finished cave...**. You can change the start, tags and details without building again.

## Keys

| Key | What it does |
|---|---|
| W A S D, Space, C | Fly, up, down |
| Shift, mouse wheel | Faster, change speed |
| Y | Players start here, looking the way you look now |
| U | Go to the start |
| T | Tag what you look at |
| Ctrl + Z | Undo |
| F | Flashlight or whole cave lit |
| M | Map |
| Esc | Get the mouse back, to use the panel |
| F1 | All controls |

## How long, and how big?

Measured on an 8-core PC with 32 GB of memory:

| Points in the scan | Build time | Memory | `.cave` file |
|---|---|---|---|
| 0.1 million | under a minute | 0.7 GB | 1.6 MB |
| 2.9 million | about 7 minutes | 4.3 GB | 32 MB |
| 20 million | about 24 minutes | 7.9 GB | about 52 MB |

The program warns you when a scan is probably too big for your PC. If it is, thin the scan out first, for example in CloudCompare.

## Your privacy

Everything happens on your PC; nothing is uploaded. An exported `.cave` holds the 3D cave and the details you typed in. It
doesn't hold the scan, file or folder names, or map coordinates. A password keeps casual viewers out, but anyone who
has it could copy the cave.

## What to know about this beta

- It has only been tested on a few scans, and mostly on one PC.
- Scans well above 20 million points have not been tested.
- It checks `.laz` files for damage before building. It can't do that for the other formats, so damage inside
  them may give a cave with wrong or missing parts.
- `.obj` files and `.gltf` files are not supported. Export those as `.glb`, `.ply` or `.las`.
- Text and layout on small or very wide screens have not been checked.

Something not working? Open an [issue](https://github.com/triodit/Cave-Explorer/issues).

The cave in the pictures is Qesem Cave, scanned by T. Uthmeier, A. Gopher, R. Barkai and D. Hoffmeister
([CC BY 4.0](https://creativecommons.org/licenses/by/4.0/), [source](https://doi.org/10.5281/zenodo.7795959)). The import
screen shows the Mescla Cave passage by Jacek Szczygieł
([CC BY 4.0](https://creativecommons.org/licenses/by/4.0/), [source](https://doi.org/10.5281/zenodo.15077190)).
