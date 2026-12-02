# Thresher support

Report bugs and suggest ideas for Thresher in [Issues](../../issues). Thresher records your games through OBS Studio and lets you cut clips from the recordings. The app isn't released yet. The OBS script works without it.

The app's source isn't published. Its OBS script is, in [`obs-script/`](obs-script), under the MIT license.

## Reporting a bug

Use the bug form. Issues are public, so first remove your name, folder paths and window titles from any log or screenshot. The OBS log contains all three.

Report security problems [privately](../../security/advisories/new), not in an issue.

## The OBS script

The script starts recording when a game starts, stops after it closes, and names each file after the game. Thresher will include it and keep it up to date.

To install it:

1. Put `thresher-autorecord.lua` and `thresher_core.lua` in the same folder.
2. In OBS, go to **Tools → Scripts → +** and pick `thresher-autorecord.lua`.
3. Set OBS's recording format to **Hybrid MP4**.

Don't load it twice: both copies would record.

## When Game Capture can't hook a game

Some games block OBS's Game Capture, often because of anti-cheat. When a fullscreen game stays unhooked for 15 seconds, the script points a source called **Thresher Window Capture** at it instead. If that shows nothing either, you get a notification. To fix it:

1. In OBS, check that **Thresher Window Capture** is in the scene you record and that its eye icon is on.
2. Double-click it. Set **Capture Method** to *Windows 10 (1903 and up)*, then pick the game's window from the list while the game is running.
3. If the game runs as administrator, run OBS as administrator too.
4. In the Game Capture source, keep **Use anti-cheat compatibility hook** ticked.

If the app isn't a game, add its executable to the ignored apps in Thresher's Settings, or to *Ignored executables* in the script's settings, and it won't be captured or recorded again. To turn this off completely, untick *Auto-detect fullscreen games Game Capture can't hook* in the script's settings.
