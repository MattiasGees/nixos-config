# polaris — Bazarr and its patches

Bazarr downloads Dutch, Brazilian Portuguese and English subtitles. polaris runs
the nixpkgs version with **our own patches**, a sync service (LAPSE) and a local
translation model. Read this before updating Bazarr or changing any of them.

| Part | Where |
|---|---|
| Bazarr, its patches, the lowest match score | `modules/media/bazarr.nix`, `modules/media/bazarr-*.patch` |
| Sync (LAPSE, Docker, bumped by Renovate) | `modules/media/lapse.nix` |
| Translation (llama.cpp on the GPU), upgrade settings | `modules/media/subtitle-translation.nix` |
| Metrics for the alerts and dashboards | `modules/media/subtitle-metrics.nix` |
| Daily repair of broken symbols (`â™ª`) and line breaks | `modules/media/subtitle-repair.nix` |
| Everything else (providers, languages, keys) | Bazarr's web UI, stored in `/srv/fast/appdata/bazarr` |
| Tests for the patches | inside each patch; run `scripts/test-bazarr-patches.sh` |

## How it works

1. **Search.** Every 6 hours Bazarr looks for missing subtitles and downloads the
   best match per language, from a score of 86 % for series.
2. **Sync.** LAPSE matches it to the audio, or else to the English `.srt` next to
   the video.
