---
name: lw-spec-mockup
description: Use when a spec or a plan needs a picture of a screen, a state, a dialog, a console page or a flow, when the user asks "where is the design", "draw it" or "show every state", and before you commit or change a board in the assets folder of a spec folder. Draws generated SVG boards with one library. Not for the spec text, which is lw-spec-write.
---

# Spec mockups

This skill says how to draw. `lw-spec-write` says where the spec goes and how the page renders.

## Product facts

The adapter folder comes from the config. Read it first:

```bash
ah config get harness.adapterDir
```

Then read `<adapterDir>/spec-mockup/`. The project owns it. It names:

| Fact | Example |
|---|---|
| The token files of each app, in order | `apps/console/src/styles/tokens.css` |
| The selectors of the light and the dark values | `:root`, `.dark` |
| The icon source: a lucide folder, a folder of `.svg` files or a JSON file of paths | `node_modules/lucide-react/dist/esm/icons` |
| The token name of each role of `ROLES` that differs | `accent` is `color-accent-default` |
| The navigation of each app with a sidebar, and where it comes from | the route table of the console |
| The source of real copy | the `i18n` catalogue of the app |
| How to capture Today | the command that takes a screenshot of the shipped screen |
| Reference pictures, each with its verdict | `references/`: accepted, or refused and why |

When the adapter is missing, ask the user for the token file before you draw. Never invent a
colour. Read each reference picture and its verdict before you draw: a refused one shows a
mistake made before.

A prose description of a screen is not a design, and flat grey boxes are a wireframe. The user
asked for a picture of the product as it will look, with its tokens, its copy and its art.

## The format

Generated SVG, drawn with one library: [boards.py](boards.py) beside this file. Each spec has
one script in the assets folder of its spec folder, `<spec folder>/assets/<date>-<topic>-boards.py`.
It imports the library and writes into `<spec folder>/assets/<date>-<topic>/`. The spec folders
come from `ah config get specs.dirs`, for example `docs/specs`. Never edit a generated SVG by
hand: change the script and run it again. When the library lacks a piece, add it to the project
board library, so the next spec has it too.

A spec folder can sit in a nested repository, such as `private/specs`. Its boards then live in
that repository, and you commit them there.

### The project board library

The config key `specs.mockupLibrary` names one folder of project Python modules, relative to the
repository root. Read it first:

```bash
ah config get specs.mockupLibrary
```

The import of `boards` puts that folder at the end of the import path. A script then imports a
project module by its name, after the line that imports `boards`:

```python
from boards import Board, tokens
from console_pieces import order_table  # <mockupLibrary>/console_pieces.py
```

When the key is empty, set it in `.agents/harness.toml` before you write the first project
piece, for example `mockupLibrary = "docs/specs/boardlib"`. Keep the folder outside `assets/`.
A project module never replaces `boards` or a standard module, so give it a name of its own. A
value that is no folder stops each board script with an error that names the key.

[example.py](example.py) is a worked board: a page on desktop and on a phone, with pins and a
legend. Run it to see the shape:

```sh
python3 .claude/skills/lw-spec-mockup/example.py <scratchpad>/mock --render
```

A spec script starts like this:

```python
import sys
from pathlib import Path

SKILL = ".claude/skills/lw-spec-mockup"
ROOT = next(p for p in Path(__file__).absolute().parents if (p / SKILL).is_dir())
sys.path.insert(0, str(ROOT / SKILL))
from boards import GUTTER, Board, render, tokens

t = tokens("apps/console/src/styles/tokens.css", "light")
b = Board(1440 + 2 * GUTTER, 1200, icons="node_modules/lucide-react/dist/esm/icons")
b.title("Dashboard: the empty state")
f = b.sidebar_app(
    GUTTER,
    160,
    t["bg"],
    t["sidebar"],
    t["ink"],
    t["muted"],
    t["active"],
    ["Dashboard"],
    "Dashboard",
    "Console",
)
b.pin(f.x + f.left + 24, f.top + 30, 1)
b.legend(
    GUTTER, 1100, [(1, "The empty state", "No widget until the product names one.", "R1")], 1440
)
b.save("<spec folder>/assets/<date>-<topic>/desktop-empty.svg")
```

