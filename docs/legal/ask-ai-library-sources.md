# Ask AI trusted-sources library: sources and licence record

Task `20261208-ask-ai-trusted-sources`. This is the human-readable licence record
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

## Status of each entry

`candidate` means the entry is listed but not yet confirmed, so the loader skips it.
`confirmed` means the file was downloaded, its header was read, the edition and
translator facts were checked against the file, and `verified_by` and `verified_at`
were recorded. The next build step downloads each candidate, checks it, and either
confirms it or removes it from the manifest. A work whose licence cannot be
confirmed is dropped, never guessed. Nothing is loaded to production until Jacey
has reviewed this file and the manifest.

Flagged risks (see `notes` in the manifest):

- **Aquinas, Summa Theologica (four parts).** Gutenberg's subtitle says "From the
  Complete American Edition" (Benziger, 1947). The Dominican translation is from
  1911 to 1922 (second and revised edition 1920). The step 3 check must confirm the
  file is the pre-1929 text with no 1947 editorial matter, or the entry is dropped.
- **Brother Lawrence, Pensees, Newman, Teresa, Butler, Edwards, Luther's Christian
  Liberty and Table Talk, Spurgeon, Murray.** The edition or translation year in the
  manifest is the best known value. Each is confirmed from the file header in step 3.
- **Tertullian, Apology (Internet Archive scan).** The scan also bundles a Marcus
  Aurelius text, so the extract must be restricted to the Apology.
- **Chrysostom, Homilies on Matthew; Irenaeus (Internet Archive).** The scans carry
  1872 and 1888 editorial notes and indexes. These are pre-1929 and public domain,
  but front and back matter is trimmed in step 3.

## Known gaps (not yet sourced)

No clean public-domain text has been identified for: John Wesley's sermons (the
Gutenberg volumes of his Works need their contents checked first), Athanasius,
Basil, the two Gregories, Cyprian, Eusebius, Jerome, Ambrose, Anselm, Bernard of
Clairvaux, Bonaventure, Richard Hooker, William Law, Jeremy Taylor, Matthew Henry,
the Westminster and Heidelberg confessions, and the Roman Catechism. Modern authors on
the allowlist (for example C. S. Lewis, Bonhoeffer, Keller, N. T. Wright) are still
under copyright, so they can appear only through allowlisted web sources, never
from the library. They can be added later by editing the manifest and rerunning the build.

## Manifest (39 entries)

