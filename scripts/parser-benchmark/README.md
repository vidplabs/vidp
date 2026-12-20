# Independent filename benchmark (LIB-105)

This development benchmark evaluates the Swift parser against labels from the
[GuessIt fixture tests](https://github.com/guessit-io/guessit/tree/83c38c09b4c7462a69f643520ff8b270990bcc48/guessit/test).
The upstream LGPL-3.0 data is not bundled. Only filename and title/year/episode
fields are read from a caller-provided checkout; no media files, personal
libraries, or network services are read by Vidp.

```sh
./scripts/benchmark-parser.sh /path/to/guessit          # comparable initial subset
./scripts/benchmark-parser.sh /path/to/guessit --full   # all eligible labeled video filenames
./scripts/benchmark-parser.sh /path/to/guessit --gate   # nonzero below 300 cases or 95%
```

The sample uses movies with a labeled year in the path and simple SxxEyy/NxM
episodes. The full mode adds every distinct video path with a single title
label from the upstream movies, episodes, and miscellaneous fixture files.
Both modes ignore case, punctuation, and spacing in titles; full mode checks
labeled episode lists and episode dates as well as numeric years and seasons.
Neither mode filters cases using Vidp's results.

Current results: sample **189/206 (91.75%)**; full **390/466 (83.69%)**.
The expanded scope includes conventions beyond the initial parser and is not
directly comparable to the sample. The fixture authors include constructed
regressions as well as real release names: scope and regional coverage still
need review. The opt-in upstream gate is a stress check, not the real-filename CI gate.

## Separate public archive checks

These six observed filenames are regression inputs, not an increase to the
466-case GuessIt denominator. The tests use filenames and factual expected
labels only. No media files are copied or downloaded. Wikimedia Commons hosts
the source metadata and the media rights notices.

- Bengali film: [Garmil](https://commons.wikimedia.org/wiki/File:গরমিল_-_বাংলা_চলচ্চিত্র_(১৯৪২).webm),
  [Apur Sansar](https://commons.wikimedia.org/wiki/File:অপুর_সংসার_-_বাংলা_চলচ্চিত্র_(১৯৫৯).webm),
  and [Devi](https://commons.wikimedia.org/wiki/File:দেবী_-_বাংলা_চলচ্চিত্র_(১৯৬০).webm).
- Early Indian cinema: [Raja Harishchandra](https://commons.wikimedia.org/wiki/File:Raja_Harishchandra_(1913).webm).
- Public home-movie metadata: [Hoover archive](https://commons.wikimedia.org/wiki/File:Hoover_Grandchildren_Playing_Outside_(31-MP-613).webm)
  and [Denver home movie](https://commons.wikimedia.org/wiki/File:Home_Movie_98646_Denver.webm).

## Real-filename corpus and separate CI gate

`scripts/benchmark-observed-parser.sh` runs the checked-in, source-linked
manifest offline. The corpus has grown from the original six files to
**325 observed filenames**, with **310/325 passing (95.38%)**. It tests
filename-based labels, not identification from video contents. For these labeled records, missing fields are
assertions that the parser should not invent a value. In particular, an
absolute episode without an identified season must not become season 1.

Build out the sampling frame before evaluating parser results:

| Stratum | Minimum distinct observed files | Coverage |
| --- | ---: | --- |
| Movies | 100 | Multiple decades; at least 30 non-English, including South Asian films |
| Episodes | 120 | Episodic TV and animation; include non-English, dated, and numbered shows |
| Standalone recordings | 50 | Home movies and archival shorts, including catalog-style and date-heavy names |
| Extras | 30 | Individually identified trailers, bonus clips, and other extras |

Use actual filenames from the archives’ file records and independent catalog
or editorial evidence for the expected fields. Starting discovery sources:
[Wikimedia Commons file metadata](https://commons.wikimedia.org/wiki/Commons:API/MediaWiki),
[Library of Congress moving-image catalogs](https://www.loc.gov/apis/json-and-yaml/requests/endpoints/),
and the [Internet Archive item metadata API](https://archive.org/developers/metadata.html).
Record candidate lists and representativeness notes before testing, use a
stable source order, and record exclusions (duplicate rendition, unavailable
file, unverified labels). Never exclude a row because parsing fails. Do not
generate filenames from catalog titles, count multiple encodes of the same
item, collect private files, or download any video.

`scripts/benchmark-observed-parser.sh --gate` fails until the coverage
minimums are met and at least 95% of cases pass. It runs on both macOS CI
runners as part of the required checks. The original 466-case stress
benchmark remains unchanged and is reported separately.

### First archive metadata batch

The first batch sampled positions 0, 7, 14, …, 77 from the first 80
identifier-sorted movie records in Internet Archive’s `feature_films`,
`classic_tv`, `prelinger`, and `movie_trailers` collections. The manifest
links to each item’s metadata and uses an explicitly listed original
video name, not a catalog-generated filename. The public record verifies
the archival or trailer labels; AFI, Miramax, ITV and Rhino also corroborate
the selected film and episode identities. Short episode runs sample at
most three episodes per series. Files without independent labels were left
out, including obscured TV records, unrelated clips, and collections of
different films without an unambiguous item label.

`Home Videos`, `Trailers`, and the two Monkees cases’ show/season folders
are declared test context, not part of the source filename. The archival
identifier rows test retaining the file label and not inventing metadata;
their catalog titles are kept separately. A catalog release date is not
an expected parser year when the file and folder names do not contain it.
Verified parsing misses stay in the manifest. This batch is deliberately
not the final mix: most of its recordings and extras come from single
collections, so expand source and format coverage before using the gate
in CI.

### Multilingual catalog batch

Sampled fixed Commons full-film language/year categories: Bengali
1932/1933/1937/1939/1940/1961–1963, German 1920–1922/1924/1926,
Russian 1928/1929/1953, and French 1928/1930/1953. File namespaces,
video MIME types, collection years, and editorial file descriptions were
checked before running the parser. Use one copy of each film, preferring
the film’s language over a duplicate Romanized or translated rendition.
Where a catalog offers multiple titles, expect the title used in the
original filename. Do not turn a category year into an expected year
when the filename does not include it. Skip short clips, contradictory
dates, and metadata insufficient to identify a complete film; only the
Bengali, German, and Russian lists yielded accepted entries in this batch.

### TV episode metadata batch

The Archive search sampled classic and newer TV series and inspected
original per-episode video filenames, not DVD images, fan edits, previews,
or alternate encodes. Show identities were matched to their premiere
years and labels linked to TVmaze’s air-order episode records
([API and attribution](https://www.tvmaze.com/api#licensing)); broadcaster
listings provided additional checks where available. For each show’s first
usable season, sample at most five distinct episodes evenly through the
eligible, ordered list, before testing. A filename with both a number
and title must agree with both catalog labels. A filename containing only
a season and episode code is usable when the archive names the show and
season and the catalog confirms it. Records with opaque names, mismatched
episode titles, promos, or no original episode video were excluded.
Parenthesized Doctor Who episode numbers use a declared show/season folder
context; the archive paths of other records are unmodified.

### Trailer and home-movie metadata batch

The file-name-sorted Commons samples used every fifth video in **Film
trailer videos**, every third in **Film trailers in the public domain**,
every second in **Animated film trailer videos**, and all videos in
**Home movies**, after MIME filtering the initial 100 catalog results per
category. Verify clip kind and title against the source description; prefer
one trailer per work, and omit original/cropped duplicates, title or
date conflicts, clips not confirmed as trailers, and names without a
clear enough label. `Trailers` and `Home Videos` are declared local
contexts, not part of the source filename. An event date in a home
recording belongs to its label rather than the film release-year field.

### Wider multilingual film batch

Selected the Commons full-film lists for Bengali 1941–1948, Hindi
1935–1940, Japanese 1927/1929/1933/1935/1950/1953, Russian
1934/1936/1938/1940/1960, and Chinese 1934/1935/1937/1947/1949 before
testing. Complete records from the Hindi, Japanese, Russian and Chinese
lists could be verified. The checked Soviet catalog-style, Hindi
release-tagged and bilingual Chinese names preserve distinct naming
conventions. Duplicate edits and dubs, clips or surviving fragments, and
inconsistent or unverifiable release years were excluded; files remaining
after provenance checks are retained regardless of score.

### Recording-label batch

Sampled every sixth result in fixed identifier-sorted, 96-record Archive
windows: A/V Geeks and Prelinger educational first windows, home-movie
records outside Prelinger (page five), and Prelinger home movies (page
six). Verified a single original file and the public item description.
Sample distinct archival shorts and recorded screenings rather than
adding lots of near-identical screenings from the same playlist. Exclude
conflicting/no metadata and professionally edited or composite reels
from the home-movie slice; cap additional wholly opaque Prelinger
identifiers at 13. This keeps both descriptive travel and event
filenames and opaque archive labels. `Home Videos` is declared test
context; the offline label should remain recognizable without a guessed
movie year or episode. No private home videos or video contents are used.

### Broader TV episode sampling

Preselected 20 programs across decades and genres. Checked one public
Archive listing per usable show against TVmaze’s exact show-and-premiere
year and air-order episode records. After rejecting name/episode
disagreements, recuts, credits-only entries, and unsupported originals,
take at most eight distinct episodes, evenly spaced over the ordered
valid candidates for each show. Preserve the supplied episode path.
Jetsons files whose name has only a code and episode title use a
declared show/season folder, not a rewritten filename. Use the
recognizable show title present in the filename when it is a validated
alias, and keep the catalog title in the manifest separately.

## Known differences between upstream labels and Vidp policy

Do not remove these rows from the broad benchmark or count them as passes:

- Some upstream labels drop a movie's sequel number or subtitle. Vidp
  preserves an unmarked title such as a film ending in “Part III”; a numeric
  sequel is not an explicit disc marker.
- Some sample-file labels use the episode in the enclosing release folder
  even when the sample filename names a different episode. The Library
  scanner excludes sample clips; the parser does not overwrite an explicit
  episode to imitate that upstream label.
- An unlabeled parenthesized alternate title can also be a real subtitle.
  Vidp preserves it in the displayed name and can retain a search hint. A
  truly explicit AKA marker can set a separate title.
- Some upstream rows assign a season from a year beside an absolute episode
  number. Vidp treats those as separate clues until ordering is verified,
  except when the filename explicitly labels the year as a season.

These are policy differences, not a claim that every remaining miss falls
outside scope. Other mismatches still need general parsing rules or stronger
independent labels. Neither the broad run nor the six archive tests satisfies
the 95% CI acceptance criterion.

### Offline Library grouping

Run `./scripts/benchmark-observed-parser.sh --grouping --gate` to test the production
classifier without a network or metadata key. The source-backed labels in the same
manifest are the ground truth: movies, TV episodes, and Other Videos (recordings and
extras). For TV, the show title, season, episode list, and air date must also match.
The grouping score is separate from exact filename parsing and must independently meet
the 95% threshold on at least 300 records.
