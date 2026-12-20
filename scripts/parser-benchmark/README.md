# Independent filename benchmark (LIB-105)

This development benchmark evaluates the Swift parser against labels from the
[GuessIt fixture tests](https://github.com/guessit-io/guessit/tree/83c38c09b4c7462a69f643520ff8b270990bcc48/guessit/test).
The upstream LGPL-3.0 data is not bundled. Only filename and title/year/episode
fields are read from a caller-provided checkout; no media files, personal
libraries, or network services are read by Vidp.

```sh
./scripts/benchmark-parser.sh /path/to/guessit
```

The initial subset includes supported video extensions; movies with a labeled
year in the path; and simple SxxEyy/NxM episodes with numeric labels. It does
not select based on Vidp results. Title comparison ignores case, punctuation,
and spacing; a supplied year and the season/first episode are checked numerically.

Current result on the pinned checkout: 184/206 (89.32%), up from 175/206 (84.95%). This is an exploratory
measurement, **not** the issue's 300+ filename, 95% CI gate. The corpus still
needs additional regional, animation, and home-video coverage, and the
mismatches must be reviewed in context.