| Call | Draws |
|---|---|
| `tokens(files, theme, base=, dark=, sets=, overlay=)` | The resolved `--*` values of the token files. `t["accent"]`. A missing token raises. `theme` is `light`, `dark` or a set that `sets` names with its selectors: `sets={"contrast": (".contrast",)}`. `overlay` is a proposed restyle |
| `phone(x, y, bg, ink, surface, url)`, `desktop(x, y, bg, url)` | A phone (`web` or `app`), a browser window |
| `sidebar_app(x, y, ...)` | An app with a left sidebar, such as a console. Copy `nav` from the app's route table |
| `screenshot(path, x, y)`, `crop(path, ...)` | A real capture of the shipped screen, or a region of it, for the `Today` column. `link=True` links the capture (see below) |
| `icon(name, x, y, size, color)` | A glyph of the board's `icons` source: lucide, `.svg` files or JSON paths. `ICON_LOADERS` takes a project loader |
| `node_module(rel)` | A path under `node_modules`, from the main checkout when the worktree has none |
| `console_phone(x, y, bg, ink, bar, page, url)` | A console in a phone browser, with its top bar |
| `button`, `field`, `toggle`, `toast`, `spinner`, `scrim`, `dialog` | The base pieces. Each takes the tokens `t` and draws from the roles of `ROLES`. `Board(roles={...})` maps a role to the project's token name |
| `tabbar(x, y, w, tabs, active, t)`, `link(x, y, label, t)` | A row of tabs with one active, which gives the y under it, and an underlined text link in the accent |
| `gradient(stops, x2, y2, radial, x1=, y1=)` | A gradient fill from the start `x1`, `y1` (the top left corner, `0, 0`) to the end `x2`, `y2`. `x1=1, y1=1, x2=0, y2=0` starts at the bottom right corner. A radial fill ignores the four. Gives `url(#id)` for a `fill` |
| `clip(x, y, w, h, r)`, `clip_end()` | Paint only inside a box, such as a list under a header |
| `text(..., max_w=)`, `wrap`, `ellipsis` | Text that ends in `...` past its width, and lines wrapped to a width |
| `image(path, ..., link=, align=)`, `embed_font(family, path)` | Real art and a brand face from the repository. The art goes into the SVG in base64, or as a link with `link=True` (see below). `align="top"` keeps the top of a cropped picture (`center` is the default, and `fit="meet"` ignores it). The font file (`.woff2`, `.woff`, `.ttf` or `.otf`) goes into the SVG as an `@font-face`, so text renders the same on each machine. Pass the family it gives as `font=` |
| `blurred(path, x, y, w, h, blur, scale=1.0, link=)` | A picture blurred in a box, such as the backdrop behind a sheet. `blur` is the `stdDeviation` of the Gaussian blur in board pixels. `scale` grows the picture about the box centre, and the box clips it. Each `blur` value gets one filter |
| `pin`, `legend`, `caption`, `column_head`, `row_label`, `title` | The notes. A legend note longer than two lines raises |
| `render(svg, png, w, h)` | The headless Chrome screenshot for the check below |

### A picture in base64 or as a link

`image`, `screenshot` and `crop` write the picture into the SVG in base64. The SVG then
needs no other file, and it grows by about 1.3 times the size of each picture. Git stores
that SVG again on each change. For a board with many pictures or large ones, pass
`link=True`:

```python
b.image("<spec folder>/assets/<date>-<topic>/poster.png", x, y, 240, 320, link=True)
b.save("<spec folder>/assets/<date>-<topic>/phone-home.svg")  # href="poster.png"
```

