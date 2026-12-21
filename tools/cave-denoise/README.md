# cave-denoise

Removes noise from a cave scan by itself: stray long shots, the hillside and trees outside the entrance, and clumps of points floating in the air. It reads a `.laz` or `.las` file and writes a cleaned copy.

- **It only removes points.** Every point it keeps has the same coordinates, intensity, colour, GPS time and other values as before. Nothing is thinned, moved or smoothed.
- **Your original file is never changed.**
- **Big files are fine.** It works through the file in pieces, so the scan can be much bigger than your computer's memory.
- **No installation.** Windows 10 or 11, 64-bit. You don't need Python.

## What you need

1. **The scan**, as `.laz` or `.las`, in metres, with Z pointing up.
2. **The trajectory**: the path the scanner walked, as a `.laz` or `.las` file of points in walking order. It must be in the same coordinates as the scan. SLAM scanners and HDMapping can save this.

Without a trajectory the tool still runs, but it can only remove floating clumps. The two strongest filters need the path.

## How to use it

1. Unzip the whole folder, for example to `C:\cave-denoise`. Keep everything in it together.
2. Put the scan and its trajectory in one folder on your own disk. You need free space for about twice the size of the scan.
3. Click the scan, hold **Ctrl** and click the trajectory, so both are selected.
4. Drag them together onto **`Drop scan here.bat`**.
5. A black window shows the progress. When it says "Press any key", it is finished.

The first time, Windows may show "Windows protected your PC", because the program is not signed. Click **More info**, then **Run anyway**.

If the trajectory is called `TRAJECTORY_` plus the name of the scan, and is in the same folder, you can drag only the scan. The tool finds the trajectory itself.

You get three new files next to the scan:

| File | What it is |
|---|---|
| `NAME_clean.laz` | The cleaned scan |
| `NAME_clean_removed.laz` | Only the points that were removed, so you can check them |
| `NAME_clean_report.txt` | The settings, and how many points each filter removed |

If you run it again, the new files get a number (`NAME_clean_2.laz`). Nothing is overwritten.

## Check the result

Do this every time. The tool can be wrong.

1. Open `NAME_clean.laz` and `NAME_clean_removed.laz` in CloudCompare.
2. Give the removed points a strong colour: select that cloud, then **Edit > Colors > Set unique**.
3. Look along the whole cave. The removed points should be hillside, trees and bits in the air. If you see a wall, a ceiling or a side passage in them, change a setting (see "Change the settings") and run it again.

To see which filter removed a point, select the removed cloud and choose **User Data** as its active scalar field: 1 = reach, 2 = surface, 3 = islands, 4 = specks. Only the removed file is marked this way. In the cleaned scan, User Data is untouched.

## What each filter does

**1. Reach** removes points more than 25 m from the walked path. These are usually stray long shots. If your cave has chambers where the wall or ceiling is more than 25 m from the path, use a larger number, or you will lose them.

**2. Surface** finds the parts of the walk that were outdoors. At each metre of the path it looks upward in 64 directions. If fewer than 35% of them hit rock, that spot counts as outdoors. Points that belong to outdoor spots are removed, except within 12 m of each entrance, so the entrance itself stays. A very high chamber can look like open sky. The tool warns you when more than a quarter of the path looks outdoors.

**3. Islands** divides the space into cubes of 0.5 m and removes groups of cubes that don't touch the main cave. A separate group is kept if it holds at least 0.5% of all points. A side passage that was scanned but is not connected to the rest can be lost here if it is small.

**4. Specks** is **off** unless you turn it on. It removes small clumps floating in the air inside the passage: anything up to the size you give, with an empty gap of roughly 10 cm or more around it. A good first try is `0.3` (30 cm). It can also take a few points from walls that were scanned very thinly, and the ends of thin things such as ropes.

## Change the settings

Right-click `Drop scan here.bat`, choose **Edit** (on Windows 11: **Show more options > Edit**), and add options to this line:

```
set "OPTIONS=--removed"
```

For example, to allow 40 m chambers and also remove specks up to 30 cm:

```
set "OPTIONS=--removed --reach 40 --specks 0.3"
```

