# Template Region Migrator

Replaces Skytap templates with copies in a new region across **every Course Manager course** that
uses them, by driving Course Manager's v2 API.

For each course that has a source template, the script:

1. Adds the destination template (`POST /api/v2/courses/{id}/templates`), waiting for the
   background verification to finish if the API responds `202`.
2. Only after the destination is confirmed present, removes the source template
   (`DELETE /api/v2/courses/{id}/templates/{source_id}?replacement_skytap_id={destination_id}`).
   Course Manager re-points the source's unprovisioned participants at the destination.

It depends only on the Ruby standard library (Ruby 3.0+ for the endless-method syntax).

## Setup

Set the Course Manager URL and API credentials as environment variables. They are intentionally
not CLI arguments, so they stay out of shell history and process listings.

```sh
export COURSE_MANAGER_URL="https://your-tenant.skytap-portal.com"
export COURSE_MANAGER_TOKEN="..."
export COURSE_MANAGER_SECRET="..."
```

The token and secret are sent as HTTP Basic auth.

## Input CSV

One row per source -> destination replacement. All three columns are required and may not be blank.

```csv
source_skytap_id,destination_skytap_id,destination_name
2072719,2085929,"Training Template in New Region"
```

| Column                  | Description                                                    |
| ----------------------- | -------------------------------------------------------------- |
| `source_skytap_id`      | Skytap ID of the template currently on courses                 |
| `destination_skytap_id` | Skytap ID of the replacement template in the new region        |
| `destination_name`      | Name the destination template should have on the course        |

See [input.csv](./input.csv) for an example.

> **Prerequisite:** each destination template must already be in the Skytap templates project that
> matches the course type it will be added to: the **events** templates project for event courses,
> or the **labs** templates project for lab courses. If the destination is in the wrong project (or
> the right one for only some of the course types that use the source), adding it fails and those
> courses are reported as failures; the source is left in place.

## Usage

```sh
ruby template_region_migrator.rb --csv input.csv [options]
```

| Option                      | Description                                                    |
| --------------------------- | -------------------------------------------------------------- |
| `--csv PATH`                | Input CSV (required)                                           |
| `--dry-run`                 | Print planned actions; make no `POST` or `DELETE` calls        |
| `--poll-interval SECONDS`   | Delay between verification polls (default 5)                   |
| `--poll-timeout SECONDS`    | Give up on a pending verification after this long (default 120) |
| `-h`, `--help`              | Show help                                                      |

### Recommended workflow

1. Run with `--dry-run` first and check the list of courses that would be changed:

   ```sh
   ruby template_region_migrator.rb --csv input.csv --dry-run
   ```

2. Run for real:

   ```sh
   ruby template_region_migrator.rb --csv input.csv
   ```

3. If any course failed, fix the cause and rerun the same command (see below).

## Output

The script first scans all courses once (paginated) to find those using the source templates, then
prints one line per course:

```text
Scanning courses for 1 source template(s)...
course 123 2072719->2085929: success (migrated)
course 456 2072719->2085929: failure (POST failed: HTTP 500: ...; request_id=...)

Done: 2 course(s) processed, 1 failure(s).
```

- Source templates not found on any course are reported on stderr and skipped.
- The exit code is `0` if there were no failures and `1` if any course failed or the input/config
  was invalid.

## Safety and rerunning

- The source is **never** removed unless the destination is confirmed on the course (a `201`, a
  verification that resolves, or a `422` saying it is already on the course). A course where the add
  fails or times out is recorded as a failure and left untouched.
- Each course is handled independently; one failure does not stop the run.
- Throttled (`429`) and busy (`423`) responses are retried automatically, up to 5 attempts with
  exponential backoff (1s, 2s, 4s, 8s, capped at 60s), or the server's numeric `Retry-After` (at least
  1s). Each retry is logged to stderr, and a failure that used up its attempts says so
  (`after 5 attempts`).
- Anything else, including 5xx errors and network failures, is not retried: the course is recorded as a
  failure with its request id, and you can rerun. A network error during the initial course scan aborts
  the run, since there is nothing to migrate without it.
- Reruns over the same CSV are safe. "Destination already present" and "source already removed" are
  both treated as success, so you can simply rerun after fixing failures; completed courses are
  no-ops.

## Troubleshooting

| Message                                         | Cause / fix                                                   |
| ----------------------------------------------- | ------------------------------------------------------------- |
| `Set COURSE_MANAGER_URL ...`                    | The URL environment variable is missing                       |
| `Set COURSE_MANAGER_TOKEN and ..._SECRET ...`   | Credentials are missing from the environment                  |
| `--csv is required`                             | Pass `--csv PATH`                                             |
| `... is missing column(s)` / `... is blank`     | Fix the CSV header or the named row                           |
| `... (after 5 attempts)`                        | The API kept answering busy (`423`) or throttled (`429`); wait a while and rerun |
| `destination verification timed out`            | Raise `--poll-timeout` and rerun                              |
| `POST failed` / `verification failed` on some courses | Check the destination is in the events or labs templates project matching the course type |
| `No live course has source template ...`        | No course currently uses that source; nothing to do           |

## Tests

```sh
ruby template_region_migrator_test.rb
```

Uses Minitest only (bundled with Ruby); no network access or gems required.
