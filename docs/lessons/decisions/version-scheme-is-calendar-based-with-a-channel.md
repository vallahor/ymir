# Version scheme is calendar based with a channel

- Created: 2026-12-02
- Updated: 2026-12-02 (day of the month removed)
- Verified: not yet

## Symptom

The About page shows 0.1.0; release.lua uses tags vX.Y.Z or 0.0.0-dev+COMMIT; build.zig.zon has 0.0.0.

## Cause

User 2026-12-01: 'year/month/week/week_day/{a-z}{number}-{stable/nightly}; assim nao tem essas frescuras de 0.1 e 1.0'.

## Fix

A ymir version is year, month, week, week day, then a letter a-z and a number, then the channel stable or nightly. User 2026-12-01 example: `2026.12.1.w1.d1.a1-nightly`, with `w{1-4}.d{1-7}`. Fields joined by dots: year, month, day of the month, `w` week of the month, `d` week day, then a build counter of the day: a letter and one digit 1-9, a1 ... a9, then b1 ... b9, up to z9 (user: easy to sort and to see where one is), then `-stable` or `-nightly`. Main's reading, to confirm: d1 = Monday (ISO); days 29-31 (w1-4 has no room) still open. build.zig.zon keeps a semver value (Zig needs it); the product version is passed to the build, shown by the server, the GUI About page, the release file names and update --check.

Update 2026-12-02 (user, after three forms: `2026.m12.w1.d3`, `2026.m12.w52.d3`, `2026.w49.d3`; 'veja qual fica melhor pra ter o tracking'): the form is `YEAR.wWEEK.dDAY.LN-CHANNEL`, for example `2026.w49.d3.a1-nightly` (2026-12-02, a Wednesday). No month and no day of the month. No leading zeros. dDAY is the week day, d1 = Monday. wWEEK is the week of the year: week 1 holds January 1, a new week starts each Monday (not the ISO week: ISO puts 2027-01-01 in week 53 of 2026, which breaks the order). So a version names one date and sorts by year, week, day, counter; the range is w1-w54 (w54 only in a leap year that starts on a Sunday). Why this form: the shortest one that names one date, sorts by its numbers, and gives the week number people use to track work.
