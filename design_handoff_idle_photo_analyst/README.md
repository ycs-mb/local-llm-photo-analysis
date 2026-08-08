# Handoff: Idle Photo Analyst Dashboard

## Overview
A local Mac mini web dashboard for "Idle Photo Analyst," a background tool that analyzes photos in a folder while the machine is idle, scoring and describing each one. Three views: Dashboard (real-time monitoring), Gallery (read-only culling grid), and Photo Detail (single-photo breakdown).

## About the Design Files
The file in this bundle (`Idle Photo Analyst.dc.html`) is a **design reference built in HTML** — a static-data prototype showing intended look, layout, and interaction, not production code to copy directly. It has no real backend: all data (activity log, gallery photos, EXIF, scores) is hardcoded sample data, and view-switching/filtering is client-side only. The task is to **recreate this design in the target codebase's actual environment** (React, SwiftUI, Electron, whatever the Mac mini app is actually built in) using that environment's existing patterns — or, if no frontend exists yet, to pick the most suitable framework and implement it there, wiring it to the real analysis backend.

## Fidelity
**High-fidelity.** Colors, typography, spacing, and layout are final. Recreate pixel-perfectly using the codebase's existing libraries/patterns; only the data-wiring and backend integration are new work.

## Screens / Views

### 1. Dashboard (default view)
**Purpose:** At-a-glance real-time status of the background analysis process.
**Layout:** Content area padded 32px, flex column, gap 20px, max-width 1200px, inside the persistent sidebar+content shell.
- **Status banner**: full-width bar, flex row, `justify-content: space-between`, background `#16191E`, `1px solid #262B33` border, `border-radius: 8px`, padding `14px 18px`. Left side: small activity-pulse icon (muted), 8×8px colored status dot, status label text (14px, weight 500, `#E7E9EC`). Right side: folder path in mono font, 12px, `#9BA1AC`, truncated with `text-overflow: ellipsis`, full path in a `title` tooltip attribute.
  - Three states: **Idle & running** (dot `#4FD1C5`, 2s opacity pulse 1↔0.35 ease-in-out infinite, respects `prefers-reduced-motion`), **Paused (user active)** (dot `#F5A623`, no pulse), **Waiting for idle** (dot `#656B76`, no pulse).
- **Progress block**: label row (`142 / 380 photos analyzed` left, 13px `#9BA1AC`; percentage right, mono 12px `#656B76`, tabular numerals) above an 8px-tall track (`#0D0F12` bg, `1px solid #262B33`, `border-radius: 999px`) with a `#4FD1C5` fill, width = percentage, `transition: width 300ms ease-out`.
- **Stat tiles row**: CSS grid, 4 equal columns, 16px gap. Each tile: `#16191E` bg, `1px solid #262B33`, `border-radius: 8px`, padding 16px, flex column gap 10px. Top row: label (12px, `#9BA1AC`) + small outline icon (16px, muted or semantic color). Below: large tabular-numeral value (mono font, 28px, weight 600).
  - Total Photos — layers icon, muted `#656B76`, value `#E7E9EC`.
  - Keepers (score ≥ 4) — check-circle icon and value in `#34D399`.
  - Flagged for Review — triangle-alert icon and value in `#F5A623`.
  - Average Score — star icon and value in `#4FD1C5`.
- **Activity log panel**: `#16191E` bg, `1px solid #262B33`, `border-radius: 8px`, padding 16px. Header row: "Activity Log" (13px, weight 600) + "Newest first" (11px, `#656B76`). Body: scrollable list (`max-height: 520px`, `overflow-y: auto`), newest entry first. Each row: mono font, 12.5px, flex row gap 14px, `1px solid #1E222A` bottom divider — timestamp (`#656B76`, fixed width), filename (`#E7E9EC`, fixed width, ellipsis), result text (`#9BA1AC`, e.g. `→ 4/5, Landscape` or `→ 1/5, overexposed`).

