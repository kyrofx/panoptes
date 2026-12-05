# Brand

- **Brand:** KyroNET
- **App:** Panoptes. The display name on the home screen is "Panoptes".
- **Palette** (from the owner's asset pack):
  - Signature Orange `#ff4500`
  - Charcoal Slate `#1e2229`
  - Pure White `#ffffff`
- **Mark:** a ring with an inner ring, broken at the top right where an orange dot sits (an eye / a location dot). Source SVGs are in [brand/](brand/); open [brand/preview.html](brand/preview.html) to see them all.

| File | Use |
|---|---|
| `panopto_app_icon_dark.svg` | App icon: slate background, white mark, orange dot |
| `panopto_app_icon_orange.svg` | App icon: orange background, all-white mark |
| `panopto_icon_light.svg` / `_dark.svg` | The mark alone, for light and dark backgrounds |
| `panopto_icon_black.svg` | One-color mark |
| `panopto_icon_wire.svg` | Outline mark |
| `panopto_lockup_*.svg`, `panopto_stacked_*.svg` | Mark plus wordmark |

**Naming note:** the asset pack's files and wordmarks say "Panopto", but the app is **Panoptes**. Panopto is also the name of an existing lecture-capture product that Virginia Tech uses. Don't ship the lockups' text in the app until the owner confirms the name. Inside the app, text uses the system font, never the wordmark.

App icons for iOS are full-bleed squares (the system applies the corner mask), so render the icon SVGs without their `rx` rounding.
