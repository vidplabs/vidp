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
need review. The opt-in gate correctly fails; it is not yet wired into required
CI and LIB-105 is not ready.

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
manifest offline. The six archive cases above are its **seed**, not a
representative score. For these labeled records, missing fields are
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
minimums are met and at least 95% of cases pass. Adopt it in CI when the
independently collected manifest reaches those coverage minimums. Keep the
original 466-case stress benchmark unchanged and report it separately.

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
