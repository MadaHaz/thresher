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