- The SVG holds the path from its own folder to the picture, with `/` and percent escapes.
  `save` writes the path, so the board can move to another folder in the script.
  `svg()` of such a board needs `folder=`.
- Keep a linked picture under `assets/` of the spec folder and commit it. The spec page
  inlines only a file under `assets/`, and `ah spec render` warns about each other link.
- A picture that does not exist raises `FileNotFoundError`. A picture outside the
  repository and its spec folders raises `ValueError`, and so does a path that `node_module`
  finds in the main checkout. Embed such a picture. A spec folder that a worktree reaches
  through a link counts as a spec folder.
- `render` shows a linked picture, because Chrome opens the SVG file and loads the path
  beside it. An SVG that a page shows through `<img>` loads no linked file: only the spec
  page, which inlines it, shows the picture there.

`image`, `crop` and `blurred` also take the picture as bytes, such as a capture that the script
makes. The signature of the bytes gives the type: PNG, JPEG, WebP, GIF or SVG. Other bytes raise
`ValueError` with the first bytes in hex. `crop` reads PNG only. Without `link`, the bytes go
into the SVG in base64. With `link=True`, `save` writes the bytes once to `<sha256>.<ext>` in the
folder of the SVG and links that file. Two calls with the same bytes share one file.

```python
b.image(capture_bytes, x, y, 390, 844, link=True, align="top")
b.save("<spec folder>/assets/<date>-<topic>/phone-home.svg")  # href="<sha256>.png"
```

### Fidelity

- **Colours are tokens**, through `tokens()`. A hex value in a spec script is wrong, except for
  art that the token file does not hold.
- **Copy is real.** Use the string of the app's catalogue when it exists. A new string is short:
  a label, a value, an empty state, an error or a one-line hint.
- **Data is realistic.** Use plausible values, and a long one where one can occur.

### Canvas

| Surface | Frame |
|---|---|
| Phone | 390 x 844, 48 px gutters |
| Desktop | 1440 x 900 |
| Board | as wide as its frames, as high as its rows need |

### What a spec draws

1. **Today, then target.** "Today" is a real screenshot of the shipped screen (`today-*.png`).
   "Target" is the SVG. Put them side by side in a Markdown table. When a design file exists,
   add a "Reference" column with its export, `figma-<frame>.png`.
2. **One row per state** that applies: default, empty, loading, error, long text, the smallest
   and the largest content. A flow draws one frame per step.
3. **A removal** draws Today with a pin on what goes, and the legend says what goes.
4. **Pins and a legend.** A numbered pin on each element that changes. Under the frame, a
   numbered legend: a bold head, two lines at most, and the spec ID it serves.
5. **A component list** in the spec beside the boards: each element, the component it reuses,
   and each new component with its reason.

### Names

```
<spec folder>/assets/<YYYY-MM-DD>-<topic>-boards.py
<spec folder>/assets/<YYYY-MM-DD>-<topic>/<surface>-<state>.svg
<spec folder>/assets/<YYYY-MM-DD>-<topic>/today-<surface>-<state>.png
```

The spec names the basename of every file it holds in `assets/`. `ah spec check` fails on an
asset that no document names.

## Look at every board before you commit it

A defect of a board is invisible in its source and clear in the picture. Render each board and
read the PNG with the Read tool. Write the PNG to the scratchpad, not to `docs/`.

- [ ] No text runs past its frame, and no pin covers a value.
- [ ] Each string in the drawn UI is a label, a value, an empty state, an error or a hint.
- [ ] No placeholder art, and no colour picked by eye.
- [ ] Each state and surface that the spec touches has its frame.
- [ ] Today and target sit side by side.

`render` needs `google-chrome` or `chromium` on `PATH`.

## After the build

The build must match the approved board. Capture the built screen and put it beside the board.
A difference is a defect of the build, not a reason to draw the board again.
