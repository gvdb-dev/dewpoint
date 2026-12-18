# Review checklist

Ask these of every change before it ships. Judge each at a large library: 200,000 photos,
100,000 iCloud Drive files, 1 TB, two or three destinations, a NAS that is often off.

## Never say "safe" when it isn't

- Does "caught up", "all copied" or "safe to switch off" depend only on the ledger? Would it
  still be true if the destination folder were emptied, replaced or restored from an old
  snapshot, or if a copy can no longer be read?
- Can a few items that always fail stop everything behind them from being copied?
- Does every copy still get its size and checksum checked, including items whose size is
  unknown?
- Can a run wait forever on one file (a download, an export, a slow NAS) with no time limit?

## Speed at full size

1. Work repeated inside a loop: a whole-table query, a recount, a formatter, per item or
   per second.
2. Searching a long list inside a loop (`contains`, `first(where:)`, `filter`, a folder's
   whole path list per new file).
3. Redoing everything after a small change: a full run, rescan or rebuild for one setting.
4. Loading everything at once: whole tables, whole files, every problem row in one view.
5. Many small writes where one would do: every row rewritten when nothing changed, a big
   file rewritten for a small change.
6. Slow work on the main thread or on the engine while status and Stop wait.
10. Things that only grow: logs, ledger rows for removed destinations, `.versions`.

Check SQL with `EXPLAIN QUERY PLAN`: a query run per item or per second must use an index
for its whole WHERE clause.

## Errors and setups

7. Errors that disappear: `try?`, empty `catch`, `?? 0` or `?? []` where the answer decides
   what is copied, verified or shown as fine.
8. Assuming a perfect setup: the NAS switched off mid-copy, a hung share, names the share
   refuses, names in other languages, iCloud files not downloaded, a new Mac.
9. Two pieces of code answering the same question: what counts as a problem, as copied, as
   verified, as caught up. The menu bar icon, the panel, the notification and the Problems
   window must agree.

## Habits for software that runs for years

15. Input from outside: file names and paths from sources used to build destination paths.
16. Stored formats: settings, the ledger and files on the NAS need a version and a
    migration; an older app must not damage a newer file.
17. Retries: a failing item retried with a backoff, never ahead of everything else.
18. Clocks: never compare the Mac's clock with the NAS's.
19. A trail: every failure logged, and a log the user can open and send.
20. More than the first run: an update over old data, a new Mac, a refunded Pro, Photos
    access changed, a destination chosen again.
21. Shared state: one run at a time, tasks cancelled when settings change.
22. Private data: file names and paths stay on the Mac.
