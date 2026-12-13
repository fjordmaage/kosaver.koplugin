# KOSaver

A [KOReader](https://koreader.rocks/) plugin that makes the "random image"
sleep screen actually feel random — and lets you star your favorite images so
they show up more often.

## Why

KOReader's built-in random-image screensaver reseeds its random generator with
the current time (one-second resolution) on every single pick. Quick
suspend/wake cycles and nearby timestamps produce streaks and repeats that
don't feel random at all. And it treats every image the same — there's no way
to say "I like this one, show it more."

## What KOSaver does

- **Weighted shuffle with a cooldown.** Once an image has been shown, it won't
  come back until a good chunk of your collection has had its turn (configurable
  "variety": 25%, 50% or 75% of the collection), and never twice in a row.
  The random generator is seeded once per KOReader run, not per pick.
- **Stars.** Give an image any number of stars. Each star adds to its draw
  weight (weight = 1 + stars), *and* shortens its personal cooldown — so a
  starred image both wins more draws and becomes eligible again sooner.
  Unstarred images still appear, just less often.
- **Star the last sleep image.** The one-tap flow: you wake your Kindle, you
  liked the wallpaper that was just on screen, so you open the menu and tap
  *"Star last sleep image"*. You can also bind it to a gesture
  (Gesture manager → General → *Star last sleep image (KOSaver)*).
- **Manage images.** A list of every image in your screensaver folder with its
  stars: preview, add/remove stars, or hide an image from the rotation without
  deleting the file.

Everything else stays KOReader's own — the screensaver folder, cover mode,
messages, fallbacks. KOSaver only swaps which file the "random image" mode
picks, so turning the plugin off puts everything back to stock behavior.

## Install

1. Grab the latest release (or clone this repo).
2. Copy the folder as `kosaver.koplugin` into KOReader's `plugins/` directory
   (on Kindle typically `koreader/plugins/kosaver.koplugin/`). It should
   contain `main.lua`, `_meta.lua` and `picker.lua`.
3. Restart KOReader.
4. Make sure the sleep screen uses a folder of images:
   *Settings → Screen → Sleep screen → Wallpaper → Random image from folder.*
5. Find KOSaver under *Tools (🔧) → More tools → KOSaver: sleep image rotation.*

## How the algorithm works

For each pick, every image gets a weight of `1 + stars`. A cooldown window of
`collection size × variety` recent picks is kept; an image whose last showing
falls within `window / weight` picks ago is ineligible this round. The pick is
then drawn from the eligible images with probability proportional to weight.
If nothing is eligible (tiny or heavily-hidden collections), it falls back to
a weighted draw over everything rather than showing nothing.

That's one O(n) pass over the file list per suspend — no persistent shuffle
state to corrupt, no background work, nothing running while the device sleeps,
so battery impact is effectively zero.

## State

Stars, hidden images and the recent-pick history are stored in
`settings/kosaver.lua` inside your KOReader directory, keyed by the image's
path relative to the screensaver folder — so ratings survive moving the folder.

## Tests

The picker algorithm is a pure-Lua module with a test suite in `tests/run.lua`
(no KOReader needed): `lua tests/run.lua` from the repo root.

## AI disclosure

This plugin was written with the help of Claude (Anthropic's AI assistant),
directed and tested by a human. Review it as you would any code from the
internet before putting it on your device.

## License

AGPL-3.0, same as KOReader. See [LICENSE](LICENSE).
