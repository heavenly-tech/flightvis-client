# Site launcher icon provenance

| File in this repo | Upstream (`heavenly-tech/flight_vis`) | Notes |
|-------------------|---------------------------------------|--------|
| `site-icon.svg` | `assets/brand/flightvis-logo-small.svg` (published as `public/favicon.svg`) | Full favicon / PWA artwork |
| `site-icon-maskable.svg` | `assets/brand/flightvis-logo-maskable.svg` | Upstream 82% copy. Android does not use this scale: `tool/generate_launcher_icons.py` fits the full site icon into the 66/108 dp safe zone |
| `site-icon-silhouette.svg` | Derived from the paper-airplane path in the logo | Monochrome layer only, referenced from `mipmap-anydpi-v33` |
| `site-icon-notification.svg` | Same glider silhouette | Status-bar notification |

Upstream commit when copied: `f53d36b7640dcaf1cf6b0d24d6ec5d77ba4f8008`

Adaptive background colour: `#152B52` from `public/site.webmanifest` (`theme_color` / `background_color`).