| Option | Normal value | Meaning |
|---|---|---|
| `--removed` | on in the .bat | Also save the removed points |
| `--reach 25` | 25 | Furthest distance from the path, in metres |
| `--no-reach` | | Turn the reach filter off |
| `--mouth 12` | 12 | How much to keep around each entrance, in metres |
| `--sky 0.35` | 0.35 | Lower it if indoor places are taken for outdoors. Raise it if hillside is left over |
| `--no-surface` | | Turn the surface filter off, to keep everything outside |
| `--cube 0.5` | 0.5 | Cube size for islands, in metres. Larger removes less |
| `--min-island 0.5` | 0.5 | Keep a separate piece that has at least this percentage of the points |
| `--no-islands` | | Turn the islands filter off |
| `--specks 0.3` | off | Remove floating clumps up to this size, in metres |
| `--speck-gap 0.1` | 0.1 | Cube size for specks, in metres |
| `--piece 5000000` | 5000000 | Points in memory at a time. Lower it if memory runs out |
| `--force` | | Go on even if the path does not seem to fit the scan |

You can also use it from a command window. `cave-denoise.exe --help` lists everything:

```
cave-denoise\cave-denoise.exe scan.laz trajectory.laz -o cleaned.laz --removed
```

## What it does not do

- It has been tested on **one real cave** so far, a walking SLAM scan in two resolutions. Other caves may need other settings.
- It does **not** remove noise that touches the walls or floor: people standing in the passage, doubled walls, or a fuzzy layer on the rock.
- It keeps everything within 12 m of an entrance, so some bushes or trees may remain there.
- The file must be in metres with Z up.

## Doing the same by hand in CloudCompare

These steps use the same values. The menu names are from CloudCompare 2.13. CloudCompare loads the whole scan into memory, so try it on a reduced scan first. Work on a copy and save as `.laz`.

**Reach: crop by distance from the path**

1. Open the scan and the trajectory. If CloudCompare asks about a global shift, use the same shift for both.
2. Select the trajectory, then **Edit > Subsample**, method *Space*, `0.5` m. Use the small copy it makes. With the full trajectory, the next step can take very long.
3. Select the scan and the small trajectory, then **Tools > Distances > Cloud/Cloud Dist.** Set the scan as *compared* and the trajectory as *reference*. Leave **max. dist.** off and press **Compute**.
4. Select the scan, then **Edit > Scalar fields > Filter By Value**. Enter `0` to `25` and press **Export**. The new cloud is the part to keep. In our test this removed the same number of points as cave-denoise, to within 0.1%.

**Surface: cut away the outside**

There is no automatic version of this in CloudCompare. Select the scan, use **Edit > Segment** (the scissors), draw around the hillside from above and from the side, and leave about 12 m around the entrance.

**Islands: remove separate pieces**

1. **Tools > Segmentation > Label Connected Comp.**
2. Choose the octree level where the cell size shown is closest to `0.5` m.
3. For *min. points per component*, enter about 0.5% of your points (for 10 million points: 50000).
4. Press OK. Keep the big piece or pieces and delete the remainder.

**Specks: the noise filters**

These work differently from our specks filter. They look at single points, so they also thin out the edges of sparse walls. Check the result carefully.

- **Tools > Clean > SOR filter**: number of points `12`, nSigma `2.5`. These are the values our cave-building pipeline uses, but there it runs on a scan already thinned to 1 to 2 cm. A smaller nSigma removes more.
- **Tools > Clean > Noise filter**: we don't use this one, so these are only starting values: radius `0.1` m, relative error `1`, and tick *remove isolated points*.

## If something goes wrong

| Message | What to do |
|---|---|
| "Only N% of the points are within 25 m of the walked path" | The trajectory is from another scan, or was saved in other coordinates. Export both again from the same project |
| "looks cut off" | The scan was not copied completely. Copy or download it again |
| "The path jumps" | The trajectory points are not in walking order, or several walks were joined. The outdoor detection may be wrong |
| "not enough memory" | Close other programs, or add `--piece 1000000` |
| It stops right away with a missing file | Unzip the whole folder first. Don't run it from inside the zip |

## Licence and source

cave-denoise is part of [Cave Explorer](https://github.com/triodit/Cave-Explorer) and has the MIT licence: free to use, change and share. The program includes Python, NumPy, SciPy, laspy and lazrs, whose licences are in `THIRD-PARTY.txt`.

To run it from source: `pip install -r requirements.txt`, then `python cave_denoise.py scan.laz trajectory.laz`. `build.ps1` makes the Windows package.
