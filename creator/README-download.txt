Cave Level Creator (beta)
=========================

Turns a laser scan of a cave into a level for Cave Explorer.

1. Unpack the whole download and start CaveLevelCreator.exe. Keep the "converter" folder next to it.
   Nothing else needs to be installed.
2. New cave from a scan: pick a .las or .laz file, give the cave a name, say who made the scan and
   under which licence, and press Build the cave.
   Also read: .e57, .ply, .glb, .stl and text files with points. Scans should be in metres.
3. When the build is ready you are in the cave. Click to fly, Esc to get the mouse back.
     W A S D fly    Space up    C down    Shift faster    mouse wheel: speed    F light    F1 all controls
     Y  players start here, looking the way you look now
     U  go to the start, to check it
     T  put a tag on what you look at
   Everything is saved as you go.
4. Export .cave file: one file to send to players. A password is optional.
   Players open it in Cave Explorer with "Open cave file...". They need version 0.6.0 or newer to see tags.

A finished .cave can be opened again to change its start, tags or details.

How long, and how big?
  A scan of 3 million points takes about 7 minutes and 4 to 5 GB of memory.
  The program warns when a scan is probably too big for your PC.
  Your projects are kept in the folder "Cave Level Creator" in your user folder.

Windows may warn about an unknown publisher, because the program is not signed: More info, then Run anyway.

Guide: https://github.com/triodit/Cave-Explorer/blob/main/docs/level-creator.md
Licences: LICENSE.txt, GODOT-LICENCES.txt, and converter\licences for the parts the converter is made of.