### 2. Gallery
**Purpose:** Read-only browsing/culling of analyzed photos.
**Layout:** Content padded 32px, flex column gap 20px.
- **Filter/sort bar**: `position: sticky; top: 0`, background matches page bg, `border-bottom: 1px solid #262B33`, padding-bottom 16px, flex row gap 12px, wraps on narrow widths.
  - Sort `<select>` (Score / Date), Category `<select>` (All / Landscape / Architecture / People / Food / Wildlife / Urban) — both `#16191E` bg, `1px solid #262B33` border, `#E7E9EC` text, 13px, padding 7px 10px, `border-radius: 6px`.
  - "Flagged only" toggle button — flag icon + label; inactive: `#16191E` bg, `#262B33` border, `#9BA1AC` text; active: `rgba(79,209,197,0.12)` bg, `#4FD1C5` border and text.
- **Grid**: CSS grid, `repeat(auto-fill, minmax(220px, 1fr))`, 16px gap.
- **Card**: `#16191E` bg, `1px solid #262B33` border, `border-radius: 8px`, `overflow: hidden`, `cursor: pointer`; hover → bg `#1E222A` (150ms ease-out). Click opens the Detail view for that photo.
  - Thumbnail area: `aspect-ratio: 4/3`, bg `#1E222A`, centered placeholder photo icon (muted). Score badge, top-left absolute: `#4FD1C5` bg, dark teal text (`#03312e`), mono font, 12px bold, padding 2px 7px, `border-radius: 4px`, numeral 1–5.
  - Flag icons, top-right absolute, 20×20px dark chips (`#0D0F12` bg, `border-radius: 4px`), one per active technical issue (overexposed = sun icon, blurry = wavy-lines icon, noisy = dot-grid icon), all stroked/filled `#F0654F`, each with a `title` tooltip (no color-only meaning).
  - Footer row below thumbnail, padding 10px, flex row `justify-content: space-between`: category tag (muted pill, `#1E222A` bg, `#9BA1AC` text, 11px, `border-radius: 999px`) and filename (mono, 11px, `#656B76`).
- No delete/export actions — browsing and filtering only.

### 3. Photo Detail (opened from a gallery card)
**Purpose:** Full breakdown of a single photo's analysis.
**Layout:** Content padded 32px, flex column gap 20px.
- **Back affordance**: top of panel, ghost button, back-arrow icon + "Back to Gallery" text, `#9BA1AC` → `#E7E9EC` on hover, no border/background.
- **Two-column row**, gap 32px:
  - **Left** (`flex: 1.6`): large image container, `#000` bg, `border-radius: 8px`, `min-height: 520px`, centered placeholder photo icon (represents the letterboxed image — swap for the real photo with `object-fit: contain` on a black background).
  - **Right rail** (`flex: none`, `width: 340px`):
    - Header: filename (15px, weight 600, `#E7E9EC`), then score badge (same style as gallery) + category tag, 8px gap, 8px margin-top.
    - **EXIF** section: label "EXIF" (11px, weight 600, uppercase, `#9BA1AC`, letter-spacing .04em). Rows (mono, 12.5px) for Camera, Lens, ISO, Aperture, Shutter, Focal Length, Date — each a flex row `justify-content: space-between`, label `#656B76`, value `#E7E9EC`, `1px solid #1E222A` bottom divider (last row no divider).
    - **Score Breakdown** section: same label style, "Score Breakdown". Seven rows, one per metric (Sharpness, Exposure, Noise, Composition, Framing, Lighting, Subject Interest): fixed-width label (110px, 12px, `#9BA1AC`) + track (flex:1, 6px tall, `#1E222A` bg, `border-radius: 999px`) with `#4FD1C5` fill proportional to score/5, + right-aligned numeral (mono, 12px, `#E7E9EC`).
    - **Critique** section: same label style, "Critique". One paragraph, 13px, `line-height: 1.65`, `#9BA1AC`.

