# KOSaver

A [KOReader](https://koreader.rocks/) plugin that makes the "random image"
sleep screen actually feel random — and turns it into a full wallpaper
manager: star your favorites, boost new images, run several collections on
schedules, optimize images for e-ink, and import new pictures right on the
device.

## Why

KOReader's built-in random-image screensaver reseeds its random generator with
the current time (one-second resolution) on every single pick. Quick
suspend/wake cycles and nearby timestamps produce streaks and repeats that
don't feel random at all. And it treats every image the same — there's no way
to say "I like this one, show it more."

## Features

### Weighted shuffle with a cooldown
Once an image has been shown, it won't come back until a good chunk of your
collection has had its turn (configurable "variety": 25%, 50% or 75% of the
collection), and never twice in a row. The random generator is seeded once per
KOReader run, not per pick.

### Stars
Give an image any number of stars. Each star adds to its draw weight
(weight = 1 + stars), *and* shortens its personal cooldown — so a starred
image both wins more draws and becomes eligible again sooner. Unstarred images
still appear, just less often.

The one-tap flow: you wake your Kindle, you liked the wallpaper that was just
on screen, so you open the menu and tap *"Star last sleep image"*. There's a
matching *"Hide last sleep image"* for the one you never want to see again
(undoable; no files are deleted).

### New-image boost
Images added recently are temporarily treated as having extra stars
(configurable: +1/+2/+4 stars for 7/14/30 days), so new wallpapers show up
quickly instead of waiting to win the lottery. Images that were already there
when you installed the plugin are not boosted.

### Collections
Several image folders, each with its own stars, switchable in one tap (menu,
quick panel, or a gesture). Optionally, give collections **schedules** — a
daily time window (overnight windows like 22:00–07:00 work), weekdays, months —
and KOSaver draws from every collection whose schedule matches right now
(falling back to the active collection when none matches). Night images at
night, seasonal art in winter, and so on.

### E-ink optimization
Creates a variant of an image sized exactly for your screen:

- **contrast maxing**: the black and white points are dragged out (with a
  small percentile clip), so none of the panel's limited contrast range is
  wasted;
- grayscale PNG output at the device's native resolution;
- **crop control**: fill the screen and choose which part survives the crop
  (center/top/bottom/left/right), fit with white borders, or stretch.

The original file is always kept, so you can cut as many crop variations as
you like — a group's variants are managed together, and **only one file per
image is in the shuffle at a time** (pick which under *Manage images →
Variants*). Stars and history belong to the image, not the file, so recropping
never loses a rating. Dithering is deliberately left to KOReader/the e-ink
driver at display time; pre-dithering would just get dithered twice.

*"Optimize all images in active collection"* batch-processes everything that
has no variant yet (interruptible, originals kept).

### Import new images
Point KOSaver at the folders your transfer tool drops files into (LocalSend,
browser downloads, USB transfers, …). *"Scan for new images"* lists images
that appeared since the last scan — preview each one full-screen and copy or
move it into the active collection with one tap. The new-image boost then
makes sure you actually see it soon.

### Manage images
A sortable list (by name, stars, times shown, or newest) of every image in the
active collection with its stars, variant count and shown count. **Hold an
entry for an instant full-screen preview** — no squinting at tiny thumbnails;
previews are always the real image, full screen. Tap for the detail dialog:
stars up/down, preview, hide/show, variants, optimize.

### Statistics
Total picks, distinct images shown, and a most-shown leaderboard with star
labels. Resettable without touching ratings.

### Ratings backup
Export a collection's stars and hidden-flags to a `kosaver_ratings.lua` file
in its folder (keyed by relative file name, so it travels with the images),
and import it on another device or after a reinstall.

### Quick panel
One compact dialog with the whole daily workflow: star last / hide last /
recently shown / manage / switch collection / toggle schedules. Bind
*"KOSaver quick panel"* to a gesture (Gesture manager → General) and
everything is one tap from anywhere.

> **Why not the bottom status bar?** KOReader's footer and top quick-settings
> row have a fixed, built-in item set — plugins can't add interactive widgets
> there without patching KOReader itself. The gesture-bound quick panel is the
> supported way to get one-tap access; you can also add the KOSaver actions to
> a quick menu via the Profiles plugin.

## Install

1. Grab the latest release (or clone this repo).
2. Copy the folder as `kosaver.koplugin` into KOReader's `plugins/` directory
   (on Kindle typically `koreader/plugins/kosaver.koplugin/`).
3. Restart KOReader.
4. Make sure the sleep screen uses a folder of images:
   *Settings → Screen → Sleep screen → Wallpaper → Random image from folder.*
5. Find KOSaver under *Tools (🔧) → More tools → KOSaver: sleep image rotation.*

## How the algorithm works

For each pick, every image gets a weight of `1 + stars` (plus the temporary
new-image boost). A cooldown window of `collection size × variety` recent
picks is kept; an image whose last showing falls within `window / weight`
picks ago is ineligible this round. The pick is then drawn from the eligible
images with probability proportional to weight. If nothing is eligible (tiny
or heavily-hidden collections), it falls back to a weighted draw over
everything rather than showing nothing.

That's one O(n) pass over the file list per suspend — no persistent shuffle
state to corrupt, no background work, nothing running while the device sleeps,
so battery impact is effectively zero. Image processing only ever runs when
you ask for it.

## State

Stars, hidden images, collections, schedules, watch folders, statistics and
the recent-pick history are stored in `settings/kosaver.lua` inside your
KOReader directory. Ratings are keyed by the image's path relative to its
collection folder, so they survive the folder moving.

## Tests

The algorithm modules (`picker.lua`, `variants.lua`, `levels.lua`,
`sched.lua`) are pure Lua with a 53-check test suite in `tests/run.lua`
(no KOReader needed): `lua tests/run.lua` from the repo root. CI runs it on
Lua 5.1 plus syntax checks of every file.

## AI disclosure

This plugin was written with the help of Claude (Anthropic's AI assistant),
directed and tested by a human. Review it as you would any code from the
internet before putting it on your device.

## License

AGPL-3.0, same as KOReader. See [LICENSE](LICENSE).
