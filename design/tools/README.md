# Wireframe tools

Scripts that draw the LocalDrop wireframes into a running FigCraft app.

- `fc.py` — tiny MCP client: starts `figcraft-cli mcp --attach 47801` and calls one tool.
- `wf.py` — the wireframes, described as auto-layout trees; each screen is built as one
  undo step. Rebuilding a screen deletes the frame with the same name first.

```bash
# FigCraft must be running with the control port:
"/c/Program Files/ArtCraft/FigCraft/figcraft.exe" --control 47801 --automation-write-root "D:/Repos/github/LocalDrop/design"

python wf.py list                 # screen names
python wf.py d-join browse        # rebuild some screens
python wf.py all                  # rebuild everything
python fc.py call screenshot '{"ids":[123]}'   # render to out/shot.png
python fc.py call save_file '{}'
```

## Clickable prototype

The wireframes are a clickable prototype (flows **Desktop** → `d-join`, **Phone** → `join`,
plus flows for event-driven states; open with Present or Shift+Space in FigCraft).

- In a screen function, wrap a layer with `link(node, "<screen key>")` to navigate there
  on click, or `link(node, "back")` to go back. The target is stored in the layer's
  `pluginData`.
- `wf.py` re-links the whole page after every build (`wire()`), so the frame ids that
  change on rebuild never break links. `python wf.py wire` does only that step.

**Rule: every new screen is linked into the prototype in the same change.** Add it to
`SCREENS`, give it at least one way in (a `link()` from an existing screen) and a way out
(its own nav, a back link or buttons), then build. A state that no click leads to (it
is triggered by an event, e.g. joining a new network) gets its own entry in `FLOWS`. `wire` reports links that point to
screens that don't exist yet.

## Styled screens

`styled.py` puts styled versions of wireframe screens on the page **Styled v1**. Each
screen is the wireframe layout from `wf.py`, restyled: the greys become colour variables,
the grey squares become icons, and every screen is built twice, once in mode Light and
once in Dark. The wireframes themselves are not changed.

```bash
python styled.py core                  # tokens + design system + core screens
python styled.py d-transfers send      # restyle more wireframe screens by key
python styled.py tokens                # update variables, write ../tokens.json
python styled.py wire                  # re-link the styled prototype
```

- **Colours:** set in `TOKENS`, as the variable collection “LocalDrop” with modes Light and
  Dark. The same values are exported to `design/tokens.json` for the Flutter theme.
- **Icons:** `ICONS` holds stroke paths on a 24 px grid. `pick()` chooses the icon for each
  placeholder from the names and texts around it, and the build prints any placeholder it
  can't match.
- **Prototype:** styled screens link only to styled screens of the same mode. Flows:
  *Styled · Desktop*, *Styled · Phone*, and their dark variants.

Renders go to `out/` (git-ignored). The design file itself is `../localdrop-wireframes.figcraft`.

## Device icons

`device_icons.py` draws the device icons in two parts, the device shape (phone, tablet,
laptop, desktop) and the platform logo, on the page **Device icons** (Light and Dark),
and writes the same geometry to `app/lib/ui/device_icons.g.dart`, where `DeviceIcon`
puts the two together.

```bash
python device_icons.py         # sheet + Dart file + renders in out/
python device_icons.py dart    # only the Dart file
```