## Persistent Shell (all views)
Flex row, full height. **Sidebar**: fixed width (220px labeled / 72px icon-only — see Interactions), `#16191E` bg, `1px solid #262B33` right border, `position: sticky; top: 0`, padding 24px 14px, flex column gap 28px.
- Brand mark: 20px circular "lens" icon (`#4FD1C5` stroke) + "Idle Photo Analyst" wordmark (14.5px, weight 600) — wordmark hidden in icon-only mode.
- Nav: Dashboard and Gallery buttons, each a full-width flex row (icon 18px + label 13.5px weight 500), `border-radius: 6px`. Active state (or Detail view, which counts as Gallery-active): bg `#1E222A`, icon/text `#4FD1C5`. Inactive: transparent bg, `#9BA1AC` text; hover → bg `#1E222A`.
- **Content panel**: `flex: 1`, `height: 100vh`, `overflow-y: auto`.

## Interactions & Behavior
- Sidebar nav click → switches view (Dashboard / Gallery). Detail is reached only by clicking a gallery card, and its back button returns to Gallery.
- Gallery sort/category selects and the flagged-only toggle filter/sort the grid client-side, instantly, no transition.
- Card hover: background lightens `#16191E` → `#1E222A`, 150ms ease-out, `cursor: pointer`.
- Status dot pulse: `opacity 1 → 0.35 → 1` over 2s, ease-in-out, infinite, only in the "Idle & running" state; disabled entirely under `prefers-reduced-motion: reduce`.
- Progress bar fill transitions `width` 300ms ease-out when the analyzed count changes (wire to real progress in the target app).
- Focus rings: `2px solid #4FD1C5`, `2px` offset, on all interactive elements via `:focus-visible`.
- No horizontal scroll at 1024–1440px; sidebar and content panel each scroll independently.

## State Management
- `view`: `'dashboard' | 'gallery' | 'detail'`.
- `selectedPhotoId`: id of the photo shown in Detail.
- `sortBy`: `'score' | 'date'` (gallery).
- `category`: one of the 6 categories or `'All'` (gallery filter).
- `flaggedOnly`: boolean (gallery filter).
- Real app additionally needs: live progress count (analyzed/total), live activity-log stream (append-only, newest first), the three system states (idle/paused/waiting) driven by actual machine-idle detection, and the real photo library (thumbnails, EXIF, scores, flags, critique) from the analysis backend instead of the sample array in the prototype.

## Design Tokens

**Colors**
| Token | Hex |
|---|---|
| Background (app) | `#0D0F12` |
| Surface (cards/panels) | `#16191E` |
| Elevated surface (hover) | `#1E222A` |
| Border / divider | `#262B33` |
| Text primary | `#E7E9EC` |
| Text secondary | `#9BA1AC` |
| Text muted | `#656B76` |
| Accent (status/scores/progress/active nav) | `#4FD1C5` |
| Success / keeper | `#34D399` |
| Warning / flagged | `#F5A623` |
| Danger / technical issue | `#F0654F` |

**Typography**
- UI/headings: Geist (fallback Inter), weights 400/500/600/700.
- Data (timestamps, EXIF, scores, stat tiles): Geist Mono (fallback JetBrains Mono), tabular numerals, weights 400/500/600.
- Base UI text ~13–15px; stat tile numerals 28px; section labels 11–12px uppercase.

**Spacing** — 8px base scale throughout (8/10/12/14/16/20/24/28/32).

**Radius** — 4px (badges/chips), 6px (buttons/inputs/nav items), 8px (cards/panels), 999px (pills/progress track).

**Motion** — 150–200ms ease-out for hover/active transitions; 300ms ease-out for progress-bar width; 2s ease-in-out infinite opacity pulse for the idle status dot only.

## Assets
No photographs — all thumbnails and the detail image are placeholder outline "photo" icons (hand-drawn inline SVG, stroke `currentColor`/muted grey) standing in for real image content. All other icons (grid, image, back-arrow, sun, blur-waves, noise-dots, flag, check, layers, star) are also hand-drawn inline SVGs in the prototype, 1.5–1.75px stroke, rounded caps/joins, ~24×24 viewBox — recreate with a real outline icon set (Heroicons or Lucide) at equivalent stroke weight rather than reusing the inline paths.

## Files
- `Idle Photo Analyst.dc.html` — the full three-view prototype (structure, styles, sample data, and client-side view/filter logic all in one file).
