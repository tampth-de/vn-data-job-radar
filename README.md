# Vietnam Data/AI Job Radar

[![CI](https://github.com/tampth-de/vn-data-job-radar/actions/workflows/ci.yml/badge.svg)](https://github.com/tampth-de/vn-data-job-radar/actions/workflows/ci.yml)
[![Daily ingest](https://github.com/tampth-de/vn-data-job-radar/actions/workflows/daily_ingest.yml/badge.svg)](https://github.com/tampth-de/vn-data-job-radar/actions/workflows/daily_ingest.yml)

**Live dashboard: [tampth-de.github.io/vn-data-job-radar](https://tampth-de.github.io/vn-data-job-radar/)**
(rebuilt every morning; aggregates only; English / Tiếng Việt)

[![Public dashboard](docs/img/site-overview.png)](https://tampth-de.github.io/vn-data-job-radar/)

An end-to-end batch data pipeline that tracks the Data & AI job market in Vietnam:
which skills are in demand, how salaries vary by seniority and city, and how the
market changes week over week.

> **Status:** running daily since 2026-11-15 on two sources. See the [Roadmap](#roadmap).

## Questions this project answers

1. Which skills are most requested for Data Engineer / Data Analyst / Data Scientist / AI Engineer roles, and which are trending up?
2. What are the salary ranges by seniority level and city?
3. Which companies are hiring the most Data/AI talent?
4. What share of jobs are remote/hybrid, and what share require English?
5. How long does a job posting typically stay open?
6. Which skills tend to appear together (e.g. Spark + Airflow)?

## Architecture

```
TopDev public JSON API          CareerLink search pages + schema.org JobPosting JSON-LD
        │  ingestion/  Python, daily (GitHub Actions), retries, polite rate, idempotent
        ▼
Bronze  raw JSON/HTML, data/raw/<source>/dt=YYYY-MM-DD/   (private data repo)
        │  load/       Python → PostgreSQL, one transaction per day partition
        ▼
raw.*           untouched payloads (jsonb)
        │  dbt
        ▼
staging.*       one model per source, typed columns, one row per job per day
intermediate.*  sources unioned (job_key = source:id), role classification, skills
marts.*         fct_job_postings, dim_job_history, bridge_job_skills, agg_skill_demand_daily
        ▼
Metabase dashboards (local, defined in code)  ·  public static page (GitHub Pages, aggregates only)
```

Orchestration: GitHub Actions (cloud ingestion + publish) · Apache Airflow 3 (local warehouse refresh) ·
Runtime: PostgreSQL 17 + Metabase + Airflow in Docker Compose · Transformations: dbt Core · Tests: pytest + dbt tests

## Data model

| Model | Grain | Highlights |
|---|---|---|
| `stg_topdev__job_snapshots` | job × day | Dedups jobs found by several keywords; parses masked salaries into ranges, experience years, provinces, skill tags |
| `stg_careerlink__job_snapshots` | job × day | Search-page presence joined with the job's JobPosting JSON-LD: exact salary, months of experience, location, CareerLink's own job category, description |
| `int_job_snapshots` | job × day | Both sources in one shape; `job_key = '<source>:<id>'`; province spellings unified ("Thành phố Hà Nội" = "Hà Nội") |
| `int_job_snapshots_classified` | job × day | Assigns a role family from ordered regex rules in a seed (`role_rules.csv`) on title + source category; flags non-data noise such as "Telesales – data có sẵn" |
| `int_job_skills` | job × day × skill | Source tags **and** whole-word matches in descriptions, merged through a dictionary seed (`pyspark` → spark) with a category; ambiguous words are not matched in text ("ai" also means "who" in Vietnamese) |
| `fct_job_postings` | job | Latest attributes + lifecycle (`first_seen_date`, `last_seen_date`, `is_active`), seniority range, salary in VND |
| `dim_job_history` | job × version | **SCD type 2**: a new version whenever salary, title, levels, skills or location change, with `valid_from` / `valid_to` / `is_current` |
| `bridge_job_skills` | job × skill | Canonical skills of each job's latest version |
| `agg_skill_demand_daily` | day × skill | Share of Data/AI postings requiring each skill |

**Why SCD2 without `dbt snapshot`?** Snapshots need a warehouse that keeps state between
runs. Here bronze keeps every daily snapshot, so history is *derived* with a
gaps-and-islands query: deterministic, and rebuildable from scratch (which CI and the
daily run do). Skill order is ignored when comparing versions.

Two data problems worth noting:

- **Masked salaries.** TopDev shows anonymous visitors `"1*******"`. That still means
  *an 8-digit number starting with 1*, i.e. 10–19.99M VND, so salaries become ranges
  (`salary_min_low`, `salary_max_high`) via a dbt macro. CareerLink shows exact values;
  `salary_is_masked` tells them apart.
- **Noisy keyword search.** Only ~45% of jobs returned for "data"/"AI" are actual
  Data/AI roles; the rest are sales/marketing posts mentioning "data". A rule-based
  classifier keeps marts clean.
- **Lifecycle per source.** A job is "active" if it was seen in *its source's* latest
  run, so one site failing for a day does not close all of its jobs.
- **The same ad on two boards** ([int_job_identity](dbt/models/intermediate/int_job_identity.sql)).
  Jobs from different sources share a `posting_key` when their normalized companies
  match and their titles are ≥ 50% similar (pg_trgm), as mutual best matches. Raw
  company names are useless for this: any two "Công ty TNHH … Việt Nam" are ~60%
  similar, so accents (`unaccent`) and legal boilerplate are stripped first
  ("CÔNG TY TRÁCH NHIỆM HỮU HẠN AVEPOINT VIỆT NAM" → "avepoint"), and anonymous
  employers ("CareerLink's Client") never match. Every count uses
  `count(distinct posting_key)`.

## Public dashboard (GitHub Pages)

[publish/build_site.py](publish/build_site.py) turns the marts into one static page
([publish/template.html](publish/template.html), Chart.js) after the daily `dbt build`
passes, and GitHub Actions deploys it to Pages. Only **aggregates** leave the warehouse
(counts, shares, averages); an end-to-end test fails if a job title, company name or
job link ever appears in the page. Charts follow one set of rules: single-hue bars with
values at the tip, hairline grids, a crosshair tooltip on the time series, a table
view under every chart, a selected dark palette, and a layout that fits a 390px phone.
The page is bilingual (English / Tiếng Việt), generates its headline insights from the
data, and counts a posting as active on every day between its first and last sighting,
so a day a site could not be scraped does not show up as a market drop.

<details><summary>Dark mode</summary>

![Public dashboard, dark mode](docs/img/site-dark.png)

</details>

## Orchestration (Apache Airflow)

Scraping stays in GitHub Actions (cloud runners, no machine needs to be on). Locally,
an Airflow 3 DAG ([orchestration/dags/job_radar_daily.py](orchestration/dags/job_radar_daily.py))
keeps the warehouse, Metabase and a site preview in sync with the data repo:

```
sync_raw_data → has_new_data? → load_topdev ─┐
                                load_careerlink ─┴→ dbt_build → build_site_preview
                                                              → refresh_metabase
```

- Runs every 3 hours (GitHub's schedule often starts hours late); a **short-circuit**
  skips the rebuild when the data repo has no new commit (manual runs always rebuild).
- `dbt_build` is the quality gate: a failing test stops the downstream refresh.
- Every task is idempotent, with 2 retries. Pulls use a **read-only** deploy key scoped
  to the data repo; the project runs in its own virtualenv inside the image, so its
  dependencies never clash with Airflow's.

```bash
ssh-keygen -t ed25519 -N "" -f secrets/data_repo_readonly_key   # add the .pub as a read-only deploy key
docker compose --profile orchestration up -d --build             # Airflow UI on http://localhost:8080
```

## Local dashboards (Metabase)

A Metabase dashboard is created **from code** ([dashboard/cards.py](dashboard/cards.py),
[dashboard/setup_metabase.py](dashboard/setup_metabase.py)): every card's SQL, chart type
and grid position is versioned, and re-running the script rebuilds it identically.

| Section | Cards |
|---|---|
| Headline | active Data/AI jobs, new in the last 7 days, companies hiring, % of search results that are real Data/AI jobs |
| Demand | top 15 skills, jobs by role family, daily trend by role, skill categories |
| Money / place / level | salary ranges by role (from masked values), provinces, seniority, work mode, experience |
| Detail & history | latest postings, postings that changed (SCD2), closed postings and days listed |

A second dashboard, **Job finder (personal use)** ([dashboard/job_finder.py](dashboard/job_finder.py)),
filters active Data/AI postings by title, role, city, skill (aliases understood:
`pyspark` → spark), level, work mode, my years of experience, minimum salary and
posting age and source, with an "Apply" link to the source site. Every filter is an
optional `[[ ... ]]` block in the native SQL. It stays local: the job boards' terms do
not allow republishing listings.

Metabase stores its own settings in a separate `metabase` database in the same
PostgreSQL container (created by [docker/warehouse-init](docker/warehouse-init)),
not in its default H2 file.

## Data sources

Currently scheduled:

- **TopDev** ([topdev.vn](https://topdev.vn)) via its public JSON API
- **CareerLink** ([careerlink.vn](https://www.careerlink.vn)) via search pages and the
  schema.org `JobPosting` JSON-LD embedded in job pages; each job page is fetched once,
  5 s apart, with a per-run cap and a circuit breaker that stops when the site throttles

Nine Vietnamese job boards were reviewed; seven were rejected because their terms forbid
automated collection or reuse, or because they block automated clients (which we do not
try to evade).

See [docs/source_survey.md](docs/source_survey.md) for how each source was evaluated,
including a review of each site's `robots.txt` and Terms of Service. Requests are
made at a low rate with an honest User-Agent. Raw data is kept in a private
repository, no personal data (recruiter emails/phones) is stored, nothing is used
commercially, and only aggregated statistics are published, credited to the source.

## Project structure

```
ingestion/          Scrapers, one sub-package per source + shared helpers (common.py)
load/               Loads raw files into the warehouse `raw` schema
dbt/                dbt project: staging, intermediate, marts, seeds, macros, tests
dashboard/          Metabase dashboards as code (local)
publish/            Public static site (GitHub Pages)
tests/              Unit tests (pytest, no network)
docs/               Source survey and design notes
data/               Local clone of the private data repo (git-ignored)
.github/workflows/  Scheduled daily ingestion
docker-compose.yml  Local PostgreSQL warehouse (port 5433) and Metabase (port 3000)
```

## Getting started

```bash
python -m venv .venv
.venv\Scripts\activate                 # Windows
pip install -r requirements.txt
copy .env.example .env                 # warehouse connection settings

docker compose up -d                   # PostgreSQL on :5433, Metabase on :3000
python -m ingestion.topdev.fetch_jobs  # or: git clone <data repo> data
python -m load.topdev                  # raw files -> raw.topdev_jobs
cd dbt && dbt build --profiles-dir .   # seeds, models and tests
cd .. && python -m dashboard.setup_metabase   # -> http://localhost:3000
python -m pytest                       # unit tests
```

Day to day, a single command does all of the above (start containers → pull data →
load → `dbt build` → dashboard → summary). On Windows you can also double-click `refresh.cmd`.

```bash
python refresh.py                      # add --rebuild-dashboard after editing dashboard/cards.py
```

## Scheduling and data quality

**Daily** ([daily_ingest.yml](.github/workflows/daily_ingest.yml), 08:00 Vietnam time):

1. unit tests → fetch TopDev → commit raw files to the **private** data repo
   (deploy key scoped to that repo only, so scraped content never lands in this public repo)
2. load the **full history** into a throwaway PostgreSQL service container
3. `dbt build` with production thresholds: all model tests plus a health check that
   fails if the latest run found fewer than 10 jobs or is older than 2 days
   (a sudden drop usually means the site changed or blocked us)
4. publish an aggregated summary (active jobs, role families, top skills) on the run page

A failed check turns the run red and GitHub emails the owner. Raw data is always
committed before validation, so nothing is lost when a check fails.

**On every push** ([ci.yml](.github/workflows/ci.yml)): unit tests, then the whole
pipeline end to end on synthetic fixtures ([tests/fixtures/raw](tests/fixtures/raw)):
load → `dbt build` → assertions on the marts (dedup, lifecycle, classification,
masked salary ranges, skill normalization).

| Layer | Tests |
|---|---|
| Python | 26 unit tests (paging, retries, idempotency, HTML/JSON-LD parsing, title pre-filter, request cap, circuit breaker, throttled-page detection), 15 end-to-end tests across both sources (incl. duplicate, near-miss and anonymous-employer cases) |
| dbt | not-null / unique / accepted values / relationships, custom `unique_combination`, masked-salary macro test, SCD2 no-overlap test, one-job-per-source-per-posting test, ingestion health check, warning for uncategorized skills |

## Roadmap

- [x] Survey data sources, review robots.txt and Terms of Service
- [x] TopDev ingestion → raw JSON (multi-keyword, pagination, retries, idempotent daily partition)
- [x] Daily schedule (GitHub Actions → private data repo)
- [x] ITviec parser (HTML, BeautifulSoup) — not scheduled: ITviec's terms require written consent ([details](docs/source_survey.md#terms-of-service-review-2026-11-15))
- [x] PostgreSQL warehouse (Docker) + idempotent raw loader
- [x] dbt staging / intermediate / marts with tests, masked-salary parsing, role classification
- [x] Job lifecycle: first seen / last seen / active
- [x] Track attribute changes over time (SCD2, derived from daily snapshots)
- [x] Skill synonym mapping and categories (dictionary seed + warning test for unmapped skills)
- [x] CI (end-to-end on fixtures) + daily data quality checks on real data
- [x] Metabase dashboard as code
- [x] Second source: CareerLink (JSON-LD, exact salaries, skills from descriptions), after reviewing 9 boards
- [x] Cross-source deduplication (normalized company + title similarity, one-to-one matching, `posting_key`)
- [x] Public dashboard on GitHub Pages, rebuilt daily (aggregates only)
- [x] Dashboard screenshots in this README
- [x] Airflow orchestration (local DAG: sync → load → dbt → dashboards)