| source_id | Author | Work | Translator | Edition year | Source | Status |
|---|---|---|---|---|---|---|
| `augustine-confessions-pusey` | Augustine of Hippo | Confessions | E. B. Pusey | 1838 | Project Gutenberg #3296 | candidate |
| `augustine-city-of-god-1` | Augustine of Hippo | The City of God, Volume I | Marcus Dods | 1871 | Project Gutenberg #45304 | candidate |
| `augustine-city-of-god-2` | Augustine of Hippo | The City of God, Volume II | Marcus Dods | 1871 | Project Gutenberg #45305 | candidate |
| `origen-writings-1` | Origen | The Writings of Origen, Volume 1 | Frederick Crombie | 1869 | Project Gutenberg #70561 | candidate |
| `origen-writings-2` | Origen | The Writings of Origen, Volume 2 (Contra Celsum) | Frederick Crombie and W. H. Cairns | 1872 | Project Gutenberg #70693 | candidate |
| `chrysostom-leaves` | John Chrysostom | Leaves from St. John Chrysostom | Mary H. Allies | 1889 | Project Gutenberg #62447 | candidate |
| `chrysostom-matthew` | John Chrysostom | Homilies on the Gospel of St. Matthew | Sir George Prevost, revised by M. B. Riddle | 1888 | Internet Archive `saintchrysostomh0000john` | candidate |
| `irenaeus-against-heresies` | Irenaeus of Lyons | Against Heresies (Five Books) | John Keble (ed.), Oxford: J. Parker | 1872 | Internet Archive `fivebooksofsiren42iren` | candidate |
| `tertullian-apology` | Tertullian | The Apology | William Reeve and Jeremy Collier (revised) | 1889 | Internet Archive `theapologyoftert00tertuoft` | candidate |
| `aquinas-summa-1` | Thomas Aquinas | Summa Theologica, Part I (Prima Pars) | Fathers of the English Dominican Province | 1920 | Project Gutenberg #17611 | candidate |
| `aquinas-summa-1-2` | Thomas Aquinas | Summa Theologica, Part I-II (Prima Secundae) | Fathers of the English Dominican Province | 1920 | Project Gutenberg #17897 | candidate |
| `aquinas-summa-2-2` | Thomas Aquinas | Summa Theologica, Part II-II (Secunda Secundae) | Fathers of the English Dominican Province | 1920 | Project Gutenberg #18755 | candidate |
| `aquinas-summa-3` | Thomas Aquinas | Summa Theologica, Part III (Tertia Pars) | Fathers of the English Dominican Province | 1920 | Project Gutenberg #19950 | candidate |
| `kempis-imitation-benham` | Thomas a Kempis | The Imitation of Christ | William Benham | 1874 | Project Gutenberg #1653 | candidate |
| `julian-revelations` | Julian of Norwich | Revelations of Divine Love | Grace Warrack (editor, modernised text) | 1901 | Project Gutenberg #52958 | candidate |
| `teresa-life` | Teresa of Avila | The Life of St. Teresa of Jesus | David Lewis | 1870 | Project Gutenberg #8120 | candidate |
| `brother-lawrence-practice` | Brother Lawrence | The Practice of the Presence of God | - | 1895 | Project Gutenberg #5657 | candidate |
| `pascal-pensees` | Blaise Pascal | Pensees | W. F. Trotter | 1908 | Project Gutenberg #18269 | candidate |
| `newman-apologia` | John Henry Newman | Apologia Pro Vita Sua | - | 1865 | Project Gutenberg #22088 | candidate |
| `chesterton-orthodoxy` | G. K. Chesterton | Orthodoxy | - | 1908 | Project Gutenberg #16769 | candidate |
| `luther-large-catechism` | Martin Luther | The Large Catechism | F. Bente and W. H. T. Dau | 1921 | Project Gutenberg #1722 | candidate |
| `luther-smalcald-articles` | Martin Luther | The Smalcald Articles | F. Bente and W. H. T. Dau | 1921 | Project Gutenberg #273 | candidate |
| `luther-christian-liberty` | Martin Luther | Concerning Christian Liberty | R. S. Grignon (Harvard Classics) | 1910 | Project Gutenberg #1911 | candidate |
| `luther-table-talk` | Martin Luther | Selections from the Table Talk | Captain Henry Bell | 1652 | Project Gutenberg #9841 | candidate |
| `calvin-institutes-1` | John Calvin | Institutes of the Christian Religion, Volume 1 | John Allen | 1841 | Project Gutenberg #45001 | candidate |
| `calvin-institutes-2` | John Calvin | Institutes of the Christian Religion, Volume 2 | John Allen | 1841 | Project Gutenberg #64392 | candidate |
| `bunyan-pilgrims-progress` | John Bunyan | The Pilgrim's Progress | - | 1678 | Project Gutenberg #131 | candidate |
| `bunyan-grace-abounding` | John Bunyan | Grace Abounding to the Chief of Sinners | - | 1905 | Project Gutenberg #654 | candidate |
| `butler-analogy` | Joseph Butler | The Analogy of Religion | - | 1860 | Project Gutenberg #53346 | candidate |
| `edwards-selected-sermons` | Jonathan Edwards | Selected Sermons | - | 1904 | Project Gutenberg #34632 | candidate |
| `spurgeon-wicket-gate` | Charles Haddon Spurgeon | Around the Wicket Gate | - | 1884 | Project Gutenberg #60669 | candidate |
| `spurgeon-gleanings` | Charles Haddon Spurgeon | Gleanings Among the Sheaves | - | 1869 | Project Gutenberg #42657 | candidate |
| `spurgeon-treasury-1` | Charles Haddon Spurgeon | The Treasury of David, Volume 1 (Psalms 1-26) | - | 1869 | Project Gutenberg #79723 | candidate |
| `spurgeon-treasury-2` | Charles Haddon Spurgeon | The Treasury of David, Volume 2 (Psalms 27-57) | - | 1870 | Project Gutenberg #79727 | candidate |
| `ryle-practical-religion` | J. C. Ryle | Practical Religion | - | 1878 | Project Gutenberg #38162 | candidate |
| `murray-teach-us-to-pray` | Andrew Murray | Lord, Teach Us to Pray | - | 1896 | Project Gutenberg #26709 | candidate |
| `murray-humility` | Andrew Murray | Humility: The Beauty of Holiness | - | 1895 | Project Gutenberg #57121 | candidate |
| `murray-absolute-surrender` | Andrew Murray | Absolute Surrender and Other Addresses | - | 1897 | Project Gutenberg #19572 | candidate |
| `scripture-web` | Scripture (World English Bible) | World English Bible | - | - | Vendored in this repo | confirmed |

## Reviewing and changing the library

- Add or remove a work: edit `api/config/ask_ai_library_manifest.json`, run
  `python scripts/build_ask_ai_library.py validate`, then `fetch`, check the file
  header, and `load`.
- The raw files live outside the repo and the image (`ASK_AI_LIBRARY_DIR`, default
  `~/.fellowscript-ask-ai-library`). The built library lives in the host Postgres
  (`ask_ai_library_sources`, `ask_ai_library_chunks`).
- The first production load needs Jacey's explicit yes and a free-disk check first.
  `load --apply` refuses a non-scratch database unless `--prod-confirmed <label>` is given.
