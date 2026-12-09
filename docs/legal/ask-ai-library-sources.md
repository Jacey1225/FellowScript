# Ask AI trusted-sources library: sources and licence record

Task `20261208-ask-ai-trusted-sources`. Step 3 build and verification completed 2026-12-09. This is the human-readable licence record
for the text library behind Ask AI's trusted-sources answers. The machine record is
`api/config/ask_ai_library_manifest.json` (one entry per work), and the sha256 of
every fetched file is in `api/config/ask_ai_library_lock.json`. Same role as
`docs/legal/bible-translation-source.md` for the Bible.

## The rule

A work goes into the library only when the **text of the copy we ingest is public
domain in the US**. That means all of these hold:

- The copy was published before 1929 (the manifest's `edition_year` is at most 1928).
  In the US, what matters is when that edition was published, not when the author
  died: a 1908 book by an author who died in 1936 is public domain.
- If it is a translation, the translation itself is public domain (published
  before 1929, or declared public domain by its translators).
- No modern translation, modern editorial notes or modern introduction is
  ingested. The build strips the Project Gutenberg licence header and footer and
  drops everything before the first structural heading (title pages, introductions).
- The author is on the trusted allowlist (`api/config/ask_ai_trusted_sources.json`),
  and not on its denylist.

The build tool refuses any entry that breaks one of these rules (see
`api/backend/interactions/ask_ai_library_build.py`, `validate_entry`).

## Where texts come from

Acquisition sources, in priority order:

1. **Project Gutenberg** (gutenberg.org). Plain-text files, public domain in the US.
   The ebook number is recorded.
2. **Wikisource and the Internet Archive** (wikisource.org, archive.org). OCR text of
   scans of pre-1929 editions. The scan identifier and edition year are recorded.
3. **The World English Bible** already vendored in this repo (`data/vendor/`), public
   domain, recorded in `docs/legal/bible-translation-source.md`.

**Never used:** CCEL, New Advent, Bible Gateway, Bible Hub, Blue Letter Bible and
similar sites. Their page text may be old, but the site compilations and reuse terms
are unverified, so no library text depends on them. The build tool refuses these
hosts. (CCEL and New Advent may still appear as allowlisted domains for live web
search results, which is a trust decision, not a copying decision.)

## How each entry was checked (step 3, 2026-12-09)

Every candidate was downloaded one request at a time (2 to 4 seconds apart, generic
`fellowscript-library-build/1.0` user agent) from gutenberg.org or archive.org, and its
sha256 recorded in `api/config/ask_ai_library_lock.json`. The file itself was then read
(title page, imprint, header, front matter) and an entry became `confirmed` only when:

1. The file shows no copyright claim, no modern editor, and no modern edition or
   introduction in the part that is ingested.
2. The work or translation is identified in the file or in the Internet Archive record,
   and was first published in 1928 or earlier. `edition_year_basis` in the manifest says
   where the year came from: `file` (printed in the downloaded file), `metadata` (the
   Internet Archive record plus the file), `translation` or `first-publication` (the file
   names the translator or author and has no later matter, but does not print a year, so
   the year is the first publication of that translation or work).
3. Everything outside the work (Gutenberg header and footer, transcriber notes, contents,
   introductions, indexes, publisher lists) is excluded by the entry's `extract`.

A later reprint of a pre-1929 text does not make the text copyrighted unless it adds new
matter; where a reprint's front matter is modern it is excluded or the entry is dropped.
No host refused a request or rate limited. One request returned HTTP 404 (Murray,
Absolute Surrender; see below).

## Library as built (dev database only)

- 32 sources: 31 confirmed text works plus the vendored World English Bible. 10
  early-church, 16 Protestant, 5 Catholic, 1 Scripture. No Eastern Orthodox author is
  in the library (Chrysostom and Origen are counted as early church).
- 22,567 chunks, 30.4 MB of chunk text from 35.0 MB of raw files (cap 150 MB).
  On the scratch Postgres 16 the chunks table is 59 MB plus an 11 MB search index
  (70 MB total after `VACUUM FULL`), and the scratch database is 92 MB overall. Plan for
  roughly 70 to 100 MB of disk on the production host, plus extra transient space for a
  `VACUUM FULL`, and check free disk before any production load.
- Raw files are in `~/.fellowscript-ask-ai-library/raw` (outside the repo, not in the
  image). Nothing has been loaded into production.
- Locators: works with reliable headings use the work's own structure ("Book III,
  Chapter XIV", "Psalm XXIII", "Part II, Chapter VIII"). Works marked `blocks` have no
  usable headings in the copy and use positional locators ("Part 120"). Chrysostom's
  Matthew homilies and Irenaeus are scans whose OCR is rough in places, so their
  locators are positional too.

## Status of each entry

| source_id | Author | Work | Translator | Edition year | Year basis | Source | Structure |
|---|---|---|---|---|---|---|---|
| `augustine-confessions-pusey` | Augustine of Hippo | Confessions | E. B. Pusey | 1838 | translation | Project Gutenberg #3296 | book_chapter |
| `augustine-city-of-god-1` | Augustine of Hippo | The City of God, Volume I | Marcus Dods (ed.), with George Wilson and J. J. Smith | 1871 | file | Project Gutenberg #45304 | book_chapter |
| `augustine-city-of-god-2` | Augustine of Hippo | The City of God, Volume II | Marcus Dods (ed.), with George Wilson and J. J. Smith | 1871 | file | Project Gutenberg #45305 | book_chapter |
| `origen-de-principiis` | Origen | De Principiis (On First Principles) | Frederick Crombie | 1869 | file | Project Gutenberg #70561 | book_chapter |
| `origen-contra-celsum-1` | Origen | Against Celsus, Book I (Contra Celsum) | Frederick Crombie | 1869 | file | Project Gutenberg #70561 | book_chapter |
| `origen-contra-celsum-2` | Origen | Against Celsus, Books II-VIII (Contra Celsum) | Frederick Crombie and W. H. Cairns | 1872 | file | Project Gutenberg #70693 | book_chapter |
| `chrysostom-leaves` | John Chrysostom | Leaves from St. John Chrysostom | Mary H. Allies | 1889 | file | Project Gutenberg #62447 | blocks |
| `chrysostom-matthew` | John Chrysostom | Homilies on the Gospel of St. Matthew | Sir George Prevost, revised by M. B. Riddle | 1888 | file | Internet Archive `saintchrysostomh0000john` | blocks |
| `irenaeus-against-heresies` | Irenaeus of Lyons | Against Heresies (Five Books) | John Keble (ed.), Oxford: J. Parker | 1872 | file | Internet Archive `fivebooksofsiren42iren` | blocks |
| `tertullian-apology` | Tertullian | The Apology | William Reeve and Jeremy Collier (revised) | 1889 | metadata | Internet Archive `theapologyoftert00tertuoft` | chapter |
| `kempis-imitation-benham` | Thomas a Kempis | The Imitation of Christ | William Benham | 1874 | translation | Project Gutenberg #1653 | book_chapter |
| `julian-revelations` | Julian of Norwich | Revelations of Divine Love | Grace Warrack (editor, modernised text) | 1901 | file | Project Gutenberg #52958 | chapter |
| `teresa-life` | Teresa of Avila | The Life of St. Teresa of Jesus | David Lewis | 1904 | file | Project Gutenberg #8120 | chapter |
| `newman-apologia` | John Henry Newman | Apologia Pro Vita Sua | - | 1890 | file | Project Gutenberg #22088 | chapter |
| `chesterton-orthodoxy` | G. K. Chesterton | Orthodoxy | - | 1908 | file | Project Gutenberg #16769 | chapter |
| `luther-large-catechism` | Martin Luther | The Large Catechism | F. Bente and W. H. T. Dau | 1921 | file | Project Gutenberg #1722 | blocks |
| `luther-smalcald-articles` | Martin Luther | The Smalcald Articles | F. Bente and W. H. T. Dau | 1921 | file | Project Gutenberg #273 | blocks |
| `luther-table-talk` | Martin Luther | Selections from the Table Talk | Captain Henry Bell (1652); selection edited by Henry Morley | 1886 | file | Project Gutenberg #9841 | blocks |
| `calvin-institutes-1` | John Calvin | Institutes of the Christian Religion, Volume 1 | John Allen | 1813 | file | Project Gutenberg #45001 | book_chapter |
| `calvin-institutes-2` | John Calvin | Institutes of the Christian Religion, Volume 2 | John Allen | 1813 | file | Project Gutenberg #64392 | book_chapter |
| `bunyan-pilgrims-progress` | John Bunyan | The Pilgrim's Progress | - | 1678 | first-publication | Project Gutenberg #131 | blocks |
| `bunyan-grace-abounding` | John Bunyan | Grace Abounding to the Chief of Sinners | - | 1905 | file | Project Gutenberg #654 | blocks |
| `butler-analogy` | Joseph Butler | The Analogy of Religion | - | 1873 | file | Project Gutenberg #53346 | part_chapter |
| `edwards-selected-sermons` | Jonathan Edwards | Selected Sermons | - | 1904 | file | Project Gutenberg #34632 | blocks |
| `spurgeon-wicket-gate` | Charles Haddon Spurgeon | Around the Wicket Gate | - | 1890 | file | Project Gutenberg #60669 | blocks |
| `spurgeon-gleanings` | Charles Haddon Spurgeon | Gleanings Among the Sheaves | - | 1869 | file | Project Gutenberg #42657 | blocks |
| `spurgeon-treasury-1` | Charles Haddon Spurgeon | The Treasury of David, Volume 1 (Psalms 1-26) | - | 1872 | file | Project Gutenberg #79723 | psalm |
| `spurgeon-treasury-2` | Charles Haddon Spurgeon | The Treasury of David, Volume 2 (Psalms 27-57) | - | 1872 | file | Project Gutenberg #79727 | psalm |
| `ryle-practical-religion` | J. C. Ryle | Practical Religion | - | 1878 | file | Project Gutenberg #38162 | catechism |
| `murray-teach-us-to-pray` | Andrew Murray | Lord, Teach Us to Pray | - | 1896 | file | Project Gutenberg #26709 | blocks |
| `murray-humility` | Andrew Murray | Humility: The Beauty of Holiness | - | 1895 | first-publication | Project Gutenberg #57121 | blocks |
| `scripture-web` | Scripture (World English Bible) | World English Bible | - | - | - | Vendored in this repo | scripture |

### Dropped after reading the files

| source_id | Why |
|---|---|
| `aquinas-summa-1` | The file names Benziger Brothers but no year, and it is the Perry/CCEL e-text with David McClamrock's later corrections, bracketed additions, tables of contents and (in Part III) an editorial note. The edition cannot be confirmed as pre-1929 from the file, and modern editorial additions are present, so it is dropped rather than guessed. |
| `aquinas-summa-1-2` | Same as Part I: no edition year in the file, CCEL-derived e-text with McClamrock's later corrections. |
| `aquinas-summa-2-2` | Same as Part I: no edition year in the file, CCEL-derived e-text with McClamrock's later corrections. |
| `aquinas-summa-3` | Same as Part I, and the file also carries a modern editorial note on the Immaculate Conception. |
| `brother-lawrence-practice` | The file is the '2002 Edition, edited by Lightheart, Copyright (C) 2002 by Lightheart', a modern editor's text with a modern preface. Not public domain on the file's own terms. |
| `pascal-pensees` | The file is a 1958 E. P. Dutton paperback with a T. S. Eliot introduction and modern notes; it does not name the translator, and the edition is after 1928. |
| `luther-christian-liberty` | The file names no translator and no edition year, so the translation's date and status cannot be confirmed from the file. |
| `murray-absolute-surrender` | The recorded Gutenberg id 19572 is an audio edition (the catalogue category is Sound) with no text file at the recorded address (HTTP 404). No clean text edition has been identified. |

Resolution of the two risks flagged earlier:

- **Aquinas, Summa Theologica.** The downloaded files do not contain the phrase
  "Complete American Edition" or any edition year. They are the Perry/CCEL e-text
  with David McClamrock's later corrections and tables of contents, so the pre-1929
  text cannot be separated from modern editorial additions. All four parts are dropped.
- **Tertullian, Apology (Internet Archive scan).** The scan's front matter lists Marcus
  Aurelius but its body holds only the Apology (chapters I to XLIX) and ends at "THE
  END". The extract starts at Chapter I and keeps no Meditations text and no
  biographical notices. Confirmed on the Internet Archive record (1889, not in
  copyright in the US) and the file's printer's imprint.

Other findings: Calvin's Institutes title page prints 1813 although the imprint is the
Presbyterian Board of Publication (founded 1838); the year is kept as printed and the
edition is before 1929 either way. Spurgeon's Treasury of David is listed with the
header's original-publication year of 1872 and a Marshall Brothers Ltd imprint; the
text is Spurgeon's own and no later introduction is present. The Treasury volumes also
quote many other authors, whose words are not Spurgeon's; the trust filter treats the
whole chunk as Spurgeon.

## Known gaps (not in the library)

- Aquinas (dropped above), Pascal, Brother Lawrence and Luther's Concerning Christian
  Liberty (dropped above), Murray's Absolute Surrender (recorded id was an audio edition).
- Never sourced: John Wesley's sermons, Athanasius, Basil, the two Gregories, Cyprian,
  Eusebius, Jerome, Ambrose, Anselm, Bernard of Clairvaux, Bonaventure, Richard Hooker,
  William Law, Jeremy Taylor, Matthew Henry, the Westminster and Heidelberg
  confessions, the Roman Catechism, and any Eastern Orthodox writer after the fourth
  century. Questions on those figures (for example Wesley on perfection, Anselm on the
  atonement, Aquinas on the five ways, theosis, the Theotokos) get no library hit and
  rely on allowlisted web search or the honest "could not find this" reply.
- Modern authors on the allowlist (C. S. Lewis, Bonhoeffer, Keller, N. T. Wright) are
  under copyright, so they can appear only through allowlisted web sources.

## Recall check

A local full-text check on the scratch database. Questions with a known source: 16 of
23 returned the expected work in the top five using Postgres `websearch_to_tsquery`
(which ANDs every word), and 5 of the 7 misses returned it once the same question was
reduced to keywords joined with OR (the other two, Tertullian on the charges against
Christians and Newman on conscience, contain the passages but rank below the Scripture
and Calvin chunks; an AND query on `incest & infants & Christians` finds Tertullian).
So the corpus holds the content, and the search step must build keyword queries and
fall back from AND to OR. Topical questions (pride, suffering, Trinity, baptism, Sabbath,
purgatory, assurance, fasting, doubt) returned chunks from three to four different works.

## Reviewing and changing the library

- Add or remove a work: edit `api/config/ask_ai_library_manifest.json`, run
  `python scripts/build_ask_ai_library.py validate`, then `fetch`, check the file
  header, and `load`.
- The raw files live outside the repo and the image (`ASK_AI_LIBRARY_DIR`, default
  `~/.fellowscript-ask-ai-library`). The built library lives in the host Postgres
  (`ask_ai_library_sources`, `ask_ai_library_chunks`).
- The first production load needs Jacey's explicit yes and a free-disk check first.
  `load --apply` refuses a non-scratch database unless `--prod-confirmed <label>` is given.
  Run a `VACUUM` after a production load (repeated delete and reinsert bloats the table).
