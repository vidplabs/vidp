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

Current results: sample **185/206 (89.81%)**; full **335/466 (71.89%)**.
The expanded scope includes conventions beyond the initial parser and is not
directly comparable to the sample. The fixture authors include constructed
regressions as well as real release names: scope and regional coverage still
need review. The opt-in gate correctly fails; it is not yet wired into required
CI and LIB-105 is not ready.
