# Library V2 implementation contract

This document records the approved Library V2 design reference and native
implementation playbook. The final implementation clarifications supersede
exploratory mockup measurements. No TMDB provider, synthetic user-facing media, or new playback
actions are part of this work.

| V2 requirement | Source |
| --- | --- |
| Window 1220×720, minimum 760×510; main window owns resizing, and native hosted browse split uses the actual viewport rather than screen-height ideal sizes (user review); native 220 sidebar and windowed toolbar unchanged; suppress the empty toolbar only in native fullscreen to eliminate the measured opaque 66pt auxiliary window, preserve native titlebar reveal and restore the same windowed toolbar on exit (user review); 40pt content inset at width ≥1032, otherwise 24; 20 card gap, 36 section gap, 16 header gap | LibraryHomeLayout, LibrarySpacing, LibraryShellContent |
| Hero minimum 400 including toolbar; leading inset, bottom32; vertical canvas scrim 0/.45 at55%/1; left scrim .85/.30 at45%/0 | LibraryHeroPage, LibraryHeroArtwork, LibraryHeroCopy |
| Title 32 bold −.02em (max576, two lines), subtitle18 semibold −.01em, metadata13 medium/tabular, gap4, CTA12 gap and controls10 | LibraryHeroCopy and LibraryHeroPlaybackControls |
| Actual progress176×4 on in-progress detail (original thickness retained); Play/Resume36 high,20 horizontal inset,13 semibold text; native glass ellipsis36×36; no fake progress | LibraryHeroPlaybackControls, LibraryHeroButton |
| Movie technical facts two columns max768,48/16 gaps; Series three columns 40/12, one column at <900; top separator +20; real cached values only; top-align every field in its natural-height row (user review) | LibraryDetailFacts, LibraryMediaTrackSnapshot |
| Title-normalized UTF-8 UInt32 FNV-1a (offset 0x811C9DC5, prime 0x01000193), modulo5 Slate/Olive/Umber/Indigo/Stone; actual dark [242933,242B26,2C2522,232431,292826] light [E4E7EE,E3EAE5,EDE6E3,E4E5F0,EAE9E6]; white .05 top → black .18 bottom sheen | LibraryPosterStyle |
| Dark canvas161618, surface1C1C1E, elevated2C2C2E, hover363639; light canvasF5F5F7, surfaceFFFFFF, elevatedE8E8ED, hoverDFDFE6, text1D1D1F; .08 hairline, .60 secondary | LibraryV2Theme |
| Portrait artwork168×252, radius12, inner16, title-only center15 semibold; always reserve 8+36 title/metadata slot, outer168×296; external title13 medium only with actual artwork, no repeat; real year/runtime/remaining/season count12 tabular | LibraryVideoCard, LibraryPosterEntry |
| NEW/WATCHED plain upper-left20 high, top/left10,8 horizontal,10 semibold .04em on black .55; single upper-right24×20 top/right10, unfilled mixed type13 crossfades to unfilled native menu15, adaptive foreground .85; dedicated only menu on focus/hover (user review) | LibraryPortraitCard, LibraryVideoCard, LibraryContinueWatchingMenu |
| Hover scale1.02 inside fixed clipped artwork aperture only,150ms cubic(.2,.8,.2,1), no outer-card scaling; badges, menus, progress, label slot and focus ring stay stationary; Focus ring2 +2 offset; Reduce Motion no scale and100ms opacity (user review) | LibraryPortraitCard, LibraryVideoCard |
| Wide294×196 radius12,16 semibold centered title group lifted12, optional S/E or year12 gap4, inner20; 40pt gradient clear→black .75; unfilled playback strip22 high left12 bottom9,8 inner, 12play then6+track44×4 white .28/min4 (original thickness retained)+6+11 mono compact time; no track for never-started/watched; permanent unfilled ellipsis24×20 trailing12 bottom8; unavailable artwork/center55% but accessible readable status and menu preserved | LibraryVideoCard, LibraryCardProgressTrack, LibraryContinueWatchingMenu |
| Episode hover left12 bottom42, real episode name + full Audio only, tooltip, no center overlap or subtitle row | LibraryEpisodeHoverDetails |
| Search title16/count12, Global Search keeps its regular capsule GlassEffect (legacy regularMaterial); compact in-tab160×24 title filters use standard native AppKit NSSearchField (no custom glass/bezel/focus layer), preserving native icons, edit/clear/accessibility/focus/shortcuts and untouched Sort (user review); top16 from the full-height detail surface, preserving original native safe-area policy and avoiding a second toolbar gap (user review), results18 and16 gap; one-character search only matches display titles/show names, longer searches retain actual title/folder/filename matching (user review); folder title16/real count & hint12, native filters/sort/rescan/remove, genuine scan scope and indeterminate4pt; exact empty/offline copy and existing recovery actions | LibraryShellContent, LibraryV2BrowsePresentation |
| Empty Home, latest genuine playable recent fallback, omit empty CW; no duplicated show/movie, no artificial media, preserve separate detail and watched/back behavior | LibraryHomeView, LibraryContinueWatchingEntry |
| One contextual Settings… menu action (⌘,) opens Video HUD settings during genuine loaded playback in the main window, otherwise Library Settings; Show Player and in-Library access preserved (user review). | AppDelegate |
| Settings independent native 570 width/min485, initial loaded height340–640 or visible screen cap, inset22, section18, row10, row14×10/min48, native28×28 actions, suggestion8, no invented count or path | LibrarySettingsWindow, LibrarySettingsView, LibrarySettingsLayout |

The user’s subsequent native visual review approved the deviations marked “user review”
above: top-aligned technical detail columns, inner-only artwork zoom, unfilled
24×20 portrait right slot, play-first unfilled wide controls, and a single
contextual Settings menu. These supersede the corresponding values in the
Stitch reference without altering the reference itself.

Verification: `LibraryV2RenderingTests` isolates a synthetic media index, both themes,
five exact palette artwork slots, fallback/enriched (synthetic art for test only),
Home default/minimum, real Search, folder availability, detail and hover. The
Settings and browse suites test the actual native controls, exact measurements and
real states. Rendering screenshots use `VIDP_DESIGN_QA_DIR` when supplied; the
invisible native fixture cache does not capture compositor-dependent glass fully.
Final acceptance should include a real native pointer/keyboard visual check on
the user's own Debug build. macOS15 appearance awaits actual CI.
