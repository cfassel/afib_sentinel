# AFib Sentinel

Personal experiment, not a medical device. An iPhone app that reads a Polar H10 all night, spots early
beats (PACs), bursts and possible AFib in real time, and wakes you with a loud alarm. Recordings stay
on the phone: the app sends nothing anywhere unless you share a file.

## Layout

| Path | What |
|---|---|
| `SentinelCore/` | Swift package: the detector, Polar protocol parsing, CSV import, synthetic data, tests, and the `sentinel-replay` command-line tool. No iOS dependencies. |
| `AFibSentinel/` | The iOS app (SwiftUI): Bluetooth, recording, alarms, screens. |
| `Config/` | Info.plist and entitlements. |
| `tools/` | Scripts that generated the app icon and alarm sounds. |
| `data/` | Your inner tape recordings, unzipped (git-ignored, never committed). |

## Put it on your iPhone

1. Open `AFibSentinel.xcodeproj` in Xcode 26.
2. Select the **AFibSentinel** target › **Signing & Capabilities** › pick your Team. Change the bundle
   identifier (`local.afibsentinel.app`) to something unique if Xcode asks. To keep your team ID out of
   your commits, run this once in the project folder:

   ```bash
   git config filter.strip-team.clean "sed '/DEVELOPMENT_TEAM = /d'"
   git config filter.strip-team.smudge cat
   git config filter.strip-team.required true
   ```
3. If signing fails on a free Apple account, delete the **Time Sensitive Notifications** capability.
   The system alarm (AlarmKit) doesn't need it; only the fallback notification does.
4. Plug in the phone, pick it as the run destination and press Run. On the phone, allow
   Notifications, Bluetooth, Alarms and Motion & Fitness when asked.
5. Free accounts: the app stops launching after 7 days. Press Run again to renew it.

## Before the first real night

- Pair the strap on the Record tab. Close Polar Beat / inner tape first: the H10 talks to one app at a time.
- Try **Try a demo night** on the Record tab: it plays 8 synthetic minutes in about 25 seconds through the
  real detector and alarm, so you hear what the alarm sounds like.
