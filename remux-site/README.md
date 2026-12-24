# Remux site

The website for Remux, served at `getremux.app`. Plain HTML, CSS and JavaScript, with no build step.

## Files

- `index.html` is the homepage.
- `demo.html` serves the 36-second Dawn recording at `/demo`. Its player, poster, background and link preview live in `assets/demo/`.
- `styles.css`: shared styles and homepage rules, in page order: fonts, colour tokens, base, top line, buttons and keys, opening, features,
  install, footer, viewer, scan panel.
- `script.js`: section keys, the opening recording, the full-size viewer and the scan panel.
- `assets/fonts/` holds Inter and JetBrains Mono with Latin and Latin Extended coverage and their OFL licences.
  Both fonts are served locally.
- `assets/testflight.svg` holds the QR pattern shared by the install section and scan panel.
- `assets/shots/`: the screens, each at 600, 900 and 1206 pixels wide, and the opening recording as AV1 and H.264
  with its poster.
- `assets/frame/`: the iPhone frame around the opening recording, and the mask that cuts the screen to its corners.
- `assets/favicon.svg`, `assets/favicon-32.png`: the browser tab icon, a simpler drawing of the app icon made for
  16 pixels.
- `assets/remux-app-icon-76.png`, `-152.png`, `-228.png`: the app icon as iOS draws it, rendered at each size.
- `apple-touch-icon.png`, `og.png`: the Home Screen icon and the link preview image. They stay at the site's root
  because other sites keep their addresses.
- `favicon.ico`: the tab icon at 16, 32 and 48 pixels, for anything that asks for `/favicon.ico` without reading
  the page, such as a tab that shows one of the site's images on its own.

## Design

- The main content and footer share a maximum width of 1120 pixels. Features sit on two columns from 761 pixels up and on one below.
- Inter sets headings, body text and action buttons. JetBrains Mono sets navigation, keys, technical labels,
  code and the footer.
- Each feature shows a part of a real screen at phone width. A click or tap opens the whole screen.
- The main buttons use the foreground colour of each theme. The green cursor marks the Remux wordmark.
- Both themes follow the system setting.
- Layout changes at window widths 374, 520, 559, 760, 860, 900, 1000 and 1024, and for windows shorter than 480.

## Behaviour

- The section keys scroll to a section and mark it current; pressing a key's digit does the same.
- The opening recording plays while it is on screen, never on its own with Reduce Motion, and can be paused. A click
  on the phone plays or pauses it in place; its enlarge button opens it full size from the same moment.
- A screen opens full size at the largest width its image offers.
- On a computer, the install section shows a QR code. The TestFlight and Join the beta buttons open a
  panel with the same code. Touch screens follow the TestFlight link directly.
- The footer links to the privacy policy and the top of the page.

## Changing it

- When `styles.css` or `script.js` changes, raise its `?v=` number in `index.html`, so returning visitors get the new
  file.
- When the beta URL changes, update the TestFlight links in `index.html` and `demo.html` and regenerate `assets/testflight.svg`.
  The current QR uses high error correction (H), a 37 × 37 pattern and a four-module quiet zone on each side.
  The centre nine-by-nine area is clear for the app icon, which CSS draws behind the transparent SVG.
  Preserve the quiet zone and test both the inline code and scan panel in both themes.
- A new screen needs all three widths (`name.webp` at 600, `name-900.webp`, `name-1206.webp`) and a `srcset` listing
  them; the viewer opens the last one.

## Preview

```bash
python3 -m http.server 4175 --bind 127.0.0.1 --directory remux-site
```

Then open <http://127.0.0.1:4175/> or <http://127.0.0.1:4175/demo.html>.
