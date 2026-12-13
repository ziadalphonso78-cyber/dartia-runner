# Dartia runner: a relay and one throwaway machine per run

Two pieces, so that no project ever runs next to a secret:

- `relay.dart` — a small service with no Dart SDK and no code execution. It
  takes a project from the app, asks GitHub for one runner job, hands the
  project to that job, keeps the answer until the app collects it, and (when
  enabled) answers a repeat of the same project from the saved answer.
- `.github/workflows/runner.yml` — the job. It fetches the project, restores the
  package cache, runs `dart pub get`, compiles, runs the program under a time
  limit and a memory ceiling, and posts the answer back.

## Endpoints

| Method | Path | Who calls it | What it does |
|---|---|---|---|
| POST | `/run` | the app | starts a job, answers `{status, jobId, cached}` |
| GET | `/result/<jobId>` | the app | `{status: running\|done, result, seconds}` |
| GET | `/job/<jobId>` | the runner | the project, for the run holding that id |
| POST | `/result/<jobId>` | the runner | the answer, once, carrying the job's id as its nonce |
| GET | `/health` | Render | `{ok: true}` |

## How a result is trusted

There is no shared secret to read off a screen. Every job gets a 32-byte random
id, which is what the runner is dispatched with, what the project is handed out
by, and the nonce the answer must carry. The relay takes one answer per job and
refuses any other, so a stranger cannot post a result for a job they were never
handed.

A project is `{entry, pubspec, files: [{path, content}]}`. The relay refuses
more than 40 files, 1 MB a file, 2 MB in all, a pubspec over 8 KB, and any path
that is absolute or climbs out of the project folder.

## Cache

1. **Dependencies** — `actions/cache` on `~/.pub-cache`, keyed by the sent
   `pubspec.yaml`, with `pub-` as the fallback so a warm cache from another
   project is still used.
2. **Answers** — `CACHE_ENABLED=true` makes an identical project (same entry,
   same pubspec, same files) return the saved answer for
   `CACHE_TTL_SECONDS` (default 600). Off by default: a program that reads the
   time, a random number or anything else that changes gets a stale answer, and
   the app has to say the answer is saved. **Waiting on Ziad's yes before this
   is turned on.**
3. **Popular packages** — `warm/pubspec.yaml` is resolved on every run, so the
   cache starts with those packages already unpacked.

## What has to happen on Ziad's account

1. A **private** repository for the runner, e.g. `dartia-runner`, holding
   `relay.dart`, `pubspec.yaml`, `.github/workflows/runner.yml` and `warm/`.
   Private because the app's project travels through it and the logs are the
   project's own output.
2. A **fine-grained token** for that repository only, with `Actions: read and
   write`. It lives in the relay's environment, never in the APK.
3. A **Render free web service** running the relay, with the environment:
   `GITHUB_TOKEN`, `GITHUB_REPO`, `WORKFLOW_FILE=runner.yml`, `WORKFLOW_REF=main`,
   and `CACHE_ENABLED=false` until he says otherwise.
4. One secret on the runner repo: `RELAY_URL`.

Nothing here costs money: Render's free instance and the runner's own minutes.
The Render service spins down after 15 minutes idle and takes about a minute to
wake, which the app has to show as "waking the runner".