- Keep the phone on the charger and AFib Sentinel in the foreground or locked (don't swipe it away).
- Alarms take the media volume to maximum and ramp from soft to full (Settings › Alarm sound). Test it once:
  volume down, Silent and Sleep Focus on, start the demo, lock the phone. In History, the demo's events
  should include `Alarm volume (before=…% now=100%)`.
- The backup system alarm plays at the ringer volume, which no app can change. Turn it up in Settings ›
  Sounds & Haptics, and turn off **Change with Buttons** so it stays up.

## What sounds an alarm

- **Extra beats:** 3 early beats (PACs) within 10 minutes (Settings › Sensitivity). One sooner than 55% of
  the interval before counts 1.5: before onsets, 48% of early beats came that early, against 22% otherwise.
  Every extra beat is logged with its coupling (`coupling_pct`).
- **Burst:** 4 early beats within 60 s, or an irregular run of 6 changes over 5 s or more.
- **Dense extra beats:** 8 extra beats of any kind (PVCs included) within 5 minutes.
- **Possible AFib** (below), **position** (below), and a **lost signal**: asleep, no data for 60 s once
  beats have come (3 minutes before the first beat and when awake). A system alarm set ahead and pushed
  back while data keeps coming also wakes you if the app itself stops.

Early beats count whether or not the ECG could check them. Each is logged with `confidence=confirmed`
(the ECG was readable and shows it) or `confidence=unconfirmed` (the timing says early, but movement or
noise left the ECG unreadable, or it wasn't streaming). Timing alone is enough to act on: they used to be
dropped, and the counters could read 0 through a run of early beats. An unconfirmed early beat is ruled out
as movement only if its next beat lands on schedule (the
early interval and the next together within 5% of two normal intervals; couplets and runs always count),
and intervals under 300 ms are never beats. A doubled interval the ECG can't check is logged but not
counted, since it looks just like a beat the strap dropped. Unconfirmed beats show as rings on the R-R
charts and in the night report, which gives confirmed and unconfirmed counts separately. Counting them
added 58 alarms to the 217 of the Dec 10–20 recordings (most during movement: a shower, getting up).

The strap reports beats a few seconds after the ECG shows them, and the app's beat clock now and then
eases the strap's timeline back by up to 10% a beat when it runs ahead of the Bluetooth receive time. Each
easing shifts the strap against the ECG by the same amount, so the detector moves its strap-to-ECG offset
with it rather than waiting to re-measure it (about 40 beats). On Dec 20 at 11:57 the clock eased back
0.92 s over a minute while six early beats came, and every ECG check looked in the wrong place on a clean
trace: all six were called unreadable. Followed, they're confirmed, and over Dec 10–20 a third of the
"unreadable" verdicts (315 to 212) turn out to have been this.

The alarm screen says which rule fired and lists the beats behind it on a chart of the last minute.

## Getting up for an alarm

Asleep, a heart alarm has no button. It stops once you've walked 40 steps with the phone (Settings ›
Stopping an alarm: off, 20, 40, 60 or 100). Steps come from the phone's motion coprocessor (CMPedometer),
which counts while the phone is locked too, because the sounding alarm keeps the app running. Until steps
are being counted, Apple's backup alarm rings again every 2 minutes, and at once if the volume is turned
down with the phone locked (the app can't turn it back up then). If no steps reach the goal in 3 minutes a
**Steps not counting? Stop the alarm** button appears. Lost-signal alarms and awake alerts still stop with a
tap, and so does everything if Motion & Fitness is off. `alarm_dismissed` events record how: `by=walked`,
`by=escape` or `by=tap`, with the step count.

There's no cooldown. While an alarm sounds, new triggers keep it going (`alarm_extended`), and a more urgent
one takes it over. Once it has stopped, the strap's accelerometer decides what the next trigger does when
you're asleep: lying down, or upright but still, it sounds the full alarm again; already up and walking, it
buzzes once and shows a lock-screen notice instead (`alarm_suppressed` with `walking:`). Walking means the
torso upright and moving for most of the last 12 s, so standing still and then moving as the extra beat
comes still sounds the alarm. With no accelerometer data, every trigger sounds.

## Position alarm

Rolling onto the right side or lying flat can come before an onset, so asleep, lying on your right side for
15 s or flat for 1 minute sounds an alarm that stops by itself once you roll over (Settings › Position
alarm). It needs a calibration: start the night, then **Calibrate** on the Record tab and follow four steps
of about 6 s each (propped up as you sleep, flat on your back, left side, right side). That tells AFib Sentinel
which way round the strap sits, which side is which, and your propped angle: lower than halfway between
your flat and propped angles counts as flat. It's kept for later nights; if the strap later sits the other
way up, the alarm stays off until you calibrate again. A position counts once it has held 5 still
seconds, and only still seconds count towards the alarm. A heart alarm always comes first. The alarm's
Stop button is for a strap that misreads: it silences it until you next roll right or lie flat. Every
change of position is logged (`posture` events), calibrated or not.

## Possible AFib

A 30-second window looks like AFib when its intervals vary a lot (standard deviation over 12% of the mean
interval, RMSSD over 10%), at least 40% of beat-to-beat changes exceed 10%, they don't repeat a 2–4 beat
pattern (bigeminy, trigeminy), and their entropy (COSEn, Lake and Moorman 2011) is above −1.3. All of it is
relative to the heart rate, so AFib at 150 bpm counts as much as at 80. Held for 30 s it's an episode,
dated back to the first irregular beat. It ends after 60 s of regular beats with the entropy back below
−1.3, and noise or a data gap restarts that count. Strap noise means impossible intervals (under 300 ms),
not just fast ones: fast AFib has plenty of 300–350 ms beats. The banner gives the first irregular beat
and when it was confirmed.

In AFib, when the rate climbs at least 15 bpm above 15–40 minutes earlier and the spread of intervals (in
ms) falls to 75% of it or less, for 5 minutes, the banner (and a quiet notice) says conversion often
follows: keep moving. It came 4–40 minutes before 3 of 7 conversions on Dec 6–20, and about 8 times in
57 hours of AFib without one, so it's encouragement, not a forecast. Outside AFib, a rate surge (25% over
the last 2 minutes) followed within a minute by a sharp drop is logged as `surge_rebound`, only for
tuning; so far it's rare.

With ECG streaming, each beat is also checked for a P wave: the 120–300 ms before the R peak is compared
with a template, the average of the last 20 beats in steady rhythm outside AFib (correlation 0.6 or more
at the best of ±15 ms, and at least half the size). Sinus stretches scored 96–100%, AFib 13–15% of the
beats it could judge. An episode ends only once 70% of the regular beats show one, by the template or by
matching each other (after hours of AFib the template is old, and you may lie differently). If the P wave
changes shape for good (a new position), steady beats that share one become the template. Above about
95 bpm the previous T wave covers the P wave, so those beats aren't judged, and if most of a stretch
can't be judged the rhythm alone decides. The night screen shows how many beats had one and how big it
is: wetting the electrodes or moving the strap a little higher or lower can make it bigger, and a bigger
P wave makes the check surer. R peaks are timed to a fraction of a sample (a parabola through the peak).

## HRV check

**HRV check** on the Record tab takes 2 minutes sitting or lying still and shows RMSSD, SDNN, pNN50 and
heart rate, logged as an `hrv_check` event. Extra beats, the interval after each, noise and AFib are left
out (AFib's beat-to-beat swings would read as huge HRV); during possible AFib it reports none.

## Vagal monitoring (logged only)

The detector also watches the vagal brake, from clean beats only: extra beats, the interval after each,
noise and possible AFib are left out, and gaps aren't bridged. Every minute it logs the RMSSD of the last
60 s and the high-frequency (0.15–0.40 Hz, breathing-linked) power of the last 5 minutes, from a
Lomb–Scargle periodogram so nothing is resampled (`hrv` events), with the median of the last half hour as
your own baseline. Asleep, a **vagal dip** is the rate falling more than 25% within 1–3 beats from about
its usual level, with no extra beat behind it (Dec 19, 9:23:51 pm: 59 to 40 bpm, back within 8 beats,
every beat with a P wave). A **vagal rise** is the 60-s RMSSD twice its half-hour baseline for two minutes
running. Nothing is logged inside a possible-AFib episode: the measures wait three minutes, since AFib is
confirmed up to ~90 s after it starts and dated back. Over Dec 10–20 that came to 34 dips and 22 rises in
147 clean hours, none in the half hour before 6 of 7 onsets, so they stay in the log (and as triangles on
the night report, above its HRV chart) until enough onsets have been recorded to tell whether they
come first.

## Looking back

History › a recording › **Browse ECG** (or **Scroll back through tonight** on the Record tab while
recording) shows one 6-second ECG strip on paper scale above the R-R intervals of the last 1 minute,
5 minutes, 30 minutes or 2 hours. Both share one centre line and scroll together: drag the strip for small
steps, drag the R-R chart for big ones, tap the chart to jump. The white dots are the beats in the strip,
red shading is possible AFib, and ticks along the top mark what ‹ and › jump between.

## Daytime recording

Pick **Awake** on the Record tab (it's suggested outside the hours set in Settings), or switch to it while recording.
Awake alerts only vibrate: three taps, repeated every 10 s for 2 minutes or until dismissed, plus a
lock-screen notice with a silent sound so it vibrates too. Nothing plays, the volume isn't touched, other
apps' audio keeps going, and no AlarmKit alarm is set (they always ring). Alerts come at any time of day.
The dead-man's switch becomes a vibrating notice. Switch to **Asleep** before bed: that turns the volume up
while the app is open. Each switch is logged as a `mode` event, and History marks day recordings with a sun.
The detector thresholds are the night ones; walking may need different ones once there's daytime data.

## Check the detector on a Mac

```bash
cd SentinelCore && swift test
```

```bash
cd SentinelCore && swift run -c release sentinel-replay ../data/2026-12-06/rr/rr_2026-12-06.csv --from 22:00
```

Add ECG files (any CSV with `t_utc_ms` and `uv` columns, e.g. `../data/2026-12-06/ecg/*.csv`) to check long
intervals and extra beats against the ECG the way the app does live. The strap reports each R-R interval
seconds after the ECG shows the beat, so the detector first lines the two up by matching R-R patterns.

Add `acc.csv` too and alarms while you were up and walking become buzzes (📳), as on the phone asleep
(`--awake` replays an awake recording). Each alarm is taken to sound for 45 s, about how long walking it off
takes (`--alarm-seconds`), and triggers meanwhile extend it. `--config settings.json` reads detector
settings as JSON, e.g. `{"earlyWarningCount":2,"earlyWarningWindowSeconds":480}` to match the phone.
Add the recording's `events.csv` to use its posture calibration (or give one with `--calibration
"propped=x,y,z flat=… left=… right=…"`), which turns on the position alarm; `--posture` lists every
change of position.

`sentinel-replay` prints every alarm, buzz, episode and noisy stretch it would have produced. Add `--beats` to
list each flagged beat, `--suppressed` to see alarms held back by an unreadable ECG or extended while one was
already sounding, and `--events-csv out.csv` to save them. The real-recording tests run only when `data/` is
present.

## Known limits

- Bluetooth, ECG streaming and all-night recording work on the phone (Dec 10). The live ECG checks of
  pauses and extra beats have only been replayed on recordings so far.
- System alarms use Apple's alarm sound. A custom sound crashed SpringBoard on the iOS 26.5 simulator
  every time, so it is off until it can be tried on a phone.
- Setting the volume uses the `MPVolumeView` slider workaround (no public API exists). It's fine for a
  personal build, though App Review may object to it. It only works while the app is open, so the volume
  goes to 100% when the night starts and is put back when it stops.
- The ECG check confirms that an extra beat happened when the strap says; it doesn't yet tell PACs from PVCs.
  The one shape check: a "couplet" whose first beat is shaped unlike the normal beats and whose second
  matches them counts as one extra beat (thresholds tuned on a single night, Dec 10).
- The strap sometimes never reports a beat, usually a wide extra beat (a probable PVC). With ECG streaming,
  every strap interval 1.5 times the usual or longer is searched for QRS complexes (Pan–Tompkins: the
  slope energy of the ECG, which catches upright and inverted, narrow and wide beats) and split where
  they are, so the detector sees the real intervals: on Dec 18 at 00:30 the strap's 1,961 ms is a beat
  508 ms in and 1,441 ms before the next. The search runs only on a clean ECG with both bounding beats
  visible; a weak find must clear the T wave and stand apart from stronger beats. A beat found this way is
  logged with `strap_missed=true`: shaped like the normal beats it's judged by timing like any other (an
  early one is a PAC); shaped unlike them it counts as a probable PVC whatever its timing, and stays out
  of the early warning and irregular runs. A normal beat the strap dropped is no longer counted as an
  extra beat. Without a usable ECG a doubled interval is still taken to hide one (`shape=doubled`).
  A beat squeezed between two normal ones, with no pause after it, barely changes the strap's interval,
  so each ordinary interval is also searched with a stricter test: big, steep, the largest spike near it,
  with the trace back at its level afterwards (`shape=between_beats`). It counts only if it delayed the
  next beat, as a real one does: the interval at least 5% longer than the ones either side (10% while the
  strap's accelerometer shows movement). Real ones were 8–20% late and nearly all 490–530 ms after the
  beat before; the deflections from moving (Dec 17, 10:41 pm, arm movement on a phone call) left the
  rhythm within 1.4%. Those are logged as `extra_beat_ruled_out` with `check=artifact` and not counted.
  Every extra beat is logged with `moving=true` when the accelerometer showed movement within a second.
- The timing rule can drop a real squeezed-in PVC whose next beat happened to come on time (Dec 17,
  23:09 looks like one). Those only count towards the dense extra-beat alarm. Early beats the strap
  reports are never ruled out for movement: this user's are often shaped unlike the normal beats, and
  the one that started AFib on Dec 18 came just as they moved.
- Adjusting the strap makes it invent and skip beats. Intervals under 300 ms are thrown out, but invented
  ones of plausible length now count as unconfirmed early beats and can set off the early-warning or burst
  alarm. The irregular-run alarm is still held while movement swamps the ECG, and sounds as soon as the
  last few irregular seconds are readable. The possible-AFib alarm isn't held, so handling the strap for a
  minute or so could still set it off.
- Walk to stop works on the phone, but counting with the phone locked hasn't been checked separately. The
  simulator has no step counter; test there with simulated walking (`-fakeSteps`, `-fakeStepsDelay`, `-walkEscapeAfter` launch
  arguments, debug builds only).
- Walking vs lying or still comes from fixed thresholds on the strap's accelerometer (torso within 35° of
  upright, 50 mg of wobble), checked against every alarm on the Dec 10–20 recordings but tuned on Dec 18
  and Dec 20. Buzzes and extended alarms are logged at most once a minute per alarm kind.
- The P-wave check was tuned on six nights (Dec 13–20). This strap shows P waves about 50–80 µV high; if
  yours shows none, the check stays off and the rhythm alone decides.
- The position alarm's thresholds were checked on the Dec 18–19 night with a calibration pieced together
  from other nights; it hasn't run with a real bedtime calibration yet. Bending over logs as face down
  (which never counts as flat).
- Not built yet: the night report PDF, sleep stages,
  iCloud backup.