3. **Reject.** If neither fits, Bazarr deletes the file and puts it on its
   blacklist (that provider's subtitle ID only, until removed by hand). The next
   search tries another one. Never rejected: English subtitles, ones picked by
   hand, translations, and anything for a video without an English `.srt`.
4. **Translate.** When a search finds nothing, or after two rejections for that
   video and language, the model translates the English subtitle.
5. **Upgrade.** Every 12 hours, for 30 days, Bazarr looks for something better,
   also for translations. After that it stops, except for translations: those it
   rechecks one day a week. If the new one is rejected, the old one comes back.
6. **Repair.** Every night `subtitle-repair` fixes symbols saved in the wrong
   encoding, in every `.srt` outside a `Subs` folder. Bazarr does that itself for
   downloads, but not for files that came with a release. In translations it also
   fixes line breaks and italics the model damaged (`hem\op`, `Ja.\i0}`), and gives
   "não" and "nenhum" the N back that such a line break can cost.

## The patches

They apply in the order of the list in `bazarr.nix`. The text at the top of each
patch says why it exists.

| Patch | What it does | Keep until |
|---|---|---|
| `bazarr-translation-fallback` | Backport of upstream #3823 and #3824: right code for pt-BR, no translating during upgrades | **Drop at 1.6.4** (an assert in `bazarr.nix` stops the evaluation then) |
| `bazarr-translation-reuse-source` | Translates the English file that is there, instead of downloading another one over it | Upstream does the same |
| `bazarr-translation-sync` | Sends translations, and English files downloaded for them, through the sync | Upstream does the same |
| `bazarr-translation-after-rejections` | Translates after two rejections (`MAX_REJECTED_DOWNLOADS`) | We stop rejecting or translating |
| `bazarr-lapse-english-reference` | Second try against the English file, rejecting, undoing a rejected upgrade | Upstream does the same |
| `bazarr-upgrade-old-translations` | Rechecks translations older than 30 days, one day a week, unless there is a subtitle somebody made or picked by hand | Upstream does the same |
| `bazarr-translation-line-breaks` | Sends line breaks and italics to the model as `<br>` and `<i>`, because it garbles `\N` and `{\i1}`; turns a backslash it still writes into a line break | Upstream does the same |
| `bazarr-translation-capitals` | Translates subtitles in capitals to normal case, and asks again for lines that stay in capitals; keeps the English text of a line the model can't translate (at most 1 in 100) | Upstream does the same |

## Updating Bazarr

A nixpkgs update brings the new version. CI builds the patched package, so a
patch that no longer applies fails the PR. CI doesn't run the tests.

1. Read the changes to `bazarr/subtitles/` upstream, and check for each patch
   whether it is still needed. Applying cleanly doesn't prove that.
2. Remove what upstream has now from the list in `bazarr.nix`, and delete the
   patch file. For 1.6.4: the first patch and the assert.
3. Test on a Mac, about 2 minutes:

   ```bash
   scripts/test-bazarr-patches.sh          # the version in flake.lock
   scripts/test-bazarr-patches.sh v1.6.4   # or any upstream tag, branch or commit
   ```

   It compares Bazarr's own tests with and without the patches. Some fail
   without them too; only new failures count.
4. Repair a patch that doesn't apply (below), and update this page.
5. Check that the tables and history actions `subtitle-metrics.py` reads are still
   the same (`app/database.py`, `app/get_providers.py`). Its tests use a copy of
   the tables, so they don't notice.
6. After `make switch`, check `journalctl -u bazarr` and `-u subtitle-metrics`
   (see "Is it working?").

**Known for 1.6.4** (tried on 1.6.4-beta.16, 2026-12-31): without the first patch,
the others apply except for two small parts:
- `bazarr-translation-after-rejections`: the `app.database` import in
  `download.py`.
- `bazarr-lapse-english-reference`: the arguments of `_sync_subtitles()` in
  `sync.py`.

Both come from 1.6.4's third media type, sports events. Our code treats everything
that isn't an episode as a film, so look at `_reject_subtitles()`,
`_restore_subtitles()` and `_count_rejected_downloads()` before using that feature.

## Changing or repairing a patch

The script leaves its copy of Bazarr behind when something fails, or with `KEEP=1`.
In `patched/` every patch is a commit; after a patch that doesn't apply, it stops.

1. Change the code there, and the tests with it. For new behaviour, see the test
   fail first. For a patch that didn't apply, work the `*.rej` files in and
   delete them.
2. Commit it. To change an existing patch rather than add one:

   ```bash
   git add -A && git commit --fixup=<commit of that patch>
   GIT_SEQUENCE_EDITOR=true git rebase -i --autosquash --root
   ```

3. Put the result in the patch file: keep the explanation at the top, and replace
   everything from the first `diff --git` line with the output of
   `git show --format= <commit>`. After a rebase, also do this for the patches that
   follow it.
4. Run the script again.

## Rules

- Never set `translate_fallback_enabled = true` on 1.6.3 without the first patch:
  it saves pt-BR as pt-PT, retranslates on every search, and upgrades can delete
  good subtitles.
- **Removing a setting from Nix doesn't undo it**, because Bazarr copies Nix values
  into its `config.yaml`. Set the value you want instead.
- Never update Bazarr from its web UI, and take a backup there before a new version
  (System → Backups).
- OpenSubtitles.com allows about 1,000 downloads a day, and rejected files and
  failed saves count too. Don't make Bazarr search the whole library in a loop.

## Is it working?

Grafana has the dashboards "Polaris subtitles" and "Polaris subtitle translation".
What each alert means: the Observability page in the wiki. The alerts are in
k8s-config, `config/bases/polaris/prometheus-rules-subtitle*.yaml`.

More detail is in `journalctl -u bazarr | grep BAZARR`, and Bazarr's History and Blacklist pages:

| Message | Meaning |
|---|---|
| `rejected these … subtitles` | Fits neither the audio nor the English file; blacklisted |
| `restored the subtitles` | The new one of an upgrade was rejected, the old one is back |
| `LAPSE left these subtitles untouched` | Not sure enough. Without `rejected` after it, the file stays as downloaded |
| `LAPSE is not available` | Container down; Bazarr uses ffsubsync, which never rejects |
| `failed translating` | Bazarr's own log (`/srv/fast/appdata/bazarr/log/bazarr.log`) has the full error; if the model did not answer, see `journalctl -u llama-cpp`. `Image based`: the only English track is made of images, so Bazarr needs an English `.srt` first |
| `keeping its original text` | The model can't translate one line, so it stays in English |
| `Permission denied` | The series folder isn't writable for the `media` group (`chmod g+w`), typical for series copied in by hand |

What the nightly repair changed is in `journalctl -u subtitle-repair`.

If many good subtitles of one series are rejected, check its English `.srt` first:
that is the reference.

Subtitles that stay missing without a message were probably skipped. Three weeks
after the first failed search, Bazarr tries a video and language only once a week
(Settings → Subtitles → Adaptive Searching), and **Search All** follows that too. The
**Search** button on the page of a series or film doesn't.

To turn parts off, set `subsync.use_subsync = false` (sync and rejecting) or
`translator.translate_fallback_enabled = false` (translation).
