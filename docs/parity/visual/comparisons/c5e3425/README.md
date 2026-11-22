# Composer and slash acceptance

Code: `c5e3425`. The frozen `repo-feat` scene ran on the production offscreen GUI at 2×.
All 39 composer and slash assertions passed. The table lists the 22 that failed before.
Rectangles are `x, y, width, height` in logical pixels. The oracle permits 0.5 px for the
text-sized chips and horizontal menu placement. All other listed changes match exactly.

| Assertion | Before (`7ad3d3e`) | After (`c5e3425`) |
| --- | --- | --- |
| card | `268,772,580,100` | `268,790,580,96` |
| editor-inset-left | `8` | `6` |
| editor-inset-right | `8` | `6` |
| editor-inset-top | `8` | `4` |
| editor-inset-bottom | `36` | `0` |
| editor-hit | `276,780,564,20` | `274,794,568,56` |
| footer | `276,836,564,28` | `268,850,580,36` |
| attach-hit | `276,836,28,28` | `276,850,28,28` |
| card | `268,772,580,100` | `268,790,580,96` |
| editor-inset-left | `8` | `6` |
| editor-inset-right | `8` | `6` |
| editor-inset-top | `8` | `4` |
| editor-inset-bottom | `36` | `0` |
| editor-hit | `276,780,564,20` | `274,794,568,56` |
| footer | `276,836,564,28` | `268,850,580,36` |
| attach-hit | `276,836,28,28` | `276,850,28,28` |
| model-hit | `308,836,105.25,28` | `309,850,134.5,28` |
| access-hit | `688.2,836,87.80,28` | `661.5,850,110.5,28` |
| mic-hit | `780,836,28,28` | `773,850,28,28` |
| send-hit | `812,836,28,28` | `812,850,28,28` |
| popup | `268,644,457.57,128` | `281.5,707,560,86` |
| popup-inset-left | `0` | `13.5` |
| popup-inset-right | `122.43` | `6.5` |
| popup-anchor-gap | `8` | `4` |
| selected-hit | `272,648,449.57,20` | `285.5,711,552,26` |
| visible-rows | `6` | `3` |
| up-wraps-to-plan | `/grammars` | `/plan` |
| click-inserts-btw | `/` | `/btw ` |
| click-closes | `false` | `true` |
| click-returns-focus | `/x` | `/btw x` |
The `/btw` insertion ends with one space. The click did not submit. The next `x` went to the
composer. Up and Down did not move the timeline. See the [39 results](../../observations/c5e3425.txt)
and the [matched crop](side-by-side.png). The unmarked [frame](../../matched/c5e3425/frame.png),
[trace](../../matched/c5e3425/trace.txt) and [boxes](../../matched/c5e3425/boxes.json) are from
the same code revision.

## Slash entries

At reference revision `a0301b53d`, `src/gui/app_mention.odin:338–346` defines the three local
entries on line 340, in this order:

- `/compact`: `compact_desc`; compresses the older steps into one summary.
- `/btw`: `btw_desc`; opens a side question in a copy of the session.
- `/plan`: `plan_desc`; shows the project plan without sending the prompt.

Lines 347–355 append session commands and exclude private `ymir-` names. The three local
entries do not come from that list. There are no local `/settings`, `/theme` or `/grammars`
shortcuts; remote commands with those names can appear. The gear opens settings. GUI skills
use `$` (`skill_rows`, lines 360–365); the TUI keeps its slash skill rows.